#!/usr/bin/env bash
# =============================================================================
# patch-coreclr.sh — one-shot file-level patch of the private .NET runtime's
# libcoreclr.dylib inside Ryujinx.app (macOS 27 / CoreCLR 11.0.0).
#
# WHY
#   On macOS >= 26 the kernel kills any process that calls thread_set_state() on a
#   thread port it does not own the exception for (EXC_GUARD / GUARD_TYPE_MACH_PORT
#   / THREAD_SET_STATE).  CoreCLR's forward-exception path calls
#   MachExceptionInfo::RestoreState() -> thread_set_state() and is killed instantly.
#   Patching the function entry to `ret` proves whether that single function is the
#   whole story, without building the runtime from source.
#
# WHAT
#   libcoreclr.dylib, file offset 0x371f9c (== VM offset, __TEXT fileoff=0):
#       original bytes : fc 6f bd a9   (stp x28, x27, [sp, #-0x30]!)
#       patched  bytes : c0 03 5f d6   (ret)
#   Only this 4-byte prologue is replaced; nothing else in the binary is touched.
#
# SAFETY
#   * refuses to run while a process from the bundle is alive (use --force to override)
#   * backs up the whole .app *and* the dylib into --backup-dir before touching it
#   * never writes to ~/Library/Application Support or ~/Library/Logs
#   * --revert restores the original bytes and re-signs (or --revert --full ditto's
#     the whole app backup back).  NOTE: after --revert the dylib sha256 differs from
#     the pristine Microsoft file because the signature is re-made as adhoc; the code
#     bytes are identical (fc6fbda9) and the bundle verifies.  Use --revert --full or
#     re-extract from the official tarball if you need byte-identical provenance.
#   * re-signs nested code then the bundle with the *existing* entitlements
#     (com.apple.security.hypervisor is required by the AppleHv backend)
#
# USAGE
#   scripts/lib/patch-coreclr.sh --check            # dry run, read only
#   scripts/lib/patch-coreclr.sh --apply            # patch + re-sign (app not running)
#   scripts/lib/patch-coreclr.sh --revert           # restore original dylib + re-sign
#   scripts/lib/patch-coreclr.sh --revert --full    # restore whole .app from backup
#
#   --app PATH        bundle to operate on   (default /Applications/Ryujinx.app)
#   --backup-dir DIR  where backups live     (default /tmp/ryujinx-coreclr-patch-<ts>)
#   --force           ignore the 'is it running' guard
#   --no-sign         patch bytes only (leaves the bundle signature broken)
#
# COMPAT: tested with /bin/bash 3.2 (macOS default) and bash 5.x
# =============================================================================
set -Eeuo pipefail

OFFSET=0x371f9c
ORIG_BYTES="fc6fbda9"
PATCH_BYTES="c0035fd6"

APP="/Applications/Ryujinx.app"
ACTION="check"
FULL_REVERT=0
FORCE=0
DO_SIGN=1
BACKUP_DIR=""

log()  { printf '==> %s\n' "$*"; }
step() { printf '\n[%s] %s\n' "$1" "$2"; }
ok()   { printf '  ok  %s\n' "$*"; }
warn() { printf '  !!  %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"; }

usage() { sed -n '22,46p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --app)        APP="$2"; shift 2 ;;
    --backup-dir) BACKUP_DIR="$2"; shift 2 ;;
    --check)      ACTION="check"; shift ;;
    --apply)      ACTION="apply"; shift ;;
    --revert)     ACTION="revert"; shift ;;
    --full)       FULL_REVERT=1; shift ;;
    --force)      FORCE=1; shift ;;
    --no-sign)    DO_SIGN=0; shift ;;
    -h|--help)    usage ;;
    *)            die "unknown argument: $1 (try --help)" ;;
  esac
done

need python3; need codesign; need shasum; need ditto

APP=$(cd "$APP" && pwd) || die "app not found: $APP"
[ -d "$APP/Contents/Resources/dotnet" ] || die "not a Ryujinx bundle with a private runtime: $APP"

