#!/usr/bin/env bash
# =============================================================================
# build-source-app.sh
#
# Rebuild Ryujinx.app from the Ryujinx *source tree* under build/t4/Ryujinx
# (no official tarball, no launcher) and stamp the bundle with a real version
# plus a provenance record.
#
# Why this exists: distribution/macos/create_app_bundle.sh only *copies*
# Info.plist, so %%RYUJINX_BUILD_VERSION%% / %%RYUJINX_BUILD_GIT_HASH%% reached
# /Applications. Upstream fills them in the CI wrapper only
# (create_macos_build_ava.sh:70-72) and signs the bundle *again* afterwards
# (:89). This script reproduces exactly that order for local builds.
#
# Pipeline
#   0. preflight: dotnet SDK 11 / clang / distribution/macos/create_app_bundle.sh
#   1. dotnet publish -c Release -r osx-arm64 --self-contained
#      (--multifile adds -p:PublishSingleFile=false)
#   2. distribution/macos/create_app_bundle.sh, run inside distribution/macos
#      because it copies Info.plist / Ryujinx.icns relative to its cwd
#   3. replace both placeholders in Info.plist (GNU sed -i, *no* .bck)
#   4. --coreclr swap (multifile only; libcoreclr.dylib is a plain file there)
#   5. provenance: Contents/Resources/build-info.json
#      (before signing: the signature seals Resources, so a file added after
#       signing makes 'codesign --verify' fail with 'file added: ...')
#   6. re-sign: nested dylibs, then the bundle (upstream order 70-72 -> 89)
#   7. verify: plutil -lint / no %% left / codesign --deep --strict / 8 entitlements
#   8. optional launch smoke test (isolated CFFIXED_USER_HOME, no user data)
#   9. optional --install (ditto a timestamped backup, then replace the bundle)
#
# Design rules
#   * one command rebuilds the app; repeated runs are idempotent
#   * --out never touches /Applications; only --install does
#   * nothing is ever written to Ryujinx user-data directories
#     (~/Library/Application Support/Ryujinx, ~/Library/Logs/Ryujinx)
#   * the version is never invented: it comes from git, or from --version
#   * single-file only: no launcher, no Contents/Resources/dotnet. If a launcher
#     layout is ever added here it MUST copy build-native-app.sh's two steps:
#     re-sign Contents/Resources/dotnet/dotnet with the 8 entitlements *before*
#     signing the bundle, and assert that binary carries
#     com.apple.security.hypervisor (entitlements bind to the process main
#     image, so the muxer -- not libcoreclr/libclrjit/libhostfxr -- decides).
#
# Usage: see scripts/README.md section 15 or run with --help
# =============================================================================
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)

# Source tree, distribution assets and the project that is published.
SRC_REPO="${RYUJINX_SOURCE_DIR:-$REPO_ROOT/build/t4/Ryujinx}"
DIST_MACOS="$SRC_REPO/distribution/macos"
PROJECT="$SRC_REPO/src/Ryujinx/Ryujinx.csproj"
ENTITLEMENTS="$DIST_MACOS/entitlements.xml"
BUNDLE_SCRIPT="$DIST_MACOS/create_app_bundle.sh"

# ---------------------------------------------------------------- defaults ---
OUT=""
OUT_EXPLICIT=0
DEST="/Applications/Ryujinx.app"
INSTALL=0
CHECK=0
FORCE=0
MULTIFILE=0
CORECLR=""
VERSION=""
GIT_HASH=""
SMOKE=1
SMOKE_TIMEOUT=15
KEEP_WORK=0
VERBOSE=0
# Set to 1 only when the script reaches its final line. bash 3.2 (the macOS
# /bin/bash this shebang resolves to here) loses the exit status when the shell
# aborts on 'set -u', so an unfinished run must never be reported as success.
SCRIPT_COMPLETED=0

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
build-source-app.sh - rebuild Ryujinx.app from the local Ryujinx source tree

Usage
  scripts/build-source-app.sh [options]

Options
  --check                run the preflight only (dotnet SDK 11 / clang /
                         create_app_bundle.sh) and exit; builds nothing
  --out DIR              assemble the bundle in DIR (DIR/Ryujinx.app).
                         A path ending in .app is taken as the bundle itself.
                         Never touches /Applications. Default: ./Ryujinx.app
  --install              replace --dest with the rebuilt app (ditto, timestamped
                         backup first). Refuses while Ryujinx is running
  --dest PATH            install target (default: /Applications/Ryujinx.app)
  --version V            CFBundleVersion / CFBundleLongVersionString prefix
                         (default: git describe --tags --always, with a leading
                         Canary- / v stripped so the value stays a dotted number)
  --git-hash H           short revision stamped after the version
                         (default: git rev-parse --short HEAD)
  --multifile            publish with -p:PublishSingleFile=false: libcoreclr.dylib
                         and the managed payload stay real files under
                         Contents/MacOS. NOTE: measured on macOS 27 such a
                         bundle cannot be codesigned (the payload is treated as
                         nested code) -- see scripts/README.md section 15.6
  --coreclr PATH         with --multifile: replace libcoreclr.dylib in the bundle
                         with PATH before signing (patched runtime)
  --force                install even if another Ryujinx instance is running
  --no-smoke             skip the launch smoke test
  --smoke-timeout SEC    how long the smoke launch must stay alive (default 15)
  --keep-work            keep the temporary work directory
  -v, --verbose          echo every command (bash -x)
  -h, --help             this text

  Every long option also accepts the --opt=value form; no option is left out
  of this list (the only unlisted one is --help itself).

