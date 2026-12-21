#!/bin/bash
# Run only on a fresh signer with hash-approved scripts, entitlements and input image.
set -euo pipefail
set +x
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset CDPATH
: "${RUNNER_TEMP:?}" "${DAYMAIL_CERTIFICATE_P12:?}" "${DAYMAIL_CERTIFICATE_PASSWORD:?}"
: "${DAYMAIL_NOTARY_KEY_P8:?}" "${DAYMAIL_NOTARY_KEY_ID:?}" "${DAYMAIL_NOTARY_ISSUER_ID:?}"
: "${DAYMAIL_EXPECTED_BUILD:?}" "${DAYMAIL_EXPECTED_VERSION:?}" "${DAYMAIL_EXPECTED_PUBLIC_KEY:?}"
export -n DAYMAIL_CERTIFICATE_P12 DAYMAIL_CERTIFICATE_PASSWORD DAYMAIL_NOTARY_KEY_P8 DAYMAIL_NOTARY_KEY_ID DAYMAIL_NOTARY_ISSUER_ID
if [[ $# != 2 || ! -f "$1" || -L "$1" || -L "$2" || ! "$DAYMAIL_EXPECTED_BUILD" =~ ^[1-9][0-9]*\.[1-9][0-9]*$ ]]; then
  echo "Usage: $0 path/to/Daymail.dmg output-directory" >&2
  exit 2
fi
root="$(cd "$(dirname "$0")/../.." && pwd -P)"
input="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
mkdir -p "$2"
output="$(cd "$2" && pwd -P)"
for target in "$output/Daymail.dmg" "$output/Daymail.dmg.sha256"; do
  [[ ! -e "$target" && ! -L "$target" ]] || { echo "Use a fresh output directory" >&2; exit 1; }
done
private="$(mktemp -d "$RUNNER_TEMP/daymail-signing.XXXXXX")"
keychain="$private/release.keychain-db"
volume="$private/mount"
mounted=false
cleanup() {
  if [[ -f "$keychain" ]]; then security delete-keychain "$keychain" >/dev/null 2>&1 || true; fi
  if [[ "$mounted" == true ]]; then hdiutil detach "$volume" -quiet || return; fi
  rm -rf "$private"
}
trap cleanup EXIT
mkdir "$volume" "$private/payload"

# Only read the expected app. Do not copy the volume's Applications link or
# execute any code from the candidate. Validate again after copying to APFS.
validate_preview() {
  /usr/bin/python3 -I "$root/scripts/release/apple-bundle.py" "$1" \
    "$DAYMAIL_EXPECTED_BUILD" "$DAYMAIL_EXPECTED_VERSION" "$DAYMAIL_EXPECTED_PUBLIC_KEY"
  [[ "$(lipo -archs "$1/Contents/MacOS/Daymail")" == arm64 ]]
  codesign --verify --deep --strict "$1"
  codesign -dv --verbose=4 "$1" 2>&1 | grep -Fx 'Signature=adhoc' >/dev/null
}
hdiutil verify -quiet "$input"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$volume" -quiet "$input"
mounted=true
validate_preview "$volume/Daymail.app"
app="$private/payload/Daymail.app"
ditto --noextattr --noacl --norsrc "$volume/Daymail.app" "$app"
hdiutil detach "$volume" -quiet
mounted=false
validate_preview "$app"

# Import only after checking and detaching the candidate. Each keychain
# exists only for the operation that needs it.
make_keychain() {
  password="$(openssl rand -hex 32)"
  security create-keychain -p "$password" "$keychain"
  security set-keychain-settings -lut 7200 "$keychain"
  security unlock-keychain -p "$password" "$keychain"
}
make_keychain
printf '%s' "$DAYMAIL_CERTIFICATE_P12" | /usr/bin/base64 -D > "$private/release.p12"
unset DAYMAIL_CERTIFICATE_P12
security import "$private/release.p12" -k "$keychain" -P "$DAYMAIL_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
unset DAYMAIL_CERTIFICATE_PASSWORD
rm -f "$private/release.p12"
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
unset password
identity="$(security find-identity -v -p codesigning "$keychain" | awk '/"Developer ID Application:/ {print $2}')"
[[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || { echo "Expected one Developer ID Application identity" >&2; exit 1; }

# Sign only the known components, inside out, with the approved entitlements.
sign=(codesign --force --timestamp --keychain "$keychain" --sign "$identity")
sparkle="$app/Contents/Frameworks/Sparkle.framework"
helpers="$sparkle/Versions/B"
"${sign[@]}" --options runtime --identifier org.sparkle-project.Sparkle.Autoupdate "$helpers/Autoupdate"
for component in "$helpers/XPCServices/Downloader.xpc" "$helpers/XPCServices/Installer.xpc" "$helpers/Updater.app" "$sparkle"; do
  "${sign[@]}" --options runtime "$component"
done
"${sign[@]}" --options runtime --entitlements "$root/DaymailMailService.entitlements" \
  "$app/Contents/Library/LoginItems/DaymailMailService.app"
"${sign[@]}" --options runtime --entitlements "$root/scripts/release/node.entitlements" \
  "$app/Contents/Resources/NewsletterBrowser/playwright/driver/node"
"${sign[@]}" --options runtime --entitlements "$root/Daymail.entitlements" "$app"
codesign --verify --deep --strict "$app"
ln -s /Applications "$private/payload/Applications"
dmg="$private/Daymail.dmg"
hdiutil create -quiet -volname Daymail -fs HFS+ -format UDZO -srcfolder "$private/payload" "$dmg"
"${sign[@]}" --identifier local.daymail.client.dmg "$dmg"
security delete-keychain "$keychain"

make_keychain
unset password
printf '%s' "$DAYMAIL_NOTARY_KEY_P8" | /usr/bin/base64 -D > "$private/notary.p8"
unset DAYMAIL_NOTARY_KEY_P8
xcrun notarytool store-credentials daymail-ci --keychain "$keychain" \
  --key "$private/notary.p8" --key-id "$DAYMAIL_NOTARY_KEY_ID" --issuer "$DAYMAIL_NOTARY_ISSUER_ID"
unset DAYMAIL_NOTARY_KEY_ID DAYMAIL_NOTARY_ISSUER_ID
rm -f "$private/notary.p8"
xcrun notarytool submit "$dmg" --keychain-profile daymail-ci --keychain "$keychain" \
  --wait --output-format json > "$private/notary.json"
security delete-keychain "$keychain"
[[ "$(plutil -extract status raw "$private/notary.json")" == Accepted ]] || { echo "Apple rejected the submission" >&2; exit 1; }
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"
hdiutil verify -quiet "$dmg"
(cd "$private" && shasum -a 256 Daymail.dmg > Daymail.dmg.sha256)
mv "$dmg" "$private/Daymail.dmg.sha256" "$output/"
