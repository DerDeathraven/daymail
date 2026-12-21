#!/bin/bash
# Stage a release copy. Developer builds may contain a browser licensed for testing.
set -euo pipefail
if [[ $# != 3 || "$1" != --preview ]]; then
  echo "Usage: $0 --preview path/to/Daymail.app output-directory" >&2
  exit 2
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
source_app="$2"
output="$3"
[[ -x "$source_app/Contents/MacOS/Daymail" ]] || { echo "Missing Daymail build" >&2; exit 1; }
[[ "$(lipo -archs "$source_app/Contents/MacOS/Daymail")" == arm64 ]]
mkdir -p "$output"
output="$(cd "$output" && pwd)"
# Stage on the destination filesystem so the verified DMG replaces the old file atomically.
stage="$(mktemp -d "$output/.daymail-dmg.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/payload"
app="$stage/payload/Daymail.app"
mkdir "$app"
rsync -a --exclude '/Contents/Resources/NewsletterBrowser/chrome-mac-arm64/' --exclude '.DS_Store' "$source_app/" "$app/"
# Only a distributed copy may replace itself. Never update an Xcode build in place.
plutil -replace DaymailDistributionBuild -bool YES "$app/Contents/Info.plist"
worker="$app/Contents/Resources/NewsletterBrowser"
for notice in LICENSE package/LICENSE package/NOTICE package/ThirdPartyNotices.txt; do
  [[ -s "$worker/playwright/driver/$notice" ]]
done
python3 "$root/scripts/release-notices.py" --checkouts "${DAYMAIL_CHECKOUTS:-$root/.build/xcode-packages/checkouts}" --app "$app"

name=Daymail-preview.dmg
# Developer ID signing happens only on an isolated runner, after this image passes tests.
node="$worker/playwright/driver/node"
mail_service="$app/Contents/Library/LoginItems/DaymailMailService.app"
[[ -x "$mail_service/Contents/MacOS/DaymailMailService" ]]
sparkle="$app/Contents/Frameworks/Sparkle.framework"
helpers="$sparkle/Versions/Current"
# Sign inside out and keep the main app's ad-hoc exception out of its helpers.
sign=(codesign --force --options runtime --timestamp=none --sign -)
"${sign[@]}" --identifier org.sparkle-project.Sparkle.Autoupdate "$helpers/Autoupdate"
for component in "$helpers/XPCServices/Downloader.xpc" "$helpers/XPCServices/Installer.xpc" "$helpers/Updater.app" "$sparkle"; do
  "${sign[@]}" "$component"
done
"${sign[@]}" --entitlements "$root/DaymailMailService.entitlements" "$mail_service"
"${sign[@]}" --entitlements "$root/scripts/release/node.entitlements" "$node"
"${sign[@]}" --entitlements "$root/Daymail-AdHoc.entitlements" "$app"
codesign --verify --strict "$node"
codesign --verify --deep --strict "$app"
ln -s /Applications "$stage/payload/Applications"
dmg="$stage/$name"
hdiutil create -quiet -volname Daymail -fs HFS+ -format UDZO -srcfolder "$stage/payload" "$dmg"
source "$root/scripts/release/verify-dmg.sh"
plist="$source_app/Contents/Info.plist"
verify_daymail_image "$dmg" preview "$(plutil -extract CFBundleVersion raw "$plist")" \
  "$(plutil -extract CFBundleShortVersionString raw "$plist")" "$(plutil -extract SUPublicEDKey raw "$root/Daymail-Info.plist")"
(cd "$stage" && shasum -a 256 "$name" > "$name.sha256")
mv -f "$dmg" "$output/$name"
mv -f "$stage/$name.sha256" "$output/$name.sha256"
echo "$output/$name"