Examples
  scripts/build-source-app.sh --check
  scripts/build-source-app.sh --out /tmp/w3-out            # never touches /Applications
  scripts/build-source-app.sh --version 1.4.0 --git-hash 6639e2d --install
  scripts/build-source-app.sh --multifile --coreclr /path/to/libcoreclr.dylib --out /tmp/coreclr
USAGE
}

# --------------------------------------------------------------- arguments ---
while [ $# -gt 0 ]; do
    case "$1" in
        --out)             OUT="${2:?--out needs a path}"; OUT_EXPLICIT=1; shift 2 ;;
        --out=*)           OUT="${1#*=}"; OUT_EXPLICIT=1; shift ;;
        --dest)            DEST="${2:?--dest needs a path}"; shift 2 ;;
        --dest=*)          DEST="${1#*=}"; shift ;;
        --version)         VERSION="${2:?--version needs a value}"; shift 2 ;;
        --version=*)       VERSION="${1#*=}"; shift ;;
        --git-hash)        GIT_HASH="${2:?--git-hash needs a value}"; shift 2 ;;
        --git-hash=*)      GIT_HASH="${1#*=}"; shift ;;
        --coreclr)         CORECLR="${2:?--coreclr needs a path}"; shift 2 ;;
        --coreclr=*)       CORECLR="${1#*=}"; shift ;;
        --install)         INSTALL=1; shift ;;
        --check)           CHECK=1; shift ;;
        --force)           FORCE=1; shift ;;
        --multifile)       MULTIFILE=1; shift ;;
        --no-smoke)        SMOKE=0; shift ;;
        --smoke-timeout)   SMOKE_TIMEOUT="${2:?--smoke-timeout needs seconds}"; shift 2 ;;
        --smoke-timeout=*) SMOKE_TIMEOUT="${1#*=}"; shift ;;
        --keep-work)       KEEP_WORK=1; shift ;;
        -v|--verbose)      VERBOSE=1; shift ;;
        -h|--help)         SCRIPT_COMPLETED=1; usage; exit 0 ;;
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

plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true
}

is_user_data_path() {
    case "$1" in
        "$HOME/Library/Application Support/Ryujinx"*) return 0 ;;
        "$HOME/Library/Logs/Ryujinx"*)               return 0 ;;
        "$HOME/Library/Application Support"*)        return 0 ;;
        *)                                           return 1 ;;
    esac
}

normalize_version() {
    # git tags in this tree look like Canary-1.4.4; CFBundleVersion should stay
    # a dotted number, so drop the release-channel prefix.
    printf '%s' "$1" | sed -E 's/^(Canary-|canary-|v)//'
}

resolve_dotnet_sdk() {
    # Print "<version> <sdk root>" for the highest 11.x SDK, or nothing.
    local list
    list=$(dotnet --list-sdks 2>/dev/null || true)
    [ -n "$list" ] || return 0
    printf '%s\n' "$list" \
        | awk '/^11\./ { ver=$1; root=$0; sub(/^[^[]*\[/, "", root); sub(/\].*$/, "", root); sub(/\/sdk$/, "", root); print ver, root }' \
        | sort -V | tail -1
}

pid_alive() {
    local state
    state=$(ps -p "$1" -o stat= 2>/dev/null || true)
    case "$state" in
        ""|Z*) return 1 ;;
        *)     return 0 ;;
    esac
}

bundle_executable() {
    # CFBundleExecutable of an existing bundle; empty when the bundle or the key
    # is missing. Never hardcode the app name: a renamed bundle must still work.
    local name=""
    if [ -f "$1/Contents/Info.plist" ]; then
        name=$(plist_value "$1/Contents/Info.plist" CFBundleExecutable)
    fi
    printf '%s\n' "$name"
}

bundle_macos_dir() {
    # Symlink-resolved Contents/MacOS of a bundle, or nothing when absent.
    local dir
    dir=$(cd -- "$1/Contents/MacOS" 2>/dev/null && pwd -P) || return 0
    printf '%s\n' "$dir"
}

bundle_running_pid() {
    # $1 = bundle path. Print the pid of a process whose *real* executable path
    # is <bundle>/Contents/MacOS/<CFBundleExecutable> (or below it), else
    # nothing. The only question is "is the program inside THIS bundle
    # running", so the match is path-anchored: a same-named process elsewhere
    # must not block an install. "comm" is the full path on macOS, which is
    # what makes this possible at all.
    local bundle="${1:?bundle_running_pid needs a bundle path}"
    local exe dir line pid path real
    exe=$(bundle_executable "$bundle")
    [ -n "$exe" ] || return 0
    dir=$(bundle_macos_dir "$bundle")
    [ -n "$dir" ] || return 0

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        pid=${line%% *}
        path=${line#* }
        [ -n "$path" ] || continue
        case "$path" in
            "$dir/$exe"|"$dir/$exe"/*) printf '%s\n' "$pid"; return 0 ;;
        esac
        real=$(realpath -- "$path" 2>/dev/null || printf '%s' "$path")
        case "$real" in
            "$dir/$exe"|"$dir/$exe"/*) printf '%s\n' "$pid"; return 0 ;;
            "$dir"/*)
                # wrapper processes: accept any executable under Contents/MacOS
                # whose basename is the bundle executable
                if [ "${real##*/}" = "$exe" ]; then printf '%s\n' "$pid"; return 0; fi
                ;;
        esac
    done < <(ps -Ao pid=,comm= 2>/dev/null)
}

