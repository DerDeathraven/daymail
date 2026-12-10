#!/bin/bash
# Build the arm64 worker with the Node driver and matching Chromium published by Playwright.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dest="${1:?Pass the destination NewsletterBrowser directory}"
cache="$root/.build"
mkdir -p "$cache" "$(dirname "$dest")"
stage="$(mktemp -d "$(dirname "$dest")/.newsletter-browser.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

fetch() {
  local asset="$1" digest="$2" url="$3"
  if [[ ! -f "$asset" ]] || [[ "$(shasum -a 256 "$asset" | cut -d' ' -f1)" != "$digest" ]]; then
    /usr/bin/curl --fail --location --silent --show-error --retry 2 "$url" -o "$stage/download"
    [[ "$(shasum -a 256 "$stage/download" | cut -d' ' -f1)" == "$digest" ]] || { echo "Browser dependency checksum mismatch" >&2; exit 1; }
    mv "$stage/download" "$asset"
  fi
}
wheel="$cache/daymail-browser-1.64.1.whl"
chrome="$cache/daymail-browser-156.0.8078.4.zip"
fetch "$wheel" 59f7b041284ce8d1b72098ae50ca48a2d83692eec25154ab5ba79d4b6b4fe8a9 \
  https://files.pythonhosted.org/packages/72/4f/572bbbe60a5787ca61a84bad934c3ce19c08c2bc9c0e9781bf0d99cad1a6/playwright-1.64.1-py3-none-macosx_11_0_arm64.whl
fetch "$chrome" 987d2f8499c87d21676f78178550cfcbfb1bb53786821e2cff46c5a7e99b58be \
  https://cdn.playwright.dev/builds/cft/156.0.8078.4/mac-arm64/chrome-mac-arm64.zip
unzip -qo "$wheel" 'playwright/driver/*' -d "$stage"
unzip -qo "$chrome" -d "$stage"
cp "$root/scripts/unsubscribe/"{worker.mjs,public-proxy.mjs,decision.schema.json} "$stage/"
# Playwright publishes linker-signed Chrome for Testing. Seal both extracted executables
# using the same identity as Daymail before Xcode seals the containing app.
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
/usr/bin/codesign --force --sign "$identity" --timestamp=none "$stage/playwright/driver/node"
/usr/bin/codesign --force --deep --sign "$identity" --timestamp=none "$stage/chrome-mac-arm64/Google Chrome for Testing.app"
if [[ -d "$dest" && ! -f "$dest/ready" && -n "$(ls -A "$dest")" ]]; then
  echo "Refusing to replace an unrecognized browser directory." >&2; exit 1
fi
chmod 755 "$stage"
mkdir -p "$dest"
/usr/bin/rsync -a --delete "$stage/" "$dest/"
touch "$dest/ready"
