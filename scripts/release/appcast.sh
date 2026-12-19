#!/bin/bash
# Run after signing and stapling. Nothing may change the DMG after this step.
set -euo pipefail
set +x
: "${DAYMAIL_SPARKLE_PRIVATE_KEY:?Set the Daymail Sparkle signing secret}"
export -n DAYMAIL_SPARKLE_PRIVATE_KEY

if [[ $# != 2 || ! -s "$1" || ! "$2" =~ ^daymail-(preview|signed)-([1-9][0-9]*)-([1-9][0-9]*)$ ]]; then
  echo "Usage: $0 path/to/Daymail[-preview].dmg daymail-{preview|signed}-RUN-ATTEMPT" >&2
  exit 2
fi
channel="${BASH_REMATCH[1]}"
build="${BASH_REMATCH[2]}.${BASH_REMATCH[3]}"
case "$channel:${1##*/}" in
  preview:Daymail-preview.dmg) notes="Daymail Preview, build $build. Apple has not notarized this preview. macOS may block it from opening." ;;
  signed:Daymail.dmg) notes="Daymail build $build is signed with Developer ID and notarized by Apple." ;;
  *) echo "The disk image does not match the release channel." >&2; exit 2 ;;
esac

root="$(cd "$(dirname "$0")/../.." && pwd)"
bin="${DAYMAIL_SPARKLE_BIN:-$root/.build/xcode-packages/artifacts/sparkle/Sparkle/bin}"
output="$(cd "$(dirname "$1")" && pwd)"
stage="$(mktemp -d "$output/.daymail-appcast.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

# Sparkle reads metadata from the packaged app. Both channels use the same
# public filename, and each feed points to the exact release it was signed for.
prefix="https://github.com/DerDeathraven/daymail/releases/download/$2/"
cp "$1" "$stage/Daymail.dmg"
printf '%s\n' "$notes" > "$stage/Daymail.txt"
printf '%s\n' "$DAYMAIL_SPARKLE_PRIVATE_KEY" | "$bin/generate_appcast" --ed-key-file - \
  --maximum-deltas 0 --embed-release-notes --download-url-prefix "$prefix" "$stage"
feed="$stage/appcast.xml"
printf '%s\n' "$DAYMAIL_SPARKLE_PRIVATE_KEY" | "$bin/sign_update" --verify --ed-key-file - "$feed"

# A key mismatch can leave a signed feed with an unsigned enclosure even when
# generate_appcast succeeds. Verify the enclosure against the original DMG.
signature="$(python3 - "$feed" "$build" "${prefix}Daymail.dmg" "$1" <<'PY'
import os
import sys
import xml.etree.ElementTree as ET

feed, build, url, disk_image = sys.argv[1:]
sparkle = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
channel, = ET.parse(feed).findall("channel")
item, = channel.findall("item")
enclosure, = item.findall("enclosure")
if (channel.findtext(sparkle + "bundleIdentifier") != "local.daymail.client"
        or item.findtext(sparkle + "version") != build
        or item.findtext(sparkle + "minimumSystemVersion") != "26.0"
        or item.findtext(sparkle + "hardwareRequirements") != "arm64"
        or enclosure.get("url") != url
        or enclosure.get("length") != str(os.path.getsize(disk_image))):
    sys.exit("Sparkle feed does not match the Daymail release.")
signature = enclosure.get(sparkle + "edSignature")
if not signature:
    sys.exit("Missing DMG signature. Check the Sparkle signing secret against SUPublicEDKey.")
print(signature)
PY
)"
printf '%s\n' "$DAYMAIL_SPARKLE_PRIVATE_KEY" | "$bin/sign_update" --verify --ed-key-file - "$1" "$signature"
mv -f "$feed" "$output/appcast.xml"
