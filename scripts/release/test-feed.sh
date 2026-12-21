#!/bin/bash
# Use only ephemeral credentials and a synthetic, deliberately unmountable image.
set -euo pipefail
[[ $# == 1 && "$1" == /*/sign_update ]] || { echo "Usage: $0 /path/to/sign_update" >&2; exit 2; }
signer=$1
root="$(cd "$(dirname "$0")" && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/daymail-feed.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
temp="$(cd "$temp" && pwd -P)"
read -r seed public wrong <<<"$(node --input-type=module -e '
import { generateKeyPairSync } from "node:crypto";
const freshKey = () => generateKeyPairSync("ed25519").privateKey.export({ format: "jwk" });
const key = freshKey();
console.log(...[key.d, key.x, freshKey().x].map(x => Buffer.from(x, "base64url").toString("base64")));
')"
version=0.10.0
dir="$temp/release"
mkdir "$dir"
printf 'synthetic image\n' > "$dir/Daymail.dmg"
sha() { /usr/bin/shasum -a 256 "$dir/Daymail.dmg" | cut -d' ' -f1; }
digest="$(sha)"
sign_image() {
  RELEASE_TAG="$1" MARKETING_VERSION="$version" DMG_SHA="$2" \
    DAYMAIL_SPARKLE_PRIVATE_KEY="$seed" /bin/bash "$root/seal.sh" "$dir" "$signer"
}
verify_image() {
  node "$root/verify-feed.mjs" "$dir" "$1" "$version" "$2" "$3"
}
reject() {
  if "$@" > "$temp/log" 2>&1; then
    echo "Expected $1 to reject invalid inputs" >&2
    exit 1
  fi
}

tag=daymail-preview-15-2
reject sign_image daymail-preview-15-0 "$digest"
reject sign_image "$tag" "$(printf '%064d' 0)"
touch "$dir/.unexpected"
reject sign_image "$tag" "$digest"
mv "$dir/.unexpected" "$temp/unexpected"
sign_image "$tag" "$digest"
verify_image "$tag" "$digest" "$public"
printf '%s\n' "$seed" | "$signer" --ed-key-file - --verify "$dir/appcast.xml"
reject verify_image daymail-preview-15-1 "$digest" "$public"
reject verify_image "$tag" "$(printf '%064d' 0)" "$public"
reject verify_image "$tag" "$digest" "$wrong"
touch "$dir/extra"
reject verify_image "$tag" "$digest" "$public"
mv "$dir/extra" "$temp/extra"

mv "$dir/Daymail.dmg.sha256" "$temp/original.sha256"
ln -s "$temp/original.sha256" "$dir/Daymail.dmg.sha256"
reject verify_image "$tag" "$digest" "$public"
unlink "$dir/Daymail.dmg.sha256"
printf 'wrong checksum\n' > "$dir/Daymail.dmg.sha256"
reject verify_image "$tag" "$digest" "$public"

# Even when the input digest and checksum are updated, the image signature must fail.
printf 'synthetic IMAGE\n' > "$dir/Daymail.dmg"
changed="$(sha)"
printf '%s  Daymail.dmg\n' "$changed" > "$dir/Daymail.dmg.sha256"
reject verify_image "$tag" "$changed" "$public"
grep -q 'Invalid DMG signature' "$temp/log"
printf 'synthetic image\n' > "$dir/Daymail.dmg"
mv -f "$temp/original.sha256" "$dir/Daymail.dmg.sha256"

# Change the visible version in the feed and verifier together. Only the
# independent Ed25519 verification can distinguish this from a valid update.
mv "$dir/appcast.xml" "$temp/original.xml"
sed 's/0\.10\.0/0.11.0/g' "$temp/original.xml" > "$dir/appcast.xml"
reject node "$root/verify-feed.mjs" "$dir" "$tag" 0.11.0 "$digest" "$public"
grep -q 'Invalid appcast signature' "$temp/log"
sed 's|<channel>|<channel><title>Unexpected</title>|' "$temp/original.xml" > "$dir/appcast.xml"
printf '%s\n' "$seed" | "$signer" --ed-key-file - --disable-signing-warning "$dir/appcast.xml"
reject verify_image "$tag" "$digest" "$public"
grep -q 'Unexpected appcast contents' "$temp/log"
mv "$dir/appcast.xml" "$temp/other.xml"
mv "$dir/Daymail.dmg.sha256" "$temp/checksum"
tag=daymail-signed-16-1
sign_image "$tag" "$digest"
verify_image "$tag" "$digest" "$public"
echo "Daymail offline signing checks passed."
