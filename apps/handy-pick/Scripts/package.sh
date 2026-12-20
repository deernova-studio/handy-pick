#!/bin/bash
# arm64：--dev 临时签名，--beta 使用 Apple Development，--release 使用 Developer ID。
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${QUICK_SNAP_VERSION:-$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)}"
BUILD_NUMBER="${QUICK_SNAP_BUILD_NUMBER:-$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" Resources/Info.plist)}"
if [[ ! "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || [[ ! "$BUILD_NUMBER" =~ ^[1-9][0-9]{0,8}$ ]]; then
  echo '版本号必须为 x.y.z，构建号必须为最多 9 位的正整数。' >&2
  exit 2
fi
RELEASE=false
BETA=false
case "${1:-}" in
  ""|--dev) APP="build/distribution-dev/HandyPick.app" ;;
  --beta)
    BETA=true
    APP="build/beta/HandyPick Beta.app"
    # Select only a valid Apple Development identity, never an ad-hoc fallback.
    IDENTITIES=()
    while IFS= read -r fingerprint; do
      IDENTITIES+=("$fingerprint")
    done < <(security find-identity -v -p codesigning | awk -F '"' -v requested="${QUICK_SNAP_SIGN_IDENTITY:-}" '
      $2 ~ /^Apple Development: / {
        split($1, fields, " ")
        if (requested == "" || requested == $2 || toupper(requested) == fields[2]) print fields[2]
      }')
    if [ "${#IDENTITIES[@]}" -ne 1 ]; then
      echo 'Beta 需要唯一有效的 Apple Development 证书。请用 QUICK_SNAP_SIGN_IDENTITY 指定完整名称或证书指纹。' >&2
      exit 1
    fi
    ;;
  --release)
    RELEASE=true
    APP="build/release-candidates/HandyPick-${VERSION}-build${BUILD_NUMBER}/HandyPick.app"
    if [ -e "$APP" ]; then
      echo "发布候选应用已存在：${APP}。请保留该版本，更新版本号后再构建。" >&2
      exit 1
    fi
    if [ -z "${SIGNING_IDENTITY:-}" ]; then
      IDENTITIES=()
      while IFS= read -r identity; do
        IDENTITIES+=("$identity")
      done < <(security find-identity -v -p codesigning | awk -F '"' '/"Developer ID Application:/ { print $2 }')
      if [ "${#IDENTITIES[@]}" -ne 1 ]; then
        echo '请用 SIGNING_IDENTITY 指定一个有效的 Developer ID Application 签名身份。' >&2
        exit 1
      fi
      SIGNING_IDENTITY="${IDENTITIES[0]}"
    fi
    if [[ "$SIGNING_IDENTITY" != "Developer ID Application: "* ]]; then
      echo '正式构建必须使用完整的 Developer ID Application 签名身份名称。' >&2
      exit 1
    fi
    ;;
  *) echo "Usage: $0 [--dev|--beta|--release]" >&2; exit 2 ;;
esac
BUILD_ARGS=(--triple arm64-apple-macosx14.0 -c release)
if "$RELEASE"; then
  BUILD_ARGS+=(--scratch-path .build/distribution-arm64 --disable-local-rpath)
fi
xcrun swift build "${BUILD_ARGS[@]}" --product QuickSnap
BINARY="$(xcrun swift build "${BUILD_ARGS[@]}" --show-bin-path)/QuickSnap"
if [ "$(xcrun lipo -archs "$BINARY")" != arm64 ]; then
  echo 'macOS 应用必须仅包含 arm64 架构。' >&2
  exit 1
fi
mkdir -p "$(dirname "$APP")"
STAGING=$(mktemp -d "$(dirname "$APP")/.package.XXXXXX")
trap 'rm -rf "$STAGING"' EXIT
STAGED_APP="$STAGING/$(basename "$APP")"
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"
cp "$BINARY" "$STAGED_APP/Contents/MacOS/QuickSnap"
cp Resources/QuickSnap.icns Resources/MenuIcon.png "$STAGED_APP/Contents/Resources/"
for locale in Resources/*.lproj; do
  ditto "$locale" "$STAGED_APP/Contents/Resources/$(basename "$locale")"
done
cp Resources/Info.plist "$STAGED_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VERSION" "$STAGED_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set CFBundleVersion $BUILD_NUMBER" "$STAGED_APP/Contents/Info.plist"
if "$BETA"; then
  plutil -replace CFBundleIdentifier -string studio.deernova.quick-snap.beta "$STAGED_APP/Contents/Info.plist"
  plutil -convert binary1 "$STAGED_APP"/Contents/Resources/*.lproj/InfoPlist.strings
  for key in CFBundleName CFBundleDisplayName; do
    plutil -replace "$key" -string 'HandyPick Beta' "$STAGED_APP/Contents/Info.plist"
    plutil -replace "$key" -string 'HandyPick Beta' "$STAGED_APP/Contents/Resources/en.lproj/InfoPlist.strings"
    plutil -replace "$key" -string '随取 Beta' "$STAGED_APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
  done
fi
plutil -lint "$STAGED_APP/Contents/Info.plist" "$STAGED_APP"/Contents/Resources/*.lproj/*.strings
if "$RELEASE"; then
  KEYCHAIN_ARGS=()
  if [ -n "${SIGNING_KEYCHAIN:-}" ]; then KEYCHAIN_ARGS=(--keychain "$SIGNING_KEYCHAIN"); fi
  codesign --force --sign "$SIGNING_IDENTITY" "${KEYCHAIN_ARGS[@]}" --options runtime --timestamp "$STAGED_APP"
elif "$BETA"; then
  codesign --force --sign "${IDENTITIES[0]}" --timestamp=none "$STAGED_APP"
else
  codesign --force --sign - "$STAGED_APP"
fi
codesign --verify --deep --strict --verbose=2 "$STAGED_APP"
if "$BETA"; then
  # Check continuity with the installed Beta after its first migration from ad-hoc.
  INSTALLED="/Applications/$(basename "$APP")"
  if [ -d "$INSTALLED" ] && ! codesign -dv "$INSTALLED" 2>&1 | grep -Fx 'Signature=adhoc' >/dev/null; then
    OLD_REQUIREMENT=$(codesign -d -r- "$INSTALLED" 2>&1 | sed -n 's/^designated => //p')
    [ -n "$OLD_REQUIREMENT" ] && codesign --verify --strict -R="$OLD_REQUIREMENT" "$STAGED_APP" || {
      echo '新签名与已安装的 Beta 身份不匹配，请检查 QUICK_SNAP_SIGN_IDENTITY。' >&2
      exit 1
    }
  fi
  # Keep the app inside the DMG so Launch Services cannot discover a second copy in build/.
  bash Scripts/pack.sh --beta "$STAGED_APP"
  exit 0
fi
if [ -f "$APP/Contents/MacOS/QuickSnap" ] && /usr/sbin/lsof -t "$APP/Contents/MacOS/QuickSnap" >/dev/null 2>&1; then
  echo "应用正在运行，请先关闭对应版本再更新：$APP" >&2
  exit 1
fi
rm -rf "$APP"
mv "$STAGED_APP" "$APP"
if "$RELEASE"; then
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$(dirname "$APP")/HandyPick-${VERSION}-macOS-arm64-signed.zip"
  echo '正式签名完成；尚未完成 Apple 公证。请运行 Scripts/notarize.sh 后再对外分发。'
fi
echo "$APP"