FW_ROOT="$APP/Contents/Resources/dotnet/shared/Microsoft.NETCore.App"
VERSIONS=$(ls -1 "$FW_ROOT" 2>/dev/null || true)
[ -n "$VERSIONS" ] || die "no shared framework under $FW_ROOT"
[ "$(printf '%s\n' "$VERSIONS" | wc -l | tr -d ' ')" = "1" ] || die "multiple runtime versions found ($VERSIONS); pin one manually"
RUNTIME_VERSION="$VERSIONS"
DYLIB="$FW_ROOT/$RUNTIME_VERSION/libcoreclr.dylib"
[ -f "$DYLIB" ] || die "libcoreclr.dylib not found: $DYLIB"
REL_DYLIB="${DYLIB#$APP/}"
[ -n "$BACKUP_DIR" ] || BACKUP_DIR="/tmp/ryujinx-coreclr-patch-$(date +%Y%m%d-%H%M%S)"

# ---------------------------------------------------------------- helpers ---
byte_state() {
  # prints one of: original | patched | unexpected:<hex>
  python3 - "$DYLIB" "$OFFSET" "$ORIG_BYTES" "$PATCH_BYTES" <<'PY'
import sys
path, off, orig, patched = sys.argv[1], int(sys.argv[2], 0), sys.argv[3], sys.argv[4]
with open(path, 'rb') as f:
    f.seek(off)
    cur = f.read(4).hex()
if cur == orig:
    print('original')
elif cur == patched:
    print('patched')
else:
    print('unexpected:' + cur)
PY
}

raw_bytes() {
  python3 - "$DYLIB" "$OFFSET" <<'PY'
import sys
with open(sys.argv[1], 'rb') as f:
    f.seek(int(sys.argv[2], 0))
    print(f.read(4).hex())
PY
}

sha() { shasum -a 256 "$1" | awk '{print $1}'; }
running_pids() { pgrep -f "$APP/Contents/" 2>/dev/null | tr '\n' ' ' || true; }

guard_running() {
  local pids; pids=$(running_pids)
  local compact; compact=$(printf '%s' "$pids" | tr -d ' ')
  if [ -n "$compact" ]; then
    if [ "$FORCE" = "1" ]; then
      warn "processes from this bundle are running ($pids) — continuing because --force"
    else
      die "refusing to touch a bundle that is in use (pids: $pids). Quit Ryujinx first, or pass --force."
    fi
  fi
}

export_entitlements() {
  local out="$1"
  codesign -d --entitlements :- "$APP" >"$out" 2>/dev/null || true
  [ -s "$out" ] && grep -q '<plist' "$out"
}

resign_bundle() {
  local ent="$1"
  if [ "$DO_SIGN" != "1" ]; then
    warn "--no-sign: bundle signature intentionally left broken"
    return 0
  fi
  step sign "codesign: nested dylib, then bundle"
  codesign --force --sign - --timestamp=none "$DYLIB"
  if [ -s "$ent" ]; then
    codesign --force --deep --sign - --timestamp=none --entitlements "$ent" "$APP"
  else
    warn "could not export entitlements; signing without them (hypervisor will be lost!)"
    codesign --force --deep --sign - --timestamp=none "$APP"
  fi
  ok "signed (adhoc)"

  step verify "verify"
  codesign --verify --deep --strict "$APP" 2>/dev/null || die "codesign verification failed"
  ok "codesign --verify --deep --strict"
  if codesign -d --entitlements :- "$APP" 2>/dev/null | grep -q 'com.apple.security.hypervisor'; then
    ok "hypervisor entitlement preserved"
  else
    die "hypervisor entitlement missing after re-sign"
  fi
}

# ------------------------------------------------------------------ check ---
do_check() {
  step 1 "inspect"
  printf '  app        : %s\n' "$APP"
  printf '  dylib      : %s\n' "$REL_DYLIB"
  printf '  runtime    : %s\n' "$RUNTIME_VERSION"
  printf '  offset     : %s\n' "$OFFSET"
  printf '  sha256     : %s\n' "$(sha "$DYLIB")"
  local state raw; state=$(byte_state); raw=$(raw_bytes)
  printf '  4 bytes    : %s (%s)\n' "$raw" "$state"
  case "$state" in
    original) ok "pristine (Microsoft-signed) — --apply will patch it" ;;
    patched)  ok "already patched — RestoreState is a no-op" ;;
    *)        die "unexpected bytes at $OFFSET ($raw); refusing to guess" ;;
  esac
  printf '  bundle sig : '
  if codesign --verify --deep --strict "$APP" 2>/dev/null; then echo valid; else echo INVALID; fi
  local pids; pids=$(running_pids)
  printf '  in use     : %s\n' "${pids:-no}"
}

