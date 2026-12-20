#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app='build/distribution-dev/HandyPick.app'
dmg='build/distribution-dev/handypick-local.dmg'
volume='随取 handypick'
if [[ "${1:-}" == --beta ]]; then
  app="${2:?Missing signed Beta app}"
  codesign --verify --deep --strict "$app"
  if [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" != studio.deernova.quick-snap.beta ]] ||
      ! codesign -dv --verbose=4 "$app" 2>&1 | grep '^Authority=Apple Development: ' >/dev/null; then
    echo 'Beta 镜像需要带有 Apple Development 签名的 HandyPick Beta 应用。' >&2
    exit 1
  fi
  dmg='build/beta/HandyPick-Beta.dmg'
  volume='HandyPick Beta'
fi
[[ -d "$app" ]] || { echo 'Run task pack / 请运行 task pack' >&2; exit 1; }
stage=$(mktemp -d "${TMPDIR:-/tmp}/quick-snap-dmg.XXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/$(basename "$app")"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -format UDZO -volname "$volume" -srcfolder "$stage" "$dmg"
hdiutil verify "$dmg"
echo "$dmg"
