#!/usr/bin/env bash
# =============================================================================
# build-native-app.sh
#
# Rebuild a native arm64 Ryujinx.app from the *official* macOS release tarball,
# a private .NET 11 runtime and the bundled C launcher. Every input is either an
# official artifact or a file in this repository.
#
# Pipeline
#   1. unpack the official ryujinx-*.app.tar.gz
#   2. extract the arm64 managed payload out of the .NET single-file apphost
#      (the official app ships *one* executable; the DLLs live inside it)
#   3. assemble Ryujinx.app: managed payload + private .NET 11 runtime + launcher
#   4. adhoc-sign the bundle (and the private runtime muxer, which is the
#      process main image after execv -- see the note in step 4)
#   5. verify (lipo / codesign --verify --deep --strict / launch smoke test)
#   6. optionally install over an existing bundle (timestamped backup first)
#
# Design rules
#   * one command rebuilds the app; repeated runs are idempotent
#   * nothing is ever written to Ryujinx user-data directories
#     (~/Library/Application Support/Ryujinx, ~/Library/Logs/Ryujinx)
#   * the previous .app is backed up before it is replaced, and --rollback
#     restores it
#
# Usage: see scripts/README.md or run with --help
# =============================================================================
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
LIB_DIR="$SCRIPT_DIR/lib"

EXTRACTOR="$LIB_DIR/extract-apphost-payload.py"
LAUNCHER_SRC="$LIB_DIR/launcher.c"

# The official macOS payload ships a trimmed CommunityToolkit.Mvvm (18 types, no
# PropertyChanging). Ryujinx's own BaseModel overrides add_PropertyChanging, so
# the trimmed build throws TypeLoadException as soon as a window is created.
# Pin the canonical NuGet assembly instead; see scripts/README.md section 12.
TOOLKIT_VERSION="8.4.2"
TOOLKIT_SHA256="19b2144fed9600d58a742a5a4a5fd7b10d4d0d2c2e79f5d8019307cf5657044f"
TOOLKIT_LIB="lib/net8.0/CommunityToolkit.Mvvm.dll"
TOOLKIT_URL="https://api.nuget.org/v3-flatcontainer/communitytoolkit.mvvm/8.4.2/communitytoolkit.mvvm.8.4.2.nupkg"
TOOLKIT_CACHE_DIR="${RYUJINX_TOOLKIT_CACHE:-$HOME/Library/Caches/ryujinx-build}"

# ---------------------------------------------------------------- defaults ---
TARBALL=""
OUT=""
DEST="/Applications/Ryujinx.app"
DOTNET_ROOT_OPT=""
RUNTIME_VERSION=""
TOOLKIT_OPT=""
INSTALL=0
FORCE=0
OUT_EXPLICIT=0
PUBLISH=1
ROLLBACK=0
CHECK=0
SMOKE=1
SMOKE_TIMEOUT=15
ISOLATE_CONFIG=0
ROSETTA=0
KEEP_WORK=0
VERBOSE=0

# ------------------------------------------------------------------ output ---
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_BLUE=$'\033[34m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_BLUE=""
fi

log()  { printf '%s==>%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
step() { printf '\n%s[%s]%s %s%s%s\n' "$C_DIM" "$1" "$C_RESET" "$C_BOLD" "$2" "$C_RESET"; }
ok()   { printf '%s  ok%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%swarn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%serror%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

on_error() {
    printf '\n%serror%s build failed at line %s: %s\n' "$C_RED" "$C_RESET" "$1" "$2" >&2
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

usage() {
    cat <<'USAGE'
build-native-app.sh - rebuild a native arm64 Ryujinx.app from the official release

Usage
  scripts/build-native-app.sh [options]

Options
  --tarball PATH        official ryujinx-*-macos_*.app.tar.gz
                        (default: newest ~/Downloads/ryujinx-*macos*.app.tar.gz)
  --out PATH            where the rebuilt .app is written (default: ./Ryujinx.app)
  --dotnet-root PATH    dotnet installation that provides the .NET 11 runtime
                        (default: $DOTNET_ROOT, /usr/local/share/dotnet, ~/.dotnet)
  --runtime VERSION     Microsoft.NETCore.App version to embed
                        (default: newest 11.x found under --dotnet-root)
  --toolkit PATH        CommunityToolkit.Mvvm.dll (8.x, net8.0 build) to use instead
                        of the trimmed assembly shipped in the official payload
                        (default: NuGet cache, then download 8.4.2 with pinned sha256)
  --install             replace --dest with the rebuilt app (backup first)
  --dest PATH           install target (default: /Applications/Ryujinx.app)
  --force               install even if another Ryujinx instance is running
  --rollback            restore the newest <dest>.bak-* backup and exit
  --check               rebuild and compare with --out instead of writing it
  --no-smoke            skip the launch smoke test
  --isolate-config      smoke-test with Config.json isolation: CFFIXED_USER_HOME
                        plus sandbox-exec deny-write on the real data directories
                        (HOME alone does NOT isolate Config.json; see README)
  --rosetta             build the official universal bundle thinned to x86_64
                        (Rosetta fallback baseline) instead of the native .NET 11 app;
                        keeps the official embedded runtime, only re-signs
  --smoke-timeout SEC   how long the smoke launch must stay alive (default 15)
  --keep-work           keep the temporary work directory
  -v, --verbose         echo every command (bash -x)
  -h, --help            this text

Examples
  scripts/build-native-app.sh                    # build ./Ryujinx.app and verify
  scripts/build-native-app.sh --install          # rebuild + replace /Applications/Ryujinx.app
  scripts/build-native-app.sh --install --dest ~/Applications/Ryujinx.app
  scripts/build-native-app.sh --rollback         # undo the last --install
  scripts/build-native-app.sh --check            # is ./Ryujinx.app reproducible?
USAGE
}

# --------------------------------------------------------------- arguments ---
while [ $# -gt 0 ]; do
    case "$1" in
        --tarball)         TARBALL="${2:?--tarball needs a path}"; shift 2 ;;
        --tarball=*)       TARBALL="${1#*=}"; shift ;;
        --out)             OUT="${2:?--out needs a path}"; OUT_EXPLICIT=1; shift 2 ;;
        --out=*)           OUT="${1#*=}"; OUT_EXPLICIT=1; shift ;;
        --dest)            DEST="${2:?--dest needs a path}"; shift 2 ;;
        --dest=*)          DEST="${1#*=}"; shift ;;
        --dotnet-root)     DOTNET_ROOT_OPT="${2:?--dotnet-root needs a path}"; shift 2 ;;
        --dotnet-root=*)   DOTNET_ROOT_OPT="${1#*=}"; shift ;;
        --runtime)         RUNTIME_VERSION="${2:?--runtime needs a version}"; shift 2 ;;
        --runtime=*)       RUNTIME_VERSION="${1#*=}"; shift ;;
        --toolkit)         TOOLKIT_OPT="${2:?--toolkit needs a path}"; shift 2 ;;
        --toolkit=*)       TOOLKIT_OPT="${1#*=}"; shift ;;
        --install)         INSTALL=1; shift ;;
        --force)           FORCE=1; shift ;;
        --rollback)        ROLLBACK=1; shift ;;
        --check)           CHECK=1; shift ;;
        --no-smoke)        SMOKE=0; shift ;;
        --isolate-config)  ISOLATE_CONFIG=1; shift ;;
        --rosetta)         ROSETTA=1; shift ;;
        --smoke-timeout)   SMOKE_TIMEOUT="${2:?--smoke-timeout needs seconds}"; shift 2 ;;
        --smoke-timeout=*) SMOKE_TIMEOUT="${1#*=}"; shift ;;
        --keep-work)       KEEP_WORK=1; shift ;;
        -v|--verbose)      VERBOSE=1; shift ;;
        -h|--help)         usage; exit 0 ;;
        *)                 die "unknown option: $1 (try --help)" ;;
    esac
