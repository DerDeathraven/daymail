#!/bin/bash
# Exercise Sparkle on a synthetic app without accessing the release key or mail.
set -euo pipefail
unset DAYMAIL_SPARKLE_PRIVATE_KEY
root="$(cd "$(dirname "$0")/../.." && pwd)"
appcast="$root/scripts/release/appcast.sh"
temp="$(mktemp -d "${TMPDIR:-/tmp}/daymail-feed.XXXXXX")"
trap 'rm -rf "$temp"' EXIT

read -r seed public wrong <<<"$(swift -e '
import Foundation
import CryptoKit
let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString(),
      Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
')"
app="$temp/payload/Daymail.app"
mkdir -p "$app/Contents/MacOS"
printf 'int main(void) { return 0; }\n' | cc -arch arm64 -x c - -o "$app/Contents/MacOS/Daymail"
plist="$app/Contents/Info.plist"
cp "$root/Daymail-Info.plist" "$plist"
plutil -replace CFBundleExecutable -string Daymail "$plist"
plutil -replace CFBundleIdentifier -string local.daymail.client "$plist"
plutil -replace CFBundleShortVersionString -string 0.9.4 "$plist"
plutil -replace CFBundleVersion -string 15.2 "$plist"
plutil -replace LSMinimumSystemVersion -string 26.0 "$plist"
plutil -replace SUPublicEDKey -string "$public" "$plist"
codesign --force --timestamp=none --sign - "$app"
preview="$temp/Daymail-preview.dmg"
hdiutil create -quiet -volname TestDaymail -fs HFS+ -format UDZO -srcfolder "$temp/payload" "$preview"

feed="$temp/appcast.xml"
DAYMAIL_SPARKLE_PRIVATE_KEY="$seed" "$appcast" "$preview" daymail-preview-15-2
grep -q 'not notarized' "$feed"
grep -q '/daymail-preview-15-2/Daymail.dmg"' "$feed"
cp "$preview" "$temp/Daymail.dmg"
DAYMAIL_SPARKLE_PRIVATE_KEY="$seed" "$appcast" "$temp/Daymail.dmg" daymail-signed-15-2
grep -q 'notarized by Apple' "$feed"
grep -q '/daymail-signed-15-2/Daymail.dmg"' "$feed"

cp "$feed" "$temp/good.xml"
expect_failure() {
  if DAYMAIL_SPARKLE_PRIVATE_KEY="$1" "$appcast" "$preview" "$2" > "$temp/error" 2>&1; then
    echo "Expected appcast generation to fail for $2" >&2
    exit 1
  fi
  grep -q "$3" "$temp/error" || { cat "$temp/error" >&2; exit 1; }
  cmp "$temp/good.xml" "$feed"
}
expect_failure "" daymail-preview-15-2 "signing secret"
expect_failure "$seed" daymail-signed-15-2 "release channel"
expect_failure "$seed" daymail-preview-15-1 "does not match the Daymail release"
expect_failure "$wrong" daymail-preview-15-2 "Missing DMG signature"
echo "Daymail appcast checks passed."