# ------------------------------------------------------------------ apply ---
do_apply() {
  guard_running
  local state; state=$(byte_state)
  if [ "$state" = "patched" ]; then
    log "already patched; nothing to do (use --revert to undo)"
    do_check
    return 0
  fi
  [ "$state" = "original" ] || die "unexpected bytes at $OFFSET ($(raw_bytes))"

  step 1 "backup"
  mkdir -p "$BACKUP_DIR"
  local app_bak="$BACKUP_DIR/Ryujinx.app.before-patch"
  if [ ! -d "$app_bak" ]; then
    ditto "$APP" "$app_bak"
    ok "whole app -> $app_bak"
  else
    ok "whole app backup already present -> $app_bak"
  fi
  cp -p "$DYLIB" "$BACKUP_DIR/libcoreclr.dylib.orig"
  export_entitlements "$BACKUP_DIR/entitlements.plist" && ok "entitlements -> $BACKUP_DIR/entitlements.plist" || warn "entitlements export failed"
  SHA_BEFORE=$(sha "$DYLIB")
  ok "sha256 before: $SHA_BEFORE"

  step 2 "patch 4 bytes at $OFFSET"
  python3 - "$DYLIB" "$OFFSET" "$ORIG_BYTES" "$PATCH_BYTES" <<'PY'
import sys
path, off, orig, patched = sys.argv[1], int(sys.argv[2], 0), sys.argv[3], sys.argv[4]
with open(path, 'r+b') as f:
    f.seek(off)
    cur = f.read(4)
    if cur.hex() != orig:
        sys.exit('refusing: expected %s at %s, found %s' % (orig, hex(off), cur.hex()))
    f.seek(off)
    f.write(bytes.fromhex(patched))
print('patched %s: %s -> %s' % (hex(off), orig, patched))
PY
  SHA_AFTER=$(sha "$DYLIB")
  ok "sha256 after : $SHA_AFTER"

  resign_bundle "$BACKUP_DIR/entitlements.plist"

  {
    echo "timestamp=$(date -Iseconds)"
    echo "app=$APP"
    echo "dylib=$REL_DYLIB"
    echo "offset=$OFFSET"
    echo "bytes_before=$ORIG_BYTES"
    echo "bytes_after=$PATCH_BYTES"
    echo "sha256_before=$SHA_BEFORE"
    echo "sha256_after=$SHA_AFTER"
    echo "backup_dir=$BACKUP_DIR"
  } >"$BACKUP_DIR/manifest.txt"
  ok "manifest -> $BACKUP_DIR/manifest.txt"

  step done "done"
  log "rollback: $0 --revert --backup-dir $BACKUP_DIR"
}

# ----------------------------------------------------------------- revert ---
do_revert() {
  guard_running
  [ -d "$BACKUP_DIR" ] || die "backup dir not found: $BACKUP_DIR (pass --backup-dir)"
  if [ "$FULL_REVERT" = "1" ]; then
    step 1 "restore whole app"
    [ -d "$BACKUP_DIR/Ryujinx.app.before-patch" ] || die "no app backup in $BACKUP_DIR"
    rm -rf "$APP"
    ditto "$BACKUP_DIR/Ryujinx.app.before-patch" "$APP"
    ok "whole app restored"
  else
    step 1 "restore dylib"
    [ -f "$BACKUP_DIR/libcoreclr.dylib.orig" ] || die "no dylib backup in $BACKUP_DIR"
    cp -p "$BACKUP_DIR/libcoreclr.dylib.orig" "$DYLIB"
    ok "libcoreclr.dylib restored ($(sha "$DYLIB"))"
    if [ -f "$BACKUP_DIR/entitlements.plist" ]; then
      resign_bundle "$BACKUP_DIR/entitlements.plist"
    fi
  fi
  step verify "verify"
  codesign --verify --deep --strict "$APP" && ok "codesign --verify --deep --strict"
  do_check
}

log "patch-coreclr.sh — action=$ACTION app=$APP"
case "$ACTION" in
  check)  do_check ;;
  apply)  do_apply ;;
  revert) do_revert ;;
  *)      die "unknown action: $ACTION" ;;
esac