done

if [ "$VERBOSE" = 1 ]; then
    set -x
fi

if [ -z "$OUT" ]; then
    OUT="$PWD/Ryujinx.app"
fi

# ---------------------------------------------------------------- helpers ----
require_cmd() {
    local c
    for c in "$@"; do
        if ! command -v "$c" >/dev/null 2>&1; then
            die "required command not found: $c"
        fi
    done
}

abs_path() {
    python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"
}

sha256_file() {
    shasum -a 256 "$1" | cut -d' ' -f1
}

plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true
}

latest_version() {
    # Read versions on stdin, print the numeric-highest one (portable: no sort -V).
    python3 -c '
import sys
vals = [line.strip() for line in sys.stdin if line.strip()]
def key(v):
    return tuple(int(p) if p.isdigit() else 0 for p in v.split("."))
print(max(vals, key=key) if vals else "")
'
}

is_user_data_path() {
    case "$1" in
        "$HOME/Library/Application Support/Ryujinx"*) return 0 ;;
        "$HOME/Library/Logs/Ryujinx"*)               return 0 ;;
        "$HOME/Library/Application Support"*)        return 0 ;;
        *)                                           return 1 ;;
    esac
}

write_sandbox_profile() {
    # deny-write profile for the real user-data dirs; reads stay allowed.
    local out=$1 dirs="" d
    for d in "$HOME/Library/Application Support/Ryujinx" "$HOME/Library/Logs/Ryujinx" "$HOME/Ryujinx"; do
        dirs="$dirs (subpath \"$d\")"
    done
    cat > "$out" <<EOF
(version 1)
(allow default)
(deny file-write*$dirs)
EOF
}

launcher_env_names() {
    # Single source of truth: every getenv("RYUJINX_*") the launcher source uses.
    python3 - "$LAUNCHER_SRC" <<'PY'
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read()
for name in sorted(set(re.findall(r'getenv\("(RYUJINX_[A-Z0-9_]+)"\)', src))):
    print(name)
PY
}

launcher_strings_dump() {
    # grep -q over a pipe can SIGPIPE strings under pipefail; dump once instead.
    strings -a "$1" > "$WORK/launcher.strings" 2>/dev/null || true
}

launcher_has_string() {
    launcher_strings_dump "$1"
    grep -qx "$2" "$WORK/launcher.strings"
}

launcher_contract_ok() {
    # $1 = launcher binary; fails when it misses any RYUJINX_* the source uses.
    local bin=$1 names name missing=""
    names=$(launcher_env_names)
    if [ -z "$names" ]; then
        echo "launcher source declares no RYUJINX_* variables" >&2
        return 1
    fi
    launcher_strings_dump "$bin"
    for name in $names; do
        if ! grep -qx "$name" "$WORK/launcher.strings"; then
            missing="$missing $name"
        fi
    done
    if [ -n "$missing" ]; then
        echo "launcher binary is stale or unrelated; missing env vars:$missing" >&2
        return 1
    fi
}

launcher_has_pal_knob() {
    launcher_has_string "$1" "PAL_MachExceptionMode"
}

launcher_has_no_fake_knobs() {
    launcher_strings_dump "$1"
    ! grep -Eq 'DOTNET_EnableMachExceptions|COMPlus_EnableMachExceptions' "$WORK/launcher.strings"
}

have_propertychanging() {
    # Metadata string heuristic: a method named add_PropertyChanging exists iff the
    # event is compiled into the assembly. The trimmed official build lacks it.
    python3 -c 'import sys
data = open(sys.argv[1], "rb").read()
sys.exit(0 if b"add_PropertyChanging" in data else 1)' "$1"
}

ensure_usable_toolkit() {
    # $1 = CommunityToolkit.Mvvm.dll inside the staged app
    local dst=$1
    local src="" cache vendor got nupkg origin=""
    TOOLKIT_SOURCE="official"

    if [ -n "$TOOLKIT_OPT" ]; then
        [ -f "$TOOLKIT_OPT" ] || die "--toolkit not found: $TOOLKIT_OPT"
        have_propertychanging "$TOOLKIT_OPT" || die "--toolkit assembly has no PropertyChanging: $TOOLKIT_OPT"
        cp -p "$TOOLKIT_OPT" "$dst"
        TOOLKIT_SOURCE="custom"
        ok "toolkit: using $(basename -- "$TOOLKIT_OPT")"
        return 0
    fi

    if have_propertychanging "$dst"; then
        ok "toolkit: official payload already exposes PropertyChanging"
        return 0
    fi

    warn "official payload ships a trimmed CommunityToolkit.Mvvm without PropertyChanging"
    warn "Ryujinx BaseModel overrides that event, so the window would fail with TypeLoadException"

    cache="$TOOLKIT_CACHE_DIR/CommunityToolkit.Mvvm.$TOOLKIT_VERSION.net8.0.dll"
    vendor="$LIB_DIR/vendor/CommunityToolkit.Mvvm.$TOOLKIT_VERSION.net8.0.dll"

    if [ -f "$cache" ] && [ "$(sha256_file "$cache")" = "$TOOLKIT_SHA256" ]; then
        src=$cache
        origin="cache"
    elif [ -f "$vendor" ] && [ "$(sha256_file "$vendor")" = "$TOOLKIT_SHA256" ]; then
        src=$vendor
        origin="vendor"
    else
        require_cmd curl unzip
        mkdir -p "$TOOLKIT_CACHE_DIR"
        nupkg="$TOOLKIT_CACHE_DIR/communitytoolkit.mvvm.$TOOLKIT_VERSION.nupkg"
        log "downloading CommunityToolkit.Mvvm $TOOLKIT_VERSION from nuget.org"
        if ! curl -fsSL --max-time 120 -o "$nupkg" "$TOOLKIT_URL"; then
            die "toolkit download failed; seed $cache or pass --toolkit PATH for an offline build"
        fi
        if ! unzip -p "$nupkg" "$TOOLKIT_LIB" > "$cache"; then
            rm -f "$cache"
            die "cannot extract $TOOLKIT_LIB from $nupkg"
        fi
        got=$(sha256_file "$cache")
        if [ "$got" != "$TOOLKIT_SHA256" ]; then
            rm -f "$cache"
            die "toolkit checksum mismatch: got $got, want $TOOLKIT_SHA256"
        fi
        src=$cache
        origin="download"
    fi

    # Normalised provenance so build-info.json stays identical between a fresh
    # download and a warm cache (both are the pinned NuGet bits).
    TOOLKIT_SOURCE="nuget"
    cp -p "$src" "$dst"
    ok "toolkit: replaced with CommunityToolkit.Mvvm $TOOLKIT_VERSION net8.0 ($origin)"
}