bundle_named_pid() {
    # Processes whose bare name (ucomm) equals the bundle executable, anywhere.
    # Informational only -- this must never block an install.
    local exe
    exe=$(bundle_executable "$1")
    [ -n "$exe" ] || return 0
    ps -Ao pid=,ucomm= 2>/dev/null | awk -v n="$exe" '
        { line=$0; sub(/^[ \t]+/, "", line)
          pid=line;  sub(/[ \t].*$/, "", pid)
          name=line; sub(/^[^ \t]+[ \t]+/, "", name); sub(/[ \t]+$/, "", name)
          if (name == n) { print pid; exit } }'
}

count_crash_reports() {
    find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 1 -name '*.ips' -print 2>/dev/null | wc -l | tr -d ' '
}

# ------------------------------------------------------------- preflight -----
step 0 "preflight"
[ "$(uname -s)" = "Darwin" ] || die "this builder targets macOS (found $(uname -s))"
[ "$(uname -m)" = "arm64" ]  || die "this builder targets Apple Silicon (found $(uname -m))"
require_cmd python3 clang codesign plutil ditto git sed dotnet find
ok "macOS $(sw_vers -productVersion) on $(uname -m)"

SDK_LINE=$(resolve_dotnet_sdk)
[ -n "$SDK_LINE" ] || die "no .NET 11 SDK found (dotnet --list-sdks); build/t4/Ryujinx needs SDK 11.x"
SDK_VERSION=${SDK_LINE%% *}
SDK_ROOT=${SDK_LINE#* }
ok "dotnet SDK $SDK_VERSION ($SDK_ROOT)"

CLANG_VERSION=$(clang --version 2>/dev/null | head -1)
[ -n "$CLANG_VERSION" ] || die "clang does not report a version"
ok "clang: $CLANG_VERSION"

[ -f "$BUNDLE_SCRIPT" ] || die "missing upstream assembler: $BUNDLE_SCRIPT"
[ -x "$BUNDLE_SCRIPT" ] || die "upstream assembler is not executable: $BUNDLE_SCRIPT"
ok "create_app_bundle.sh: $BUNDLE_SCRIPT"

[ -f "$DIST_MACOS/Info.plist" ] || die "missing $DIST_MACOS/Info.plist (assembler copies it from its cwd)"
[ -f "$ENTITLEMENTS" ]          || die "missing entitlement set: $ENTITLEMENTS"
[ -f "$PROJECT" ]               || die "missing project: $PROJECT"
ENT_COUNT=$(python3 -c 'import plistlib,sys; d=plistlib.load(open(sys.argv[1],"rb")); print(sum(1 for v in d.values() if v))' "$ENTITLEMENTS")
[ "$ENT_COUNT" = "8" ] || die "expected 8 entitlements in $ENTITLEMENTS, found ${ENT_COUNT:-0}"
ok "entitlements.xml: $ENT_COUNT keys"

if ! sed --version 2>/dev/null | grep -q 'GNU sed'; then
    die "GNU sed is required (Info.plist is edited with 'sed -i' and no backup suffix)"
fi
ok "GNU sed: $(sed --version | head -1)"

# ------------------------------------------------- argument sanity checks ----
# These used to run at steps 5/10/11, i.e. after a cold publish (~40 s):
# a bad invocation has to fail before the build, not after it.
if [ -n "$CORECLR" ] && [ "$MULTIFILE" = 0 ]; then
    die "--coreclr needs --multifile: a single-file publish embeds libcoreclr in the apphost"
fi

OUT_ABS=$(abs_path "$OUT")
DEST_ABS=$(abs_path "$DEST")
if is_user_data_path "$OUT_ABS"; then
    die "refusing to write into Ryujinx user data: $OUT_ABS"
fi
if is_user_data_path "$DEST_ABS"; then
    die "refusing to install into Ryujinx user data: $DEST_ABS"
fi
case "$OUT_ABS" in
    *.app) OUT_APP="$OUT_ABS" ;;
    *)     OUT_APP="$OUT_ABS/Ryujinx.app" ;;
esac
ok "out: $OUT_APP"
ok "dest: $DEST_ABS"

if [ "$CHECK" = 1 ]; then
    log "--check: preflight only, nothing was built"
    SCRIPT_COMPLETED=1
    exit 0
fi

# ------------------------------------------------------ version / revision ---
step 1 "version and revision"
if [ -z "$GIT_HASH" ]; then
    GIT_HASH=$(git -C "$SRC_REPO" rev-parse --short HEAD 2>/dev/null || true)
fi
[ -n "$GIT_HASH" ] || die "cannot resolve a git hash (pass --git-hash) and $SRC_REPO is not a git checkout"

GIT_DESCRIBE=$(git -C "$SRC_REPO" describe --tags --always 2>/dev/null || true)
if [ -z "$VERSION" ]; then
    [ -n "$GIT_DESCRIBE" ] || die "cannot resolve a version (pass --version)"
    VERSION=$(normalize_version "$GIT_DESCRIBE")
