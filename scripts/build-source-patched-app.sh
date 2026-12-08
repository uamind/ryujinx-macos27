#!/usr/bin/env bash
# build-source-patched-app.sh — 用「源码构建的自包含多文件发布 + 补丁 coreclr」组装可签名的 .app
#
# 背景：单文件发布会把 coreclr 静链接进 apphost，换了 runtime pack 也不生效（已实测）。
# 因此交付形态采用「可执行代码放 Contents/Resources/app + 薄 launcher 放 Contents/MacOS」，
# 这样 codesign 不会把 Resources 下的载荷当嵌套代码，而 libcoreclr.dylib 是普通文件、可用 sha256 验证。
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
PUBLISH="${PUBLISH:-$ROOT/build/t4/Ryujinx/src/Ryujinx/bin/Release/net11.0/osx-arm64}"
REF_APP="${REF_APP:-/Applications/Ryujinx.app}"          # 取 Info.plist / icns / Assets.car
OUT="${OUT:-$ROOT/artifacts/source-patched}"
ENT="$ROOT/assets/entitlements.plist"
EXPECT_CORECLR_SHA="${EXPECT_CORECLR_SHA:-a0c5436deede66ca10bb1865407ba2147ccb0c8270d32998d723935a4626090b}"
VERSION="${VERSION:-1.4.0}"
LONG_VERSION="${LONG_VERSION:-1.4.0+6639e2d}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ -d "$PUBLISH" ] || die "publish dir missing: $PUBLISH"
[ -f "$PUBLISH/Ryujinx" ] || die "apphost missing in publish dir"
[ -f "$PUBLISH/libcoreclr.dylib" ] || die "libcoreclr.dylib missing (need self-contained multifile publish)"
[ -f "$ENT" ] || die "entitlements missing: $ENT"

got=$(shasum -a 256 "$PUBLISH/libcoreclr.dylib" | awk '{print $1}')
[ "$got" = "$EXPECT_CORECLR_SHA" ] || die "coreclr sha mismatch: $got != $EXPECT_CORECLR_SHA (not the patched build?)"
log "patched coreclr verified: ${got:0:8}…"

APP="$OUT/Ryujinx.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/app" "$APP/Contents/Frameworks"

log "compile launcher"
clang -O2 -Wall -Wextra -o "$APP/Contents/MacOS/Ryujinx" "$ROOT/scripts/lib/launcher-inner.c"
chmod 755 "$APP/Contents/MacOS/Ryujinx"

log "copy payload ($(ls "$PUBLISH" | wc -l | tr -d ' ') entries)"
ditto "$PUBLISH" "$APP/Contents/Resources/app"

log "copy bundle metadata"
if [ -f "$REF_APP/Contents/Info.plist" ]; then cp -p "$REF_APP/Contents/Info.plist" "$APP/Contents/Info.plist"; else die "no reference Info.plist"; fi
for a in Assets.car Ryujinx.icns THIRDPARTY.md; do
  [ -f "$REF_APP/Contents/Resources/$a" ] && cp -p "$REF_APP/Contents/Resources/$a" "$APP/Contents/Resources/$a"
done
printf 'APPL????' > "$APP/Contents/PkgInfo"

log "rewrite version fields"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleLongVersionString $LONG_VERSION" "$APP/Contents/Info.plist" 2>/dev/null || true

log "sign nested dylibs (adhoc)"
while IFS= read -r -d '' f; do codesign --force --sign - --timestamp=none "$f" >/dev/null 2>&1 || true; done < <(find "$APP/Contents/Resources/app" -maxdepth 1 -name '*.dylib' -print0)

log "sign payload apphost with entitlements (它才是进程主映像)"
codesign --force --sign - --timestamp=none --entitlements "$ENT" "$APP/Contents/Resources/app/Ryujinx"

log "sign bundle"
codesign --force --sign - --timestamp=none --entitlements "$ENT" "$APP"

log "verify"
codesign --verify --deep --strict "$APP" || die "codesign verify failed"
codesign -d --entitlements :- "$APP/Contents/Resources/app/Ryujinx" 2>/dev/null | grep -q com.apple.security.hypervisor || die "payload apphost lost hypervisor entitlement"
log "ok: $(du -sh "$APP" | awk '{print $1}')  coreclr=$(shasum -a 256 "$APP/Contents/Resources/app/libcoreclr.dylib" | cut -c1-8)…"