# ------------------------------------------------------------- preflight -----
step 0 "preflight"
[ "$(uname -s)" = "Darwin" ] || die "this builder targets macOS (found $(uname -s))"
[ "$(uname -m)" = "arm64" ]  || die "this builder targets Apple Silicon (found $(uname -m))"
require_cmd python3 clang codesign lipo plutil ditto tar shasum find
[ -f "$EXTRACTOR" ]    || die "missing helper: $EXTRACTOR"
[ -f "$LAUNCHER_SRC" ] || die "missing launcher source: $LAUNCHER_SRC"
ok "macOS $(sw_vers -productVersion) on $(uname -m)"

if [ "$ROSETTA" = 1 ]; then
    require_cmd arch lipo
    if ! arch -x86_64 /usr/bin/true >/dev/null 2>&1; then
        die "Rosetta is not available; install it with: softwareupdate --install-rosetta --agree-to-license"
    fi
    ok "Rosetta x86_64 available (--rosetta mode: official runtime, no .NET 11 injection)"
else
if [ -n "${DOTNET_ROOT:-}" ] && [ -z "$DOTNET_ROOT_OPT" ]; then
    DOTNET_ROOT_OPT="${DOTNET_ROOT:-}"
fi

resolve_dotnet_root() {
    local cand
    for cand in "$DOTNET_ROOT_OPT" "/usr/local/share/dotnet" "$HOME/.dotnet"; do
        if [ -n "$cand" ] && [ -x "$cand/dotnet" ] && [ -d "$cand/shared/Microsoft.NETCore.App" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    if command -v dotnet >/dev/null 2>&1; then
        cand=$(cd -- "$(dirname -- "$(command -v dotnet)")" && pwd)
        if [ -d "$cand/shared/Microsoft.NETCore.App" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    fi
    return 1
}

DOTNET_SRC=$(resolve_dotnet_root) || die "no dotnet installation with shared/Microsoft.NETCore.App found; pass --dotnet-root"
ok "dotnet root: $DOTNET_SRC"

if [ -z "$RUNTIME_VERSION" ]; then
    RUNTIME_VERSION=$(find "$DOTNET_SRC/shared/Microsoft.NETCore.App" -maxdepth 1 -mindepth 1 -type d -exec basename {} \; \
        | grep -E '^11\.' | latest_version)
fi
if [ -z "$RUNTIME_VERSION" ]; then
    die "no .NET 11 runtime under $DOTNET_SRC/shared/Microsoft.NETCore.App"
fi
RUNTIME_DIR="$DOTNET_SRC/shared/Microsoft.NETCore.App/$RUNTIME_VERSION"
[ -d "$RUNTIME_DIR" ] || die "runtime directory not found: $RUNTIME_DIR"
case "$RUNTIME_VERSION" in
    11.*) : ;;
    *) warn "runtime $RUNTIME_VERSION is not 11.x; macOS 27 behaviour was verified with 11.x only" ;;
esac
ok "runtime: Microsoft.NETCore.App $RUNTIME_VERSION"

FXR_VERSION=$(find "$DOTNET_SRC/host/fxr" -maxdepth 1 -mindepth 1 -type d -exec basename {} \; | latest_version)
[ -n "$FXR_VERSION" ] || die "no host/fxr under $DOTNET_SRC"
[ -x "$DOTNET_SRC/dotnet" ] || die "missing dotnet host: $DOTNET_SRC/dotnet"
ok "hostfxr: $FXR_VERSION"
fi

# ---------------------------------------------------------------- tarball ----
if [ -z "$TARBALL" ] && [ -f "$HOME/Downloads/ryujinx-1.4.0-macos_universal.app.tar.gz" ]; then
    TARBALL="$HOME/Downloads/ryujinx-1.4.0-macos_universal.app.tar.gz"
fi
if [ -z "$TARBALL" ]; then
    TARBALL=$(find "$HOME/Downloads" -maxdepth 1 -name 'ryujinx-*macos*.app.tar.gz' -print 2>/dev/null \
        | sort | tail -1 || true)
fi
if [ -z "$TARBALL" ] || [ ! -f "$TARBALL" ]; then
    die "official tarball not found; download ryujinx-1.4.0-macos_universal.app.tar.gz or pass --tarball PATH"
fi
TARBALL=$(abs_path "$TARBALL")
ok "source tarball: $TARBALL"

# ------------------------------------------------------------- rollback ------
if [ "$ROLLBACK" = 1 ]; then
    step 1 "rollback"
    DEST_ABS=$(abs_path "$DEST")
    if is_user_data_path "$DEST_ABS"; then
        die "refusing to touch Ryujinx user data: $DEST_ABS"
    fi
    backups=$(find "$(dirname -- "$DEST_ABS")" -maxdepth 1 -name "$(basename -- "$DEST_ABS").bak-*" -print 2>/dev/null | sort || true)
    if [ -z "$backups" ]; then
        die "no backup found for $DEST_ABS (looked for $(basename -- "$DEST_ABS").bak-*)"
    fi
    newest=$(printf '%s\n' "$backups" | tail -1)
    [ -d "$newest" ] || die "backup is not a bundle: $newest"
    if [ -e "$DEST_ABS" ]; then
        retired="$DEST_ABS.replaced-$(date +%Y%m%d-%H%M%S)"
        mv "$DEST_ABS" "$retired"
        log "current bundle moved to $retired"
    fi
    ditto "$newest" "$DEST_ABS"
    rm -rf "$newest"
    ok "restored $DEST_ABS from $newest"
    exit 0
