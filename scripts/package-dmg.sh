#!/bin/bash
# Stage a release copy. Developer builds may contain a browser licensed for testing.
set -euo pipefail
if [[ $# != 3 || ( "$1" != --preview && "$1" != --release ) ]]; then
  echo "Usage: $0 --preview|--release path/to/Daymail.app output-directory" >&2
  exit 2
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
mode="$1"
source_app="$2"
output="$3"
[[ -x "$source_app/Contents/MacOS/Daymail" ]] || { echo "Missing Daymail build" >&2; exit 1; }
[[ "$(lipo -archs "$source_app/Contents/MacOS/Daymail")" == arm64 ]]
mkdir -p "$output"
output="$(cd "$output" && pwd)"
# Stage on the destination filesystem so the verified DMG replaces the old file atomically.
stage="$(mktemp -d "$output/.daymail-dmg.XXXXXX")"
mount="$stage/mount"
cleanup() {
  if mount | grep -Fq " on $mount ("; then hdiutil detach "$mount" -quiet || return; fi
  rm -rf "$stage"
}
trap cleanup EXIT
mkdir "$stage/payload" "$mount"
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
identity=-
entitlements="$root/Daymail-AdHoc.entitlements"
flags=(--timestamp=none)
if [[ "$mode" == --release ]]; then
  name=Daymail.dmg
  entitlements="$root/Daymail.entitlements"
  identity="${DAYMAIL_SIGNING_IDENTITY:?Set a Developer ID Application identity}"
  : "${DAYMAIL_NOTARY_PROFILE:?Set the notarytool profile}"
  flags=(--timestamp)
  if [[ -n "${DAYMAIL_SIGNING_KEYCHAIN:-}" ]]; then flags+=(--keychain "$DAYMAIL_SIGNING_KEYCHAIN"); fi
fi
node="$worker/playwright/driver/node"
mail_service="$app/Contents/Library/LoginItems/DaymailMailService.app"
[[ -x "$mail_service/Contents/MacOS/DaymailMailService" ]]
sparkle="$app/Contents/Frameworks/Sparkle.framework"
helpers="$sparkle/Versions/Current"
# Sign inside out. The package's ad-hoc helpers must also carry our Developer ID
# for a notarized build. Do not copy the main app's entitlements into them.
codesign --force --options runtime "${flags[@]}" --sign "$identity" --identifier org.sparkle-project.Sparkle.Autoupdate "$helpers/Autoupdate"
for component in "$helpers/XPCServices/Downloader.xpc" "$helpers/XPCServices/Installer.xpc" "$helpers/Updater.app" "$sparkle"; do
  codesign --force --options runtime "${flags[@]}" --sign "$identity" "$component"
done
codesign --force --options runtime "${flags[@]}" --sign "$identity" --entitlements "$root/DaymailMailService.entitlements" "$mail_service"
codesign --force --options runtime "${flags[@]}" --sign "$identity" --entitlements "$root/scripts/release/node.entitlements" "$node"
codesign --force --options runtime "${flags[@]}" --sign "$identity" --entitlements "$entitlements" "$app"
codesign --verify --strict "$node"
codesign --verify --deep --strict "$app"
ln -s /Applications "$stage/payload/Applications"
dmg="$stage/$name"
hdiutil create -quiet -volname Daymail -fs HFS+ -format UDZO -srcfolder "$stage/payload" "$dmg"
if [[ "$mode" == --release ]]; then
  codesign -dv --verbose=4 "$app" 2>&1 | grep '^Authority=Developer ID Application:'
  codesign -d --entitlements - --xml "$app" 2>/dev/null | python3 -c '
import plistlib, sys
if plistlib.loads(sys.stdin.buffer.read()).get("com.apple.security.cs.disable-library-validation"):
    sys.exit("Developer ID builds must retain library validation.")
'
  codesign "${flags[@]}" --sign "$identity" --identifier local.daymail.client.dmg "$dmg"
  notary=(--keychain-profile "$DAYMAIL_NOTARY_PROFILE")
  if [[ -n "${DAYMAIL_SIGNING_KEYCHAIN:-}" ]]; then notary+=(--keychain "$DAYMAIL_SIGNING_KEYCHAIN"); fi
  xcrun notarytool submit "$dmg" "${notary[@]}" --wait --output-format json > "$stage/notary.json"
  python3 - "$stage/notary.json" <<'PY'
import json, sys
submission = json.load(open(sys.argv[1]))
print("Notary submission", submission.get("id"), submission.get("status"))
if submission.get("status") != "Accepted":
    sys.exit(1)
PY
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature "$dmg"
fi
hdiutil verify -quiet "$dmg"
hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$dmg" -quiet
installed="$mount/Daymail.app"
installed_worker="$installed/Contents/Resources/NewsletterBrowser"
plist="$installed/Contents/Info.plist"
for key in DaymailDistributionBuild SURequireSignedFeed SURequireFeedBundleIdentifier SUVerifyUpdateBeforeExtraction; do
  [[ "$(plutil -extract "$key" raw "$plist")" == true ]]
done
[[ "$(plutil -extract SUFeedURL raw "$plist")" == https://github.com/DerDeathraven/daymail/releases/latest/download/appcast.xml ]]
for bundle in "$installed" "$installed/Contents/Library/LoginItems/DaymailMailService.app"; do
  [[ "$(plutil -extract CFBundleIconFile raw "$bundle/Contents/Info.plist")" == Daymail.icns ]]
  cmp "$root/docs/marketing/product-page/brand/Daymail.icns" "$bundle/Contents/Resources/Daymail.icns"
done
codesign --verify --deep --strict "$installed/Contents/Frameworks/Sparkle.framework"
[[ "$(readlink "$mount/Applications")" == /Applications ]]
[[ ! -e "$installed_worker/chrome-mac-arm64" ]]
codesign --verify --deep --strict "$installed"
codesign --verify --strict "$installed_worker/playwright/driver/node"
codesign --verify --deep --strict "$installed/Contents/Library/LoginItems/DaymailMailService.app"
DAYMAIL_TEST_BROWSER="$installed_worker" "$installed_worker/playwright/driver/node" --test "$root/scripts/unsubscribe/worker.test.mjs"
if [[ "$mode" == --release ]]; then spctl --assess --type execute "$installed"; fi
hdiutil detach "$mount" -quiet
(cd "$stage" && shasum -a 256 "$name" > "$name.sha256")
mv -f "$dmg" "$output/$name"
mv -f "$stage/$name.sha256" "$output/$name.sha256"
echo "$output/$name"
