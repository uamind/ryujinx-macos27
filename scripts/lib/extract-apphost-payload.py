#!/usr/bin/env python3
"""Extract the managed payload out of a Ryujinx macOS .NET single-file apphost.

The official Ryujinx macOS release is *not* a directory of DLLs: Contents/MacOS/Ryujinx
is a self-contained .NET apphost with the whole publish output appended as a
"single-file bundle" (and, for the universal build, one bundle per Mach-O slice).

This tool locates that bundle inside the arm64 (or requested) slice and writes
every embedded file back to disk, preserving the relative layout, so the build
script can re-assemble a normal framework-dependent .app around it.

Bundle layout (format v6, as produced by .NET 8/9/10 hostmodel):

    header:
        u32  major_version           (6)
        u32  minor_version           (0)
        i32  file_count
        u8   bundle_id_len
        u8[] bundle_id
        i64  deps_json_offset        } offsets are relative to the Mach-O slice
        i64  deps_json_size          } start, not to the fat file start
        i64  runtimeconfig_offset
        i64  runtimeconfig_size
        u64  flags
    entries[file_count]:
        i64  offset
        i64  size                    (uncompressed size)
        i64  compressed_size         (0 == stored uncompressed)
        u8   type                    (1 assembly, 3 deps.json, 4 runtimeconfig.json)
        u8   name_len
        u8[] name                    (UTF-8, relative path, no NUL terminator)
    file data (interleaved with the apphost's own segments)
    code signature blob (appended by codesign after bundling, hence the header is
    not necessarily at EOF - we therefore scan and validate instead of trusting a
    trailing marker).

Exit codes: 0 ok, 2 usage/input error, 3 no bundle found, 4 validation failure.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import sys
import zlib

CPU_TYPE_ARM64 = 0x0100000C
CPU_TYPE_X86_64 = 0x01000007

FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
MH_MAGIC_64 = 0xFEEDFACF

NAME_RE = re.compile(r"^[A-Za-z0-9_.+\-/]+$")


class BundleError(RuntimeError):
    pass


def _u32be(buf: bytes, off: int) -> int:
    return struct.unpack_from(">I", buf, off)[0]


def read_slices(data: bytes) -> list[dict]:
    """Return the Mach-O slices of a thin or fat binary."""
    if len(data) < 8:
        raise BundleError("file too small to be a Mach-O image")

    be_magic = _u32be(data, 0)
    if be_magic in (FAT_MAGIC, FAT_MAGIC_64):
        is64 = be_magic == FAT_MAGIC_64
        nfat = _u32be(data, 4)
        if not 1 <= nfat <= 16:
            raise BundleError(f"suspicious fat header: nfat_arch={nfat}")
        slices = []
        pos = 8
        for _ in range(nfat):
            if is64:
                cputype, cpusub, offset, size = struct.unpack_from(">iIQQ", data, pos)
                pos += 32
            else:
                cputype, cpusub, offset, size = struct.unpack_from(">iIII", data, pos)
                pos += 20
            slices.append(
                {
                    "cputype": cputype & 0xFFFFFFFF,
                    "cpusubtype": cpusub,
                    "offset": offset,
                    "size": size,
                }
            )
        for s in slices:
            if s["offset"] + s["size"] > len(data):
                raise BundleError("fat slice extends past end of file")
        return slices

    # Thin image: the whole file is the single slice.
    le_magic = struct.unpack_from("<I", data, 0)[0]
    if le_magic != MH_MAGIC_64:
        raise BundleError(f"not a 64-bit Mach-O image (magic=0x{le_magic:08x})")
    cputype = struct.unpack_from("<i", data, 4)[0] & 0xFFFFFFFF
    return [{"cputype": cputype, "cpusubtype": 0, "offset": 0, "size": len(data)}]


def pick_slice(slices: list[dict], arch: str) -> dict:
    want = {"arm64": CPU_TYPE_ARM64, "x86_64": CPU_TYPE_X86_64}[arch]
    for s in slices:
        if s["cputype"] == want:
            return s
    have = ", ".join(
        {CPU_TYPE_ARM64: "arm64", CPU_TYPE_X86_64: "x86_64"}.get(s["cputype"], hex(s["cputype"]))
        for s in slices
    )
    raise BundleError(f"requested slice {arch!r} not present (found: {have})")


def looks_like_json(raw: bytes) -> bool:
    head = raw.lstrip()[:1]
    return head == b"{"


def parse_candidate(slice_data: bytes, pos: int) -> dict | None:
    """Parse a v6 bundle header at *pos*; return a validated description or None."""
    total = len(slice_data)
    try:
        major, minor, count = struct.unpack_from("<IIi", slice_data, pos)
        if major != 6 or minor != 0 or not 1 <= count <= 5000:
            return None
        p = pos + 12
        id_len = slice_data[p]
        if not 0 < id_len <= 200:
            return None
        p += 1
        bundle_id = slice_data[p : p + id_len].decode("utf-8", "strict")
        p += id_len
        deps_off, deps_size, rc_off, rc_size = struct.unpack_from("<qqqq", slice_data, p)
        p += 32
        flags = struct.unpack_from("<Q", slice_data, p)[0]
        p += 8

        entries: list[dict] = []
        for _ in range(count):
            if p + 26 > total:
                return None
            off, size, csize = struct.unpack_from("<qqq", slice_data, p)
            ftype = slice_data[p + 24]
            name_len = slice_data[p + 25]
            p += 26
            if not 0 < name_len <= 255 or p + name_len > total:
                return None
            name = slice_data[p : p + name_len].decode("utf-8", "strict")
            p += name_len
            if not NAME_RE.match(name) or ".." in name.split("/"):
                return None
            if off < 0 or size < 0 or csize < 0:
                return None
            if off + max(size, csize) > total:
                return None
            entries.append(
                {"name": name, "offset": off, "size": size, "compressed_size": csize, "type": ftype}
            )
    except (struct.error, UnicodeDecodeError):
        return None

    # Structural sanity: no duplicate names, executable-ish payload present, and
    # the two metadata blobs really are the JSON documents they claim to be.
    names = [e["name"] for e in entries]
    if len(set(names)) != len(names):
        return None
    if not any(n.endswith((".dll", ".dylib")) for n in names):
        return None
    try:
        rc = slice_data[rc_off : rc_off + rc_size]
        deps = slice_data[deps_off : deps_off + deps_size]
        if not looks_like_json(rc) or b"runtimeOptions" not in rc:
            return None
        if not looks_like_json(deps) or b"runtimeTarget" not in deps:
            return None
        json.loads(rc.decode("utf-8"))
        json.loads(deps.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return None

    return {
        "header_offset_in_slice": pos,
        "bundle_id": bundle_id,
        "flags": flags,
        "file_count": count,
        "entries": entries,
        "deps_json": {"offset": deps_off, "size": deps_size},
        "runtimeconfig_json": {"offset": rc_off, "size": rc_size},
        "header_end_in_slice": p,
    }


def find_bundle(slice_data: bytes) -> dict:
    """Scan the slice for a valid v6 bundle header (the trailing marker is buried
    under the code-signature blob, so we look for the header itself)."""
    needle = struct.pack("<II", 6, 0)
    start = 0
    tried = 0
    while True:
        pos = slice_data.find(needle, start)
        if pos < 0:
            break
        tried += 1
        parsed = parse_candidate(slice_data, pos)
        if parsed is not None:
            return parsed
        start = pos + 1
    raise BundleError(
        f"no valid single-file bundle header found in slice (scanned {tried} candidate offsets); "
        "the release may not be a self-contained single-file build"
    )


def extract(apphost: str, out_dir: str, arch: str, manifest_path: str | None) -> dict:
    with open(apphost, "rb") as fh:
        data = fh.read()

    slices = read_slices(data)
    sl = pick_slice(slices, arch)
    base, size = sl["offset"], sl["size"]
    slice_data = data[base : base + size]

    bundle = find_bundle(slice_data)
    files: list[dict] = []

    for entry in bundle["entries"]:
        name = entry["name"]
        target = os.path.join(out_dir, name)
        real_out = os.path.realpath(out_dir)
        if not os.path.realpath(os.path.dirname(target)).startswith(real_out):
            raise BundleError(f"refusing to write outside output dir: {name}")

        raw = slice_data[entry["offset"] : entry["offset"] + (entry["compressed_size"] or entry["size"])]
        if entry["compressed_size"]:
            try:
                raw = zlib.decompress(raw, -15)
            except zlib.error as exc:  # pragma: no cover - defensive
                raise BundleError(f"failed to inflate {name}: {exc}") from exc
        if len(raw) != entry["size"]:
            raise BundleError(
                f"size mismatch for {name}: got {len(raw)}, bundle says {entry['size']}"
            )

        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as fh:
            fh.write(raw)
        os.chmod(target, 0o644)
        files.append(
            {
                "name": name,
                "size": entry["size"],
                "type": entry["type"],
                "sha256": hashlib.sha256(raw).hexdigest(),
            }
        )

    summary = {
        "apphost": os.path.abspath(apphost),
        "apphost_sha256": hashlib.sha256(data).hexdigest(),
        "slice": {"arch": arch, "offset": base, "size": size},
        "bundle": {
            "format": 6,
            "id": bundle["bundle_id"],
            "header_offset_in_slice": bundle["header_offset_in_slice"],
            "file_count": bundle["file_count"],
        },
        "file_count": len(files),
        "assembly_count": sum(1 for f in files if f["name"].endswith(".dll")),
        "total_bytes": sum(f["size"] for f in files),
        "files": files,
    }
    if manifest_path:
        with open(manifest_path, "w", encoding="utf-8") as fh:
            json.dump(summary, fh, indent=2, sort_keys=True)
            fh.write("\n")
    return summary


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--app", required=True, help="path to Ryujinx.app (or its Contents/MacOS/Ryujinx)")
    ap.add_argument("--out", required=True, help="directory that receives the extracted payload")
    ap.add_argument("--arch", default="arm64", choices=["arm64", "x86_64"])
    ap.add_argument("--manifest", help="write a JSON manifest here")
    args = ap.parse_args(argv)

    app = os.path.abspath(args.app)
    apphost = app
    if app.endswith(".app") or os.path.isdir(app):
        apphost = os.path.join(app, "Contents", "MacOS", "Ryujinx")
    if not os.path.isfile(apphost):
        print(f"error: apphost not found: {apphost}", file=sys.stderr)
        return 2

    os.makedirs(args.out, exist_ok=True)
    try:
        summary = extract(apphost, args.out, args.arch, args.manifest)
    except BundleError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 3
    except OSError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    print(
        "extracted {file_count} files ({assembly_count} assemblies, {total_mb:.1f} MiB) "
        "from a v6 bundle in the {arch} slice at offset {off}".format(
            file_count=summary["file_count"],
            assembly_count=summary["assembly_count"],
            total_mb=summary["total_bytes"] / (1024 * 1024),
            arch=summary["slice"]["arch"],
            off=summary["slice"]["offset"],
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