fi

# ------------------------------------------------------------ work dir -------
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ryujinx-build.XXXXXXXX") || die "cannot create work directory"

# A plain --install does not need a second 178 MiB copy next to the repository.
if [ "$INSTALL" = 1 ] && [ "$OUT_EXPLICIT" = 0 ] && [ "$CHECK" = 0 ]; then
    OUT="$WORK/install/Ryujinx.app"
    PUBLISH=0
fi
cleanup() {
    if [ "$KEEP_WORK" = 1 ]; then
        printf 'work directory kept: %s\n' "$WORK"
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------------- unpack -----
step 1 "unpack official bundle"
mkdir -p "$WORK/src"
tar -xzf "$TARBALL" -C "$WORK/src"
SRC_APP=$(find "$WORK/src" -maxdepth 3 -type d -name 'Ryujinx.app' -print 2>/dev/null | sort | head -1 || true)
[ -n "$SRC_APP" ] || die "no Ryujinx.app inside $TARBALL"
SRC_INFO="$SRC_APP/Contents/Info.plist"
[ -f "$SRC_INFO" ] || die "bundle has no Info.plist: $SRC_APP"
BUNDLE_ID=$(plist_value "$SRC_INFO" CFBundleIdentifier)
[ "$BUNDLE_ID" = "org.ryujinx.Ryujinx" ] || die "unexpected CFBundleIdentifier: $BUNDLE_ID"
APP_VERSION=$(plist_value "$SRC_INFO" CFBundleVersion)
APP_LONG_VERSION=$(plist_value "$SRC_INFO" CFBundleLongVersionString)
ok "official bundle $APP_LONG_VERSION ($APP_VERSION)"

# ------------------------------------------------------ rosetta baseline -----
build_rosetta_baseline() {
    step 2 "assemble Rosetta (x86_64) baseline"
    APP="$WORK/app/Ryujinx.app"
    ditto "$SRC_APP" "$APP"
    BIN="$APP/Contents/MacOS/Ryujinx"
    original_archs=$(lipo -archs "$BIN")
    case "$original_archs" in
        *x86_64*) : ;;
        *) die "official apphost has no x86_64 slice (archs: $original_archs)" ;;
    esac
    lipo -thin x86_64 "$BIN" -output "$WORK/Ryujinx.x86_64"
    chmod 755 "$WORK/Ryujinx.x86_64"
    mv "$WORK/Ryujinx.x86_64" "$BIN"
    rm -rf "$APP/Contents/_CodeSignature"
    ok "apphost thinned: $original_archs -> $(lipo -archs "$BIN")"
    ok "embedded runtime kept as shipped (self-contained .NET 10; no .NET 11 injection)"

    step 3 "write provenance"
    python3 - "$APP/Contents/Resources/build-info.json" "$TARBALL" "$APP_VERSION" "$APP_LONG_VERSION" "$original_archs" <<'PY'
import hashlib
import json
import os
import sys

out, tarball, version, long_version, original = sys.argv[1:6]
h = hashlib.sha256()
with open(tarball, "rb") as fh:
    for chunk in iter(lambda: fh.read(1 << 20), b""):
        h.update(chunk)
info = {
    "schema": 1,
    "generator": "scripts/build-native-app.sh --rosetta",
    "mode": "rosetta-x86_64",
    "source": {
        "tarball": os.path.basename(tarball),
        "tarball_sha256": h.hexdigest(),
        "version": version,
        "long_version": long_version,
    },
    "runtime": {"kind": "official-self-contained", "arch": "x86_64"},
    "arch": {"original": original, "apphost": "x86_64"},
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(info, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
    ok "provenance: Contents/Resources/build-info.json (mode=rosetta-x86_64)"

    step 4 "adhoc sign (full entitlements)"
    ENTITLEMENTS="$WORK/entitlements.plist"
    cat > "$ENTITLEMENTS" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.cs.allow-jit</key><true/>
    <key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
    <key>com.apple.security.cs.allow-dyld-environment-variables</key><true/>
    <key>com.apple.security.cs.disable-library-validation</key><true/>
    <key>com.apple.security.cs.disable-executable-page-protection</key><true/>
    <key>com.apple.security.cs.debugger</key><true/>
    <key>com.apple.security.get-task-allow</key><true/>
    <key>com.apple.security.hypervisor</key><true/>
</dict>
</plist>
PLIST
    codesign --force --deep --sign - --timestamp=none --entitlements "$ENTITLEMENTS" "$APP"
    ok "signed (adhoc)"

    step 5 "self-check"
    [ "$(lipo -archs "$BIN")" = "x86_64" ] || die "apphost is not x86_64-only: $(lipo -archs "$BIN")"
    ok "apphost is x86_64 only"
    codesign --verify --deep --strict "$APP" >/dev/null 2>&1 || die "codesign verification failed"
    ok "codesign verifies (deep+strict)"
    if codesign -d --entitlements :- "$APP" 2>/dev/null | grep -q com.apple.security.hypervisor; then
        ok "hypervisor entitlement present"
    else
        die "hypervisor entitlement missing"
    fi
    [ -f "$APP/Contents/Info.plist" ] || die "Info.plist missing"
    ok "official bundle layout intact (runtime and payload stay inside the single-file apphost)"

    if [ "$SMOKE" = 1 ]; then
        step 6 "Rosetta launch smoke test (${SMOKE_TIMEOUT}s)"
        SMOKE_HOME="$WORK/smoke-home"
        mkdir -p "$SMOKE_HOME"
        IPS_MARKER="$WORK/ips.marker"
        touch "$IPS_MARKER"
        HOME="$SMOKE_HOME" CFFIXED_USER_HOME="$SMOKE_HOME" \
            XDG_CONFIG_HOME="$SMOKE_HOME/.config" XDG_DATA_HOME="$SMOKE_HOME/.local/share" \
            "$BIN" > "$WORK/rosetta-console.log" 2>&1 &
        smoke_pid=$!
        elapsed=0
        while [ "$elapsed" -lt "$SMOKE_TIMEOUT" ]; do
            if ! kill -0 "$smoke_pid" 2>/dev/null; then
                break
            fi
            sleep 1
            elapsed=$((elapsed + 1))
        done
        alive=0
        if kill -0 "$smoke_pid" 2>/dev/null; then
            alive=1
            kill "$smoke_pid" 2>/dev/null || true
        fi
        wait "$smoke_pid" 2>/dev/null || true

        SMOKE_LOG=$(find "$SMOKE_HOME/Library/Logs/Ryujinx" -maxdepth 1 -name 'Ryujinx_*.log' -print 2>/dev/null | sort | tail -1)
        [ -n "$SMOKE_LOG" ] && [ -f "$SMOKE_LOG" ] || die "Rosetta smoke: no Ryujinx log under $SMOKE_HOME"
        grep -a -q 'Ryujinx Version:' "$SMOKE_LOG" || { tail -30 "$SMOKE_LOG" >&2; die "Rosetta smoke: managed app never started"; }
        if grep -a -q 'Failed to create CoreCLR' "$WORK/rosetta-console.log" "$SMOKE_LOG"; then
            tail -30 "$WORK/rosetta-console.log" >&2
            die "Rosetta smoke: CoreCLR failed under Rosetta"
        fi
        runtime_line=$(grep -a -m1 '\.NET Runtime:' "$SMOKE_LOG" || true)
        case "$runtime_line" in
            *'.NET 10'*) ok "official .NET 10 runtime started under Rosetta: ${runtime_line##*|N| }" ;;
            *) die "Rosetta smoke: expected the official .NET 10 runtime, got: ${runtime_line:-<none>}" ;;
        esac
        if [ "$alive" = 1 ]; then
            ok "process stayed alive for ${elapsed}s"
        else
            warn "process exited within ${SMOKE_TIMEOUT}s (GUI may be busy/locked); managed startup was verified"
        fi
        new_ips=$(find "$HOME/Library/Logs/DiagnosticReports" "$HOME/Library/Logs/DiagnosticReports/Retired" \
            -maxdepth 1 -name '*.ips' -newer "$IPS_MARKER" -print 2>/dev/null | head -5 || true)
        if [ -n "$new_ips" ]; then
            if grep -l 'EXC_GUARD' $new_ips >/dev/null 2>&1; then
                printf '%s\n' "$new_ips" >&2
                die "Rosetta baseline produced EXC_GUARD crash reports - STOP and report upstream"
            fi
            warn "new crash report(s) during Rosetta smoke (not EXC_GUARD): $new_ips"
        else
            ok "no new .ips crash report"
        fi
    else
        step 6 "Rosetta launch smoke test"
        warn "skipped (--no-smoke)"
    fi

    step 7 "publish"
    OUT_ABS=$(abs_path "$OUT")
    if is_user_data_path "$OUT_ABS"; then
        die "refusing to write into Ryujinx user data: $OUT_ABS"
    fi
    if [ "$CHECK" = 1 ]; then
        [ -d "$OUT_ABS" ] || die "--check needs an existing bundle at $OUT_ABS"
        if diff -rq "$OUT_ABS" "$APP" >/dev/null 2>&1; then
            ok "reproducible: $OUT_ABS is identical to the rebuild"
            exit 0
        fi
        printf '%snot reproducible%s: differences between %s and the rebuild:\n' "$C_RED" "$C_RESET" "$OUT_ABS" >&2
        diff -rq "$OUT_ABS" "$APP" 2>&1 | head -20 >&2
        exit 1
    fi
    if [ "$INSTALL" = 1 ]; then
        die "--rosetta publishes with --out only; install it manually after review"
    fi
    if [ -e "$OUT_ABS" ]; then
        rm -rf "$OUT_ABS"
    fi
    mkdir -p "$(dirname -- "$OUT_ABS")"
    ditto "$APP" "$OUT_ABS"
    ok "bundle written: $OUT_ABS ($(du -sm "$OUT_ABS" | cut -f1) MiB)"
    printf '\n%sdone%s %s (rosetta baseline)\n' "$C_GREEN" "$C_RESET" "$OUT_ABS"
}