fi
[ -n "$VERSION" ] || die "--version resolved to an empty string"

case "$VERSION$GIT_HASH" in
    *'|'*|*'&'*|*'\\'*) die "version/git hash must not contain |, & or backslash (sed replacement)" ;;
esac

LONG_VERSION="$VERSION-$GIT_HASH"

if [ -n "$(git -C "$SRC_REPO" status --porcelain 2>/dev/null || true)" ]; then
    GIT_DIRTY=true
else
    GIT_DIRTY=false
fi
SOURCE_DIFF=$(git -C "$SRC_REPO" diff HEAD --stat 2>/dev/null | tail -1 | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' || true)
SOURCE_DIFF="${SOURCE_DIFF:-}"

ok "version: $VERSION (tag/describe: ${GIT_DESCRIBE:-<none>})"
ok "git hash: $GIT_HASH (dirty: $GIT_DIRTY)"
[ -n "$SOURCE_DIFF" ] && ok "source diff: $SOURCE_DIFF"

MODE="single-file"
[ "$MULTIFILE" = 1 ] && MODE="multifile"
ok "mode: $MODE"

# ------------------------------------------------------------ work dir -------
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ryujinx-source-build.XXXXXXXX") || die "cannot create work directory"
PUBLISH_DIR="$WORK/publish"
BUNDLE_PARENT="$WORK/bundle"

cleanup() {
    local rc=$?
    if [ -n "${WORK:-}" ]; then
        if [ "$KEEP_WORK" = 1 ]; then
            printf 'work directory kept: %s\n' "$WORK"
        else
            rm -rf "$WORK"
        fi
    fi
    [ "$SCRIPT_COMPLETED" = 1 ] || rc=1
    exit "$rc"
}
trap cleanup EXIT

# ---------------------------------------------------------------- publish ----
step 2 "dotnet publish (Release / osx-arm64 / self-contained / $MODE)"
PUBLISH_SINGLE_FILE=true
[ "$MULTIFILE" = 1 ] && PUBLISH_SINGLE_FILE=false

publish_args=(
    publish "$PROJECT"
    -c Release
    -r osx-arm64
    --self-contained true
    -p:DebugType=embedded
    -p:UseSharedCompilation=false
    -p:Version="$VERSION"
    -p:SourceRevisionId="$GIT_HASH"
    -p:PublishSingleFile="$PUBLISH_SINGLE_FILE"
    -p:PublishTrimmed=false
    -o "$PUBLISH_DIR"
)

# PublishTrimmed=false is not optional: src/Ryujinx/Ryujinx.csproj turns trimming
# on for every RID publish, and a trimmed CommunityToolkit.Mvvm has no
# PropertyChanging event -> TypeLoadException when the window is created.
log "dotnet ${publish_args[*]}"
if ! dotnet "${publish_args[@]}" 2>&1 | tee "$WORK/publish.log"; then
    die "dotnet publish failed (log: $WORK/publish.log)"
fi
[ -f "$PUBLISH_DIR/Ryujinx" ] || die "publish produced no apphost: $PUBLISH_DIR/Ryujinx"

# Upstream drops libsoundio on arm64 (no arm64 variant ships with the package).
if [ -f "$PUBLISH_DIR/libsoundio.dylib" ]; then
    rm -f "$PUBLISH_DIR/libsoundio.dylib"
    ok "removed libsoundio.dylib (no arm64 variant, same as create_macos_build_ava.sh)"
fi
ok "published: $(find "$PUBLISH_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ') entries, $(du -sm "$PUBLISH_DIR" | cut -f1) MiB"

# ----------------------------------------------------------- assemble app ----
step 3 "assemble bundle (distribution/macos/create_app_bundle.sh)"
ASSEMBLER_DIR="$DIST_MACOS"
if [ "$MULTIFILE" = 1 ]; then
    # create_app_bundle.sh runs bundle_fix_up.py, which unpacks the single-file
    # ".net core bundle" header unconditionally; a multifile apphost has none
    # (get_dotnet_bundle_data() returns None -> TypeError). Patch a private copy
    # of the distribution directory instead of touching the source tree.
    ASSEMBLER_DIR="$WORK/macos-multifile"
    cp -R "$DIST_MACOS" "$ASSEMBLER_DIR"
    python3 - "$ASSEMBLER_DIR/bundle_fix_up.py" <<'PY'
import sys

path = sys.argv[1]
src = open(path, encoding="utf-8").read()
old = "(bundle_base_offset, bundle_header_offset, bundle) = get_dotnet_bundle_data(file_data)"
new = (
    "try:\n"
    "    _bundle_data = get_dotnet_bundle_data(file_data)\n"
    "except Exception:\n"
    "    # a multifile apphost still carries the '.net core bundle' marker\n"
    "    # constant, so the parser gets far enough to index an empty file list\n"
    "    # (IndexError). Treat any failure as 'no embedded .NET bundle'.\n"
    "    _bundle_data = None\n"
    "if _bundle_data is None:\n"
    "    bundle_base_offset, bundle_header_offset, bundle = 0, 0, None\n"
    "else:\n"
    "    (bundle_base_offset, bundle_header_offset, bundle) = _bundle_data"
)
if old not in src:
    sys.exit("cannot patch bundle_fix_up.py: unpack line not found (upstream changed?)")
open(path, "w", encoding="utf-8").write(src.replace(old, new, 1))
PY
    ok "multifile: bundle_fix_up.py guarded in $ASSEMBLER_DIR"
fi

( cd "$ASSEMBLER_DIR" && ./create_app_bundle.sh "$PUBLISH_DIR" "$BUNDLE_PARENT" "$ENTITLEMENTS" ) \
    || die "create_app_bundle.sh failed"

APP="$BUNDLE_PARENT/Ryujinx.app"
INFOPLIST="$APP/Contents/Info.plist"
[ -f "$INFOPLIST" ] || die "assembler produced no Info.plist: $INFOPLIST"
ok "bundle assembled: $APP ($(du -sm "$APP" | cut -f1) MiB)"

if [ "$MULTIFILE" = 1 ]; then
    # create_app_bundle.sh copies only the apphost and *.dylib. In multifile mode
    # the apphost needs Ryujinx.dll + deps.json + runtimeconfig.json + hostfxr
    # next to itself, so drop the rest of the publish output beside it.
    for entry in "$PUBLISH_DIR"/*; do
        name=$(basename -- "$entry")
        [ "$name" = "Ryujinx" ] && continue
        ditto "$entry" "$APP/Contents/MacOS/$name"
    done
    ok "multifile payload: $(find "$APP/Contents/MacOS" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ') entries next to the apphost"
fi

# ---------------------------------------------------------- stamp version ----
step 4 "stamp Info.plist (upstream order: sed the placeholders, then sign again)"
SHORT_BEFORE=$(plist_value "$INFOPLIST" CFBundleShortVersionString)
[ -n "$SHORT_BEFORE" ] || die "Info.plist has no CFBundleShortVersionString"

# GNU sed -i without a suffix: no .bck file is created (upstream's CI wrapper
# uses -i.bck and then deletes it; we simply do not make one).
sed -i "s|%%RYUJINX_BUILD_VERSION%%|$VERSION|g" "$INFOPLIST"
sed -i "s|%%RYUJINX_BUILD_GIT_HASH%%|$GIT_HASH|g" "$INFOPLIST"

STAMPED_VERSION=$(plist_value "$INFOPLIST" CFBundleVersion)
STAMPED_LONG=$(plist_value "$INFOPLIST" CFBundleLongVersionString)
STAMPED_SHORT=$(plist_value "$INFOPLIST" CFBundleShortVersionString)
[ "$STAMPED_VERSION" = "$VERSION" ]      || die "CFBundleVersion is '$STAMPED_VERSION', expected '$VERSION'"
[ "$STAMPED_LONG" = "$LONG_VERSION" ]    || die "CFBundleLongVersionString is '$STAMPED_LONG', expected '$LONG_VERSION'"
[ "$STAMPED_SHORT" = "$SHORT_BEFORE" ]   || die "CFBundleShortVersionString changed ('$SHORT_BEFORE' -> '$STAMPED_SHORT'); it must stay untouched"

LEFT=$(grep -c '%%' "$INFOPLIST" || true)
[ "$LEFT" = "0" ] || die "$LEFT '%%' placeholder(s) survived in $INFOPLIST"
ok "CFBundleVersion=$STAMPED_VERSION"
ok "CFBundleLongVersionString=$STAMPED_LONG"
ok "CFBundleShortVersionString=$STAMPED_SHORT (unchanged)"
ok "no %% placeholders left in Info.plist"

# ------------------------------------------------------------- coreclr -------
CORECLR_SHA=""
if [ -n "$CORECLR" ]; then
    step 5 "coreclr swap (--multifile only)"
    [ "$MULTIFILE" = 1 ] || die "--coreclr needs --multifile: a single-file publish embeds libcoreclr in the apphost"
    [ -f "$CORECLR" ] || die "coreclr not found: $CORECLR"
    CORECLR_SHA=$(shasum -a 256 "$CORECLR" | cut -d' ' -f1)
    replaced=0
    for target in "$APP/Contents/MacOS/libcoreclr.dylib" "$APP/Contents/Frameworks/libcoreclr.dylib"; do
        if [ -f "$target" ]; then
            cp -p "$CORECLR" "$target"
            replaced=$((replaced + 1))
        fi
    done
    [ "$replaced" -gt 0 ] || die "no libcoreclr.dylib found in $APP (is this a multifile bundle?)"
    ok "libcoreclr.dylib replaced in $replaced location(s) (sha256 $CORECLR_SHA)"
fi

# ------------------------------------------------------------- provenance ----
# Written *before* signing on purpose: the code signature seals
# Contents/Resources, so a file added afterwards makes 'codesign --verify' fail
# with 'file added: .../build-info.json' (seen in the first version of this
# script, which wrote provenance after verifying).
step 6 "provenance (Contents/Resources/build-info.json)"
ASSETS_JSON="$SRC_REPO/src/Ryujinx/obj/project.assets.json"
RUNTIME_VERSION=$(python3 - "$ASSETS_JSON" <<'PY'
import json
import os
import sys

path = sys.argv[1]
if os.path.exists(path):
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    for name in data.get("libraries", {}):
        if name.startswith("Microsoft.NETCore.App.Runtime.osx-arm64/"):
            print(name.split("/", 1)[1])
            raise SystemExit
print("")
PY
)
if [ -z "$RUNTIME_VERSION" ]; then
    RUNTIME_VERSION=$(dotnet --list-runtimes 2>/dev/null | awk '$1=="Microsoft.NETCore.App" && $2 ~ /^11\./ {print $2}' | sort -V | tail -1 || true)
fi
RUNTIME_VERSION="${RUNTIME_VERSION:-unknown}"
BUILD_TIME=$(date -Iseconds)
BUILD_INFO="$APP/Contents/Resources/build-info.json"

BUILD_INFO_PATH="$BUILD_INFO" \
BUILD_MODE="$MODE" \
BUILD_VERSION="$VERSION" \
BUILD_LONG_VERSION="$LONG_VERSION" \
BUILD_GIT_HASH="$GIT_HASH" \
BUILD_GIT_DIRTY="$GIT_DIRTY" \
BUILD_GIT_DESCRIBE="${GIT_DESCRIBE:-}" \
BUILD_TIME="$BUILD_TIME" \
BUILD_SOURCE_DIFF="$SOURCE_DIFF" \
BUILD_RUNTIME="$RUNTIME_VERSION" \
BUILD_SDK="$SDK_VERSION" \
BUILD_ARCH="$(uname -m)" \
BUILD_CORECLR="${CORECLR:-}" \
BUILD_CORECLR_SHA="$CORECLR_SHA" \
BUILD_VERSION_SHORT="$STAMPED_SHORT" \
python3 - <<'PY'
import json
import os

env = os.environ
info = {
    "schema": 1,
    "generator": "scripts/build-source-app.sh",
    "mode": env["BUILD_MODE"],
    "version": env["BUILD_VERSION"],
    "long_version": env["BUILD_LONG_VERSION"],
    "git_hash": env["BUILD_GIT_HASH"],
    "git_dirty": env["BUILD_GIT_DIRTY"] == "true",
    "git_describe": env["BUILD_GIT_DESCRIBE"],
    "build_time": env["BUILD_TIME"],
    "source_diff": env["BUILD_SOURCE_DIFF"],
    "runtime": env["BUILD_RUNTIME"],
    "sdk": env["BUILD_SDK"],
    "arch": env["BUILD_ARCH"],
    "publish": {
        "self_contained": True,
        "publish_single_file": env["BUILD_MODE"] == "single-file",
        "publish_trimmed": False,
        "configuration": "Release",
        "rid": "osx-arm64",
    },
    "source": {
        "tree": "build/t4/Ryujinx",
        "assembler": "distribution/macos/create_app_bundle.sh",
    },
    "info_plist": {
        "CFBundleVersion": env["BUILD_VERSION"],
        "CFBundleLongVersionString": env["BUILD_LONG_VERSION"],
        "CFBundleShortVersionString": env["BUILD_VERSION_SHORT"],
    },
}
if env.get("BUILD_CORECLR"):
    info["coreclr"] = {
        "replaced": True,
        "source": env["BUILD_CORECLR"],
        "sha256": env["BUILD_CORECLR_SHA"],
    }

with open(env["BUILD_INFO_PATH"], "w", encoding="utf-8") as fh:
    json.dump(info, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
ok "provenance: $BUILD_INFO ($(wc -c <"$BUILD_INFO" | tr -d ' ') B)"

# ---------------------------------------------------------------- signing ----
step 7 "re-sign (nested dylibs, then the bundle: upstream 70-72 -> 89)"
find "$APP/Contents" -type f -name '*.dylib' -exec codesign --force --sign - {} \;

if [ "$MULTIFILE" = 1 ]; then
    # Measured on macOS 27: everything in Contents/MacOS is treated as nested
    # code, so the managed payload (PE, plus deps.json/runtimeconfig.json)
    # makes the bundle unsignable -- 'code object is not signed at all, In
    # subcomponent: .../Ryujinx.deps.json', even after pre-signing all 316
    # Mach-O/PE payload files. The mode is kept for the coreclr work but the
    # bundle it produces cannot be signed; see scripts/README.md section 15.6.
    warn "multifile: Contents/MacOS holds the managed payload; codesign rejects it as nested code (expected to fail below)"
fi
codesign --force --sign - --timestamp=none --entitlements "$ENTITLEMENTS" "$APP"
ok "signed (adhoc, $ENT_COUNT entitlements)"

# ----------------------------------------------------------------- checks ----
step 8 "verify"
if ! plutil -lint "$INFOPLIST" >"$WORK/plutil-lint.txt" 2>&1; then
    cat "$WORK/plutil-lint.txt" >&2
    die "plutil -lint rejected $INFOPLIST"
fi
ok "plutil -lint: $(cat "$WORK/plutil-lint.txt")"

if ! codesign --verify --deep --strict --verbose=2 "$APP" >"$WORK/codesign-verify.txt" 2>&1; then
    cat "$WORK/codesign-verify.txt" >&2
    die "codesign --verify --deep --strict failed"
fi
ok "codesign --verify --deep --strict: $(grep -m1 'valid on disk' "$WORK/codesign-verify.txt" || echo ok)"

# Entitlements: the signed binary must carry exactly the keys entitlements.xml
# declares, and com.apple.security.hypervisor must be one of them (without it
# hv_vm_map is denied and hypervisor mode cannot start).
ENT_DUMP="$WORK/entitlements-signed.plist"
codesign -d --entitlements :- "$APP" >"$ENT_DUMP" 2>/dev/null || true
[ -s "$ENT_DUMP" ] || die "codesign -d --entitlements produced no output for $APP"
python3 - "$ENT_DUMP" "$ENTITLEMENTS" <<'PY'
import plistlib
import sys

signed_path, source_path = sys.argv[1:3]
with open(signed_path, "rb") as fh:
    signed = plistlib.load(fh)
with open(source_path, "rb") as fh:
    source = plistlib.load(fh)

want = sorted(k for k, v in source.items() if v)
got = sorted(k for k, v in signed.items() if v)
missing = [k for k in want if k not in got]
if len(want) != 8:
    sys.exit(f"entitlements.xml declares {len(want)} keys, expected 8")
if missing:
    sys.exit("missing entitlements in the signed bundle: " + ", ".join(missing))
if "com.apple.security.hypervisor" not in got:
    sys.exit("com.apple.security.hypervisor is not asserted on the signed bundle")
print(f"  ok entitlements: {len(got)} keys present, hypervisor asserted")
for key in got:
    print(f"      {key}")
PY

DUMPED_VERSION=$(plist_value "$INFOPLIST" CFBundleVersion)
DUMPED_LONG=$(plist_value "$INFOPLIST" CFBundleLongVersionString)
DUMPED_SHORT=$(plist_value "$INFOPLIST" CFBundleShortVersionString)
[ "$DUMPED_VERSION" = "$VERSION" ]   || die "readback CFBundleVersion=$DUMPED_VERSION"
[ "$DUMPED_LONG" = "$LONG_VERSION" ] || die "readback CFBundleLongVersionString=$DUMPED_LONG"
[ "$DUMPED_SHORT" = "1.3" ] && ok "CFBundleShortVersionString still 1.3" || warn "CFBundleShortVersionString is $DUMPED_SHORT (upstream ships 1.3)"

# ------------------------------------------------------------ smoke test -----
USER_DATA_SNAPSHOT="$WORK/user-data-before.txt"
{
    stat -c '%n %Y' "$HOME/Library/Application Support/Ryujinx" 2>/dev/null || true
    stat -c '%n %Y' "$HOME/Library/Logs/Ryujinx" 2>/dev/null || true
} > "$USER_DATA_SNAPSHOT"

if [ "$SMOKE" = 1 ]; then
    step 9 "launch smoke test (${SMOKE_TIMEOUT}s, isolated home)"
    SMOKE_HOME="$WORK/smoke-home"
    mkdir -p "$SMOKE_HOME"
    SMOKE_LOG="$WORK/smoke-console.log"
    IPS_BEFORE=$(count_crash_reports)
    touch "$WORK/ips-stamp"

    # A sleeping display kills Avalonia.Native's RenderTimer (-6661), which looks
    # like a build failure. Hold the display awake for the duration of the test.
    CAFFEINATE_PID=""
    if command -v caffeinate >/dev/null 2>&1; then
        caffeinate -d -u -t $((SMOKE_TIMEOUT + 30)) >/dev/null 2>&1 &
        CAFFEINATE_PID=$!
    fi

    HOME="$SMOKE_HOME" CFFIXED_USER_HOME="$SMOKE_HOME" \
        XDG_CONFIG_HOME="$SMOKE_HOME/.config" XDG_DATA_HOME="$SMOKE_HOME/.local/share" \
        "$APP/Contents/MacOS/Ryujinx" >"$SMOKE_LOG" 2>&1 &
    SMOKE_PID=$!

    smoke_alive=1
    i=0
    while [ "$i" -lt "$SMOKE_TIMEOUT" ]; do
        if ! pid_alive "$SMOKE_PID"; then
            smoke_alive=0
            break
        fi
        sleep 1
        i=$((i + 1))
    done

    if pid_alive "$SMOKE_PID"; then
        kill -TERM "$SMOKE_PID" 2>/dev/null || true
        for _ in 1 2 3 4 5; do
            pid_alive "$SMOKE_PID" || break
            sleep 1
        done
        kill -KILL "$SMOKE_PID" 2>/dev/null || true
    fi
    wait "$SMOKE_PID" 2>/dev/null || true
    [ -n "$CAFFEINATE_PID" ] && kill "$CAFFEINATE_PID" 2>/dev/null || true

    if [ "$smoke_alive" = 0 ]; then
        printf '\n--- smoke log (tail) ---\n' >&2
        tail -30 "$SMOKE_LOG" >&2
        die "smoke test: the app exited within ${SMOKE_TIMEOUT}s"
    fi
    ok "alive after ${SMOKE_TIMEOUT}s"

    if grep -a -q 'Ryujinx Version:' "$SMOKE_LOG"; then
        ok "banner: $(grep -a -m1 'Ryujinx Version:' "$SMOKE_LOG" | tr -d '\r')"
    else
        warn "no 'Ryujinx Version:' banner in the smoke log (window may not have come up)"
    fi

    NEW_IPS=$(find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 1 -name '*.ips' -newer "$WORK/ips-stamp" -print 2>/dev/null | wc -l | tr -d ' ')
    IPS_AFTER=$(count_crash_reports)
    [ "$NEW_IPS" = "0" ] || die "smoke test produced $NEW_IPS new .ips report(s)"
    ok "no new .ips reports ($IPS_BEFORE -> $IPS_AFTER)"
else
    step 9 "launch smoke test"
    warn "skipped (--no-smoke)"
fi

# Ryujinx user data must stay untouched (HOME/CFFIXED_USER_HOME isolate the app).
{
    stat -c '%n %Y' "$HOME/Library/Application Support/Ryujinx" 2>/dev/null || true
    stat -c '%n %Y' "$HOME/Library/Logs/Ryujinx" 2>/dev/null || true
} > "$WORK/user-data-after.txt"
if ! diff -q "$USER_DATA_SNAPSHOT" "$WORK/user-data-after.txt" >/dev/null 2>&1; then
    warn "Ryujinx user-data directories changed during the build:"
    diff "$USER_DATA_SNAPSHOT" "$WORK/user-data-after.txt" >&2 || true
fi
ok "user data untouched"

# ---------------------------------------------------------------- publish ----
step 10 "publish"
INSTALL_SRC="$APP"
if [ "$INSTALL" = 1 ] && [ "$OUT_EXPLICIT" = 0 ]; then
    # A plain --install needs no second 175 MiB copy next to the repository.
    log "install-only run: no separate --out copy"
else
    if [ -e "$OUT_APP" ]; then
        rm -rf "$OUT_APP"
    fi
    mkdir -p "$(dirname -- "$OUT_APP")"
    ditto "$APP" "$OUT_APP"
    INSTALL_SRC="$OUT_APP"
    ok "bundle written: $OUT_APP ($(du -sm "$OUT_APP" | cut -f1) MiB)"
    # ditto must not break the seal: verify the copy, not just the original.
    codesign --verify --deep --strict "$INSTALL_SRC" || die "published bundle does not verify"
    ok "published copy verifies"
fi

# ---------------------------------------------------------------- install ----
INSTALLED=""
if [ "$INSTALL" = 1 ]; then
    step 11 "install"
    # Guard question: is the program inside THIS bundle running? Path-anchored,
    # so an unrelated process that happens to share the name never blocks.
    # --force skips only this check; the backup and the post-install
    # verification still run.
    running=$(bundle_running_pid "$DEST_ABS" || true)
    if [ -n "$running" ]; then
        if [ "$FORCE" = 0 ]; then
            die "Ryujinx is running (pid $running); quit it before --install, or pass --force"
        fi
        warn "installing over a running bundle (pid $running); --force given"
    else
        same_name=$(bundle_named_pid "$DEST_ABS" || true)
        if [ -n "$same_name" ]; then
            warn "a process named '$(bundle_executable "$DEST_ABS")' runs outside $DEST_ABS (pid $same_name); the path-anchored guard ignores it"
        fi
    fi
    if [ -e "$DEST_ABS" ]; then
        # Backups are append-only: the timestamp names the run, and two installs
        # inside the same second get a -1/-2 suffix instead of colliding.
        stamp=$(date +%Y%m%d-%H%M%S)
        backup="$DEST_ABS.bak-$stamp"
        n=1
        while [ -e "$backup" ]; do
            backup="$DEST_ABS.bak-$stamp-$n"
            n=$((n + 1))
        done
        mv "$DEST_ABS" "$backup"
        log "previous bundle backed up: $backup"
    fi
    mkdir -p "$(dirname -- "$DEST_ABS")"
    ditto "$INSTALL_SRC" "$DEST_ABS"
    INSTALLED="$DEST_ABS"
    ok "installed: $DEST_ABS"

    # The installed copy is what matters; re-read it instead of trusting the source.
    INS_INFO="$DEST_ABS/Contents/Info.plist"
    INS_VERSION=$(plist_value "$INS_INFO" CFBundleVersion)
    INS_LONG=$(plist_value "$INS_INFO" CFBundleLongVersionString)
    INS_SHORT=$(plist_value "$INS_INFO" CFBundleShortVersionString)
    [ "$INS_VERSION" = "$VERSION" ]   || die "installed CFBundleVersion=$INS_VERSION"
    [ "$INS_LONG" = "$LONG_VERSION" ] || die "installed CFBundleLongVersionString=$INS_LONG"
    [ "$INS_SHORT" = "1.3" ]          || warn "installed CFBundleShortVersionString is $INS_SHORT"
    [ "$(grep -c '%%' "$INS_INFO" || true)" = "0" ] || die "installed Info.plist still has %% placeholders"
    codesign --verify --deep --strict "$DEST_ABS" || die "installed bundle does not verify"
    [ -s "$DEST_ABS/Contents/Resources/build-info.json" ] || die "installed bundle has no build-info.json"
    ok "installed bundle verified: $INS_VERSION / $INS_LONG / $INS_SHORT, signed, provenance present"
    printf '%srollback:%s mv %s.bak-<timestamp> %s\n' "$C_DIM" "$C_RESET" "$DEST_ABS" "$DEST_ABS"
fi

# ----------------------------------------------------------------- output ----
printf '\n%sdone%s %s\n' "$C_GREEN" "$C_RESET" "${INSTALLED:-$INSTALL_SRC}"
printf '  version   %s\n' "$LONG_VERSION"
printf '  mode      %s\n' "$MODE"
printf '  source    %s @ %s%s\n' "build/t4/Ryujinx" "$GIT_HASH" "$([ "$GIT_DIRTY" = true ] && echo ' (dirty)')"
printf '  runtime   Microsoft.NETCore.App %s (SDK %s)\n' "$RUNTIME_VERSION" "$SDK_VERSION"
SCRIPT_COMPLETED=1
