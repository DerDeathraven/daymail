#!/bin/bash
# Run in an isolated signer with a clean environment. Treat the DMG as opaque bytes.
set +x
set -euo pipefail
set -C
umask 077
export LC_ALL=C
fail() { echo "$1" >&2; exit 1; }

[[ $# == 5 ]] || fail "Usage: $0 DIR TAG MARKETING_VERSION EXPECTED_SHA256 /path/to/sign_update"
dir=$1 tag=$2 version=$3 digest=$4 signer=$5
[[ "$tag" =~ ^daymail-(preview|signed)-([1-9][0-9]*)-([1-9][0-9]*)$ ]] || fail "Invalid release tag"
channel=${BASH_REMATCH[1]}
build=${BASH_REMATCH[2]}.${BASH_REMATCH[3]}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Invalid marketing version"
[[ "$digest" =~ ^[a-f0-9]{64}$ ]] || fail "Invalid expected checksum"
[[ "$signer" == /*/sign_update && -f "$signer" && ! -L "$signer" && -x "$signer" ]] || fail "Invalid sign_update path"
[[ -d "$dir" && ! -L "$dir" ]] || fail "Invalid signing directory"
cd -P -- "$dir"
export TMPDIR="$PWD"
shopt -s dotglob nullglob
files=(*)
[[ ${#files[@]} == 1 && ${files[0]} == Daymail.dmg && -f Daymail.dmg && ! -L Daymail.dmg && -s Daymail.dmg ]] || fail "Expected only Daymail.dmg"

# Consume stdin before launching any subprocesses. Do not export the key.
unset secret extra
IFS= read -r secret || [[ -n "$secret" ]] || fail "Missing signing key"
if IFS= read -r extra || [[ -n "$extra" ]]; then fail "Expected a single signing key"; fi
[[ "$secret" =~ ^([A-Za-z0-9+/]{43}=|[A-Za-z0-9+/]{128})$ ]] || fail "Invalid signing key"
[[ "$(/usr/bin/stat -f %l Daymail.dmg)" == 1 ]] || fail "Unexpected hard link"
size="$(/usr/bin/stat -f %z Daymail.dmg)"
[[ "$(/usr/bin/shasum -a 256 Daymail.dmg)" == "$digest  Daymail.dmg" ]] || fail "Unexpected DMG checksum"
sign_bytes() {
  local signature
  signature="$(printf '%s\n' "$secret" | "$signer" --ed-key-file - -p "$1")" || fail "Sparkle signing failed"
  [[ "$signature" =~ ^[A-Za-z0-9+/]{86}==$ ]] || fail "Invalid Sparkle signature"
  printf '%s' "$signature"
}
signature="$(sign_bytes Daymail.dmg)"

if [[ "$channel" == preview ]]; then
  notes="Daymail Preview, build $build. Apple has not notarized this preview. macOS may block it from opening."
else
  notes="Daymail build $build is signed with Developer ID and notarized by Apple."
fi
# Keep the wire format deterministic. The independent verifier checks every byte.
/bin/cat > .feed <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Daymail</title>
    <sparkle:bundleIdentifier>local.daymail.client</sparkle:bundleIdentifier>
    <item>
      <title>$version</title>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <description sparkle:format="plain-text">$notes</description>
      <enclosure url="https://github.com/DerDeathraven/daymail/releases/download/$tag/Daymail.dmg" length="$size" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
EOF
# Sign the XML as bytes and append Sparkle 2.11's trailer here. Its in-place
# XML writer would require access to a temporary directory outside the sandbox.
feed_signature="$(sign_bytes .feed)"
unset secret
printf '<!-- sparkle-signatures:\nedSignature: %s\nlength: %s\n-->\n' \
  "$feed_signature" "$(/usr/bin/stat -f %z .feed)" >> .feed
printf '%s  Daymail.dmg\n' "$digest" > Daymail.dmg.sha256
/bin/mv .feed appcast.xml