if [ "$ROSETTA" = 1 ]; then
    build_rosetta_baseline
    exit 0
fi

# --------------------------------------------------------------- payload -----
step 2 "extract arm64 managed payload from the single-file apphost"
python3 "$EXTRACTOR" \
    --app "$SRC_APP" \
    --out "$WORK/payload" \
    --arch arm64 \
    --manifest "$WORK/payload.json"

BUNDLE_FILES=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["bundle"]["file_count"])' "$WORK/payload.json")
BUNDLE_ASSEMBLIES=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["assembly_count"])' "$WORK/payload.json")
BUNDLE_HEADER=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["bundle"]["header_offset_in_slice"])' "$WORK/payload.json")
SLICE_OFFSET=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["slice"]["offset"])' "$WORK/payload.json")
ok "bundle v6: $BUNDLE_FILES files / $BUNDLE_ASSEMBLIES assemblies (slice offset $SLICE_OFFSET, header +$BUNDLE_HEADER)"

# --------------------------------------------------------------- assemble ----
step 3 "assemble Ryujinx.app"
APP="$WORK/app/Ryujinx.app"
CONTENTS="$APP/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources/app" "$CONTENTS/Frameworks"

cp -p "$SRC_INFO" "$CONTENTS/Info.plist"
if [ -f "$SRC_APP/Contents/PkgInfo" ]; then
    cp -p "$SRC_APP/Contents/PkgInfo" "$CONTENTS/PkgInfo"
fi
for asset in Assets.car Ryujinx.icns THIRDPARTY.md; do
    if [ -f "$SRC_APP/Contents/Resources/$asset" ]; then
        cp -p "$SRC_APP/Contents/Resources/$asset" "$CONTENTS/Resources/$asset"
    fi
done
# Deliberately not copied: updater.sh - an in-app update would replace the
# launcher and drop the macOS 27 compatibility shims.

set -- "$SRC_APP/Contents/Frameworks/"*.dylib
if [ ! -e "$1" ]; then
    die "official bundle has no Frameworks/*.dylib"
fi
cp -p "$SRC_APP/Contents/Frameworks/"*.dylib "$CONTENTS/Frameworks/"
FRAMEWORK_COUNT=$(find "$CONTENTS/Frameworks" -maxdepth 1 -name '*.dylib' | wc -l | tr -d ' ')
ok "native libraries: $FRAMEWORK_COUNT dylibs"

# Managed payload: keep application/third-party assemblies, drop the framework
# assemblies that the private .NET 11 runtime already provides. Shipping the
# net10 copies would shadow System.* on an 11.0 runtime.
kept=0
shadowed=0
while IFS= read -r -d '' f; do
    rel="${f#"$WORK/payload/"}"
    base="${rel##*/}"
    if [ -e "$RUNTIME_DIR/$base" ]; then
        shadowed=$((shadowed + 1))
        continue
    fi
    mkdir -p "$CONTENTS/Resources/app/$(dirname -- "$rel")"
    cp -p "$f" "$CONTENTS/Resources/app/$rel"
    kept=$((kept + 1))
done < <(find "$WORK/payload" -type f -name '*.dll' -print0)
[ "$kept" -gt 0 ] || die "no assemblies were packaged"
[ -f "$CONTENTS/Resources/app/Ryujinx.dll" ] || die "Ryujinx.dll missing from payload"
ok "assemblies: $kept packaged, $shadowed deferred to the .NET 11 runtime"

# The official payload's CommunityToolkit.Mvvm is trimmed and misses the
# PropertyChanging event that Ryujinx.Ava.UI.ViewModels.BaseModel overrides.
# Swap in the pinned upstream assembly before signing.
TOOLKIT_DST="$CONTENTS/Resources/app/CommunityToolkit.Mvvm.dll"
[ -f "$TOOLKIT_DST" ] || die "CommunityToolkit.Mvvm.dll missing from the payload"
ensure_usable_toolkit "$TOOLKIT_DST"
TOOLKIT_HASH=$(sha256_file "$TOOLKIT_DST")

# runtimeconfig.json: the official one describes a self-contained net10.0 build.
# Rewrite it for the framework-dependent net11.0 layout we are creating.
python3 - "$WORK/payload/Ryujinx.runtimeconfig.json" "$CONTENTS/Resources/app/Ryujinx.runtimeconfig.json" "$RUNTIME_VERSION" <<'PY'
import json
import sys

src, dst, version = sys.argv[1], sys.argv[2], sys.argv[3]
with open(src, encoding="utf-8") as fh:
    options = json.load(fh)["runtimeOptions"]

# Self-contained publish metadata is invalid once we host on a shared runtime.
options.pop("includedFrameworks", None)
options["tfm"] = "net11.0"
options["framework"] = {"name": "Microsoft.NETCore.App", "version": version}
options["rollForward"] = "latestPatch"

with open(dst, "w", encoding="utf-8") as fh:
    json.dump({"runtimeOptions": options}, fh, indent=2)
    fh.write("\n")
PY
ok "runtimeconfig.json rewritten for net11.0 / Microsoft.NETCore.App $RUNTIME_VERSION"

# Private runtime: host + hostfxr + shared framework only.
DOTNET_DST="$CONTENTS/Resources/dotnet"
mkdir -p "$DOTNET_DST/host/fxr" "$DOTNET_DST/shared/Microsoft.NETCore.App"
cp -p "$DOTNET_SRC/dotnet" "$DOTNET_DST/dotnet"
cp -R "$DOTNET_SRC/host/fxr/$FXR_VERSION" "$DOTNET_DST/host/fxr/"
cp -R "$RUNTIME_DIR" "$DOTNET_DST/shared/Microsoft.NETCore.App/"
RUNTIME_MB=$(du -sm "$DOTNET_DST" | cut -f1)
ok "private runtime embedded: ${RUNTIME_MB} MiB"

# Launcher.
clang -arch arm64 -mmacosx-version-min=12.0 -O2 -Wall -Wextra \
    -o "$CONTENTS/MacOS/Ryujinx" "$LAUNCHER_SRC"
chmod 755 "$CONTENTS/MacOS/Ryujinx"
ok "launcher built: $(lipo -archs "$CONTENTS/MacOS/Ryujinx")"

# Provenance record (deterministic: no timestamps, no random values).
python3 - "$CONTENTS/Resources/build-info.json" \
    "$TARBALL" "$APP_VERSION" "$APP_LONG_VERSION" \
    "$RUNTIME_VERSION" "$FXR_VERSION" "$DOTNET_SRC" "$LAUNCHER_SRC" \
    "$BUNDLE_FILES" "$BUNDLE_ASSEMBLIES" "$BUNDLE_HEADER" "$SLICE_OFFSET" \
    "$kept" "$shadowed" "$FRAMEWORK_COUNT" \
    "$TOOLKIT_VERSION" "$TOOLKIT_SOURCE" "$TOOLKIT_HASH" <<'PY'
import hashlib
import json
import os
import sys

(out, tarball, app_version, app_long_version,
 runtime_version, fxr_version, dotnet_src, launcher_src,
 bundle_files, bundle_assemblies, bundle_header, slice_offset,
 kept, shadowed, framework_count,
 toolkit_version, toolkit_source, toolkit_hash) = sys.argv[1:19]


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


info = {
    "schema": 1,
    "generator": "scripts/build-native-app.sh",
    "source": {
        "tarball": os.path.basename(tarball),
        "tarball_sha256": sha(tarball),
        "version": app_version,
        "long_version": app_long_version,
    },
    "bundle": {
        "format": 6,
        "files": int(bundle_files),
        "assemblies": int(bundle_assemblies),
        "header_offset_in_slice": int(bundle_header),
        "slice_offset": int(slice_offset),
        "slice_arch": "arm64",
    },
    "runtime": {
        "version": runtime_version,
        "fxr": fxr_version,
        "source": dotnet_src,
    },
    "packaging": {
        "assemblies_packaged": int(kept),
        "framework_assemblies_deferred_to_runtime": int(shadowed),
        "native_libraries": int(framework_count),
    },
    "toolkit": {
        "package": "CommunityToolkit.Mvvm",
        "version": toolkit_version,
        "source": toolkit_source,
        "assembly_sha256": toolkit_hash,
        "reason": "official macOS payload ships a trimmed build without PropertyChanging",
    },
    "launcher": {"source_sha256": sha(launcher_src)},
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(info, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
ok "provenance: Contents/Resources/build-info.json"

# ---------------------------------------------------------------- signing ----
step 4 "adhoc sign (full entitlements)"
ENTITLEMENTS="$WORK/entitlements.plist"
cat > "$ENTITLEMENTS" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.cs.allow-jit</key><true/>
    <key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
    <key>com.apple.security.cs.allow-dyld-environment-variables</key><true/>
    <key>com.apple.security.cs.disable-library-validation</key><true/>
    <key>com.apple.security.cs.disable-executable-page-protection</key><true/>
    <key>com.apple.security.cs.debugger</key><true/>
    <key>com.apple.security.get-task-allow</key><true/>
    <key>com.apple.security.hypervisor</key><true/>
</dict>
</plist>
PLIST

# Entitlements are honoured only on a process's *main image*. The launcher
# execv()s this muxer, so the kernel evaluates dotnet -- not libcoreclr,
# libclrjit or libhostfxr -- for com.apple.security.hypervisor; a dyld-loaded
# dylib never gets its own codesign entitlements honoured, which is why
# asserting on the dylibs would prove nothing. Microsoft ships the muxer with 4
# entitlements and no hypervisor, and codesign --deep does not descend into
# Contents/Resources, so without this explicit signature it keeps Microsoft's
# and the hypervisor backend silently degrades: hv_vm_map() returns Denied and
# the fallout surfaces much later as a SIGABRT inside coreclr's exception path.
codesign --force --sign - --timestamp=none --entitlements "$ENTITLEMENTS" \
    "$APP/Contents/Resources/dotnet/dotnet"
ok "private runtime muxer signed with the bundle entitlements"

codesign --force --deep --sign - --timestamp=none --entitlements "$ENTITLEMENTS" "$APP"
ok "signed (adhoc)"

# ------------------------------------------------------------------ checks ---
step 5 "self-check"
check_fail=0
check() {
    local label=$1
    shift
    if "$@" >/dev/null 2>&1; then
        ok "$label"
    else
        printf '%sfail%s %s\n' "$C_RED" "$C_RESET" "$label" >&2
        check_fail=$((check_fail + 1))
    fi
}

# Source/binary contract: every RYUJINX_* the launcher source reads must be
# present in the compiled binary, otherwise the installed launcher is stale.
if ! launcher_contract_ok "$CONTENTS/MacOS/Ryujinx"; then
    die "built launcher does not expose every RYUJINX_* variable declared in $LAUNCHER_SRC"
fi
ok "launcher embeds all RYUJINX_* env names ($(launcher_env_names | tr '\n' ' '))"
if launcher_has_pal_knob "$CONTENTS/MacOS/Ryujinx"; then
    ok "launcher exposes PAL_MachExceptionMode (forensic switch)"
else
    die "launcher is missing the PAL_MachExceptionMode forensic switch"
fi
if launcher_has_no_fake_knobs "$CONTENTS/MacOS/Ryujinx"; then
    ok "launcher no longer sets the fake DOTNET_/COMPlus_EnableMachExceptions knobs"
else
    die "launcher still contains the removed EnableMachExceptions knobs"
fi

launcher_is_arm64()      { [ "$(lipo -archs "$CONTENTS/MacOS/Ryujinx")" = "arm64" ]; }
has_managed_entrypoint() { [ -f "$CONTENTS/Resources/app/Ryujinx.dll" ]; }
has_private_runtime()    { [ -x "$CONTENTS/Resources/dotnet/dotnet" ] && [ -d "$CONTENTS/Resources/dotnet/shared/Microsoft.NETCore.App/$RUNTIME_VERSION" ]; }
no_duplicate_moltenvk()  { [ ! -e "$CONTENTS/Resources/app/libMoltenVK.dylib" ]; }
no_self_updater()        { [ ! -e "$CONTENTS/Resources/updater.sh" ]; }
signature_valid()        { codesign --verify --deep --strict "$APP"; }
has_hypervisor_entitlement() {
    codesign -d --entitlements :- "$APP" 2>/dev/null | grep -q com.apple.security.hypervisor
}
# The bundle-level assertion above checks the *bundle* signature; the binary
# that actually decides whether hv_vm_map() is allowed is the muxer the launcher
# execv()s. Assert on it, not on the dylibs: entitlements only bind to the
# process main image, so libcoreclr/libclrjit/libhostfxr signatures are inert.
runtime_dotnet_has_hypervisor() {
    codesign -d --entitlements :- "$APP/Contents/Resources/dotnet/dotnet" 2>/dev/null \
        | grep -q com.apple.security.hypervisor
}
toolkit_is_complete() {
    have_propertychanging "$CONTENTS/Resources/app/CommunityToolkit.Mvvm.dll"
}
runtimeconfig_is_net11() {
    python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))["runtimeOptions"]
assert d["tfm"]=="net11.0", d["tfm"]
assert d["framework"]["name"]=="Microsoft.NETCore.App"
assert d["framework"]["version"]==sys.argv[2], d["framework"]
' "$CONTENTS/Resources/app/Ryujinx.runtimeconfig.json" "$RUNTIME_VERSION"
}

check "launcher is arm64 only"          launcher_is_arm64
check "Ryujinx.dll present"             has_managed_entrypoint
check "private .NET runtime present"    has_private_runtime
check "no duplicate MoltenVK in app/"   no_duplicate_moltenvk
check "no self-updater in bundle"       no_self_updater
check "toolkit exposes PropertyChanging" toolkit_is_complete
check "codesign verifies (deep+strict)" signature_valid
check "hypervisor entitlement present"  has_hypervisor_entitlement
check "private runtime muxer carries hypervisor" runtime_dotnet_has_hypervisor
check "runtimeconfig targets net11.0"   runtimeconfig_is_net11

for f in "$CONTENTS/Frameworks/"*.dylib; do
    archs=$(lipo -archs "$f")
    case "$archs" in
        *arm64*) : ;;
        *) printf '%sfail%s %s is not arm64-capable (%s)\n' "$C_RED" "$C_RESET" "$(basename -- "$f")" "$archs" >&2
           check_fail=$((check_fail + 1)) ;;
    esac
done
ok "Frameworks/*.dylib: all arm64-capable"

# A muxer without the entitlement is not a cosmetic failure: the app still
# starts, still reports hypervisor enabled, then dies later with hv_vm_map()
# Denied inside coreclr's exception path. Fail loudly here, with the fix.
if ! runtime_dotnet_has_hypervisor; then
    die "the private runtime muxer has no com.apple.security.hypervisor:
  $APP/Contents/Resources/dotnet/dotnet
  Entitlements are honoured on the process main image only; the launcher
  execv()s this binary, so the kernel evaluates it -- not libcoreclr/libclrjit/
  libhostfxr. Re-sign it, then the bundle:
    codesign --force --sign - --timestamp=none --entitlements '$ENTITLEMENTS' '$APP/Contents/Resources/dotnet/dotnet'
    codesign --force --deep --sign - --timestamp=none --entitlements '$ENTITLEMENTS' '$APP'"
fi

[ "$check_fail" -eq 0 ] || die "$check_fail self-check(s) failed"

if [ "$SMOKE" = 1 ]; then
    step 6 "launch smoke test (${SMOKE_TIMEOUT}s)"
    running=$(pgrep -f 'Resources/app/Ryujinx\.dll' 2>/dev/null | head -1 || true)
    if [ -n "$running" ]; then
        warn "another Ryujinx instance is running (pid $running); the display link may be unavailable"
    fi
    SMOKE_HOME="$WORK/smoke-home"
    mkdir -p "$SMOKE_HOME"
    SMOKE_LOG="$WORK/smoke-console.log"
    # HOME alone does not isolate Config.json (Ryujinx resolves it through
    # NSHomeDirectory); CFFIXED_USER_HOME is what actually redirects it.
    smoke_cmd=( "$CONTENTS/MacOS/Ryujinx" )
    if [ "$ISOLATE_CONFIG" = 1 ]; then
        require_cmd sandbox-exec
        SANDBOX_PROFILE="$WORK/sandbox-isolate.sb"
        write_sandbox_profile "$SANDBOX_PROFILE"
        smoke_cmd=( sandbox-exec -f "$SANDBOX_PROFILE" "$CONTENTS/MacOS/Ryujinx" )
        ok "config isolation: CFFIXED_USER_HOME + sandbox-exec deny-write on real data dirs"
    fi
    HOME="$SMOKE_HOME" CFFIXED_USER_HOME="$SMOKE_HOME" \
        XDG_CONFIG_HOME="$SMOKE_HOME/.config" XDG_DATA_HOME="$SMOKE_HOME/.local/share" \
        RYUJINX_CONSOLE_LOG="$SMOKE_LOG" \
        "${smoke_cmd[@]}" >/dev/null 2>&1 &
    smoke_pid=$!
    elapsed=0
    while [ "$elapsed" -lt "$SMOKE_TIMEOUT" ]; do
        if ! kill -0 "$smoke_pid" 2>/dev/null; then
            break
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    alive=0
    if kill -0 "$smoke_pid" 2>/dev/null; then
        alive=1
        kill "$smoke_pid" 2>/dev/null || true
    fi
    wait "$smoke_pid" 2>/dev/null || true

    # Ryujinx's console stream contains binary fragments, hence grep -a.
    grep -a -q '==== Ryujinx launch' "$SMOKE_LOG" 2>/dev/null || die "smoke test: launcher banner missing from $SMOKE_LOG"
    if grep -a -Eq 'Failed to create CoreCLR|Could not load file or assembly|execv\(.*\) failed' "$SMOKE_LOG"; then
        printf '\n--- smoke log ---\n' >&2
        tail -40 "$SMOKE_LOG" >&2
        die "smoke test: the runtime or the payload failed to load"
    fi
    # Reaching Ryujinx's own banner proves the launcher, the private runtime,
    # the rewritten runtimeconfig and the managed payload all work together.
    grep -a -q 'Ryujinx Version:' "$SMOKE_LOG" || die "smoke test: the managed application never started (see $SMOKE_LOG)"
    grep -a -Eq '\.NET Runtime: \.NET 11\.' "$SMOKE_LOG" || die "smoke test: the private .NET 11 runtime was not used"
    startup_line=$(tr -d '\000' < "$SMOKE_LOG" | grep -a -m1 'Ryujinx Version:' | sed 's/^.*|N| //' || true)
    ok "managed startup: ${startup_line}"

    if [ "$alive" = 1 ]; then
        ok "window loop stayed alive for ${elapsed}s"
    elif grep -a -q 'Avalonia.Native was not able to start the RenderTimer' "$SMOKE_LOG"; then
        # macOS refuses a second CVDisplayLink while another fullscreen app owns
        # the display (or when the screen is locked). Packaging is still proven:
        # the managed app initialised on the embedded runtime.
        warn "window creation skipped: no display link available in this session"
        warn "(another Ryujinx instance, a locked/asleep display or a non-GUI shell)"
        warn "managed startup and runtime are verified; open the app from Finder to confirm the GUI"
    else
        printf '\n--- smoke log ---\n' >&2
        tail -30 "$SMOKE_LOG" >&2
        die "smoke test: process exited within ${SMOKE_TIMEOUT}s for an unexpected reason"
    fi
else
    step 6 "launch smoke test"
    warn "skipped (--no-smoke)"
fi

# ----------------------------------------------------------------- output ----
step 7 "publish"
OUT_ABS=$(abs_path "$OUT")
if is_user_data_path "$OUT_ABS"; then
    die "refusing to write into Ryujinx user data: $OUT_ABS"
fi
if [ "$CHECK" = 1 ]; then
    [ -d "$OUT_ABS" ] || die "--check needs an existing bundle at $OUT_ABS"
    # Stale-install guard: the bundle under --out must have been built from the
    # current launcher, not an older one with fewer env vars / no PAL switch.
    if ! launcher_contract_ok "$OUT_ABS/Contents/MacOS/Ryujinx"; then
        die "--check: $OUT_ABS has a stale launcher (see missing vars above); rebuild and install it first"
    fi
    if ! launcher_has_pal_knob "$OUT_ABS/Contents/MacOS/Ryujinx"; then
        die "--check: $OUT_ABS launcher predates the PAL_MachExceptionMode forensic switch"
    fi
    if ! launcher_has_no_fake_knobs "$OUT_ABS/Contents/MacOS/Ryujinx"; then
        die "--check: $OUT_ABS launcher still sets the removed EnableMachExceptions knobs"
    fi
    if diff -rq "$OUT_ABS" "$APP" >/dev/null 2>&1; then
        ok "reproducible: $OUT_ABS is identical to the rebuild"
        exit 0
    fi
    printf '%snot reproducible%s: differences between %s and the rebuild:\n' "$C_RED" "$C_RESET" "$OUT_ABS" >&2
    diff -rq "$OUT_ABS" "$APP" 2>&1 | head -20 >&2
    exit 1
fi

INSTALL_SRC="$APP"
if [ "$PUBLISH" = 1 ]; then
    if [ -e "$OUT_ABS" ]; then
        rm -rf "$OUT_ABS"
    fi
    mkdir -p "$(dirname -- "$OUT_ABS")"
    ditto "$APP" "$OUT_ABS"
    INSTALL_SRC="$OUT_ABS"
    ok "bundle written: $OUT_ABS ($(du -sm "$OUT_ABS" | cut -f1) MiB)"
fi

if [ "$INSTALL" = 1 ]; then
    DEST_ABS=$(abs_path "$DEST")
    if is_user_data_path "$DEST_ABS"; then
        die "refusing to install into Ryujinx user data: $DEST_ABS"
    fi
    # Replacing the bundle under a running instance deletes the executable it is
    # still mapping; require the user to quit it first.
    running=$(pgrep -f 'Resources/app/Ryujinx\.dll' 2>/dev/null | head -1 || true)
    if [ -n "$running" ] && [ "$FORCE" = 0 ]; then
        die "Ryujinx is running (pid $running); quit it before --install, or pass --force"
    fi
    if [ -e "$DEST_ABS" ]; then
        backup="$DEST_ABS.bak-$(date +%Y%m%d-%H%M%S)"
        mv "$DEST_ABS" "$backup"
        log "previous bundle backed up: $backup"
    fi
    mkdir -p "$(dirname -- "$DEST_ABS")"
    ditto "$INSTALL_SRC" "$DEST_ABS"
    ok "installed: $DEST_ABS"
    printf '%srollback:%s scripts/build-native-app.sh --rollback --dest %s\n' "$C_DIM" "$C_RESET" "$DEST_ABS"
fi

if [ "$PUBLISH" = 1 ]; then
    printf '\n%sdone%s %s\n' "$C_GREEN" "$C_RESET" "$OUT_ABS"
else
    printf '\n%sdone%s installed %s\n' "$C_GREEN" "$C_RESET" "$DEST_ABS"
fi
