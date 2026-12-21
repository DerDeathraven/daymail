#!/bin/bash
# Smoke tests execute the candidate. Run only on a runner without release credentials.
set -euo pipefail

# Local packaging can use an integer build. CI always binds the build to its tag.
verify_daymail_image() (
  set -euo pipefail
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
  image="$1"
  channel="$2"
  temp="$(mktemp -d "${TMPDIR:-/tmp}/daymail-verify.XXXXXX")"
  volume="$temp/mount"
  mounted=false
  cleanup() {
    if [[ "$mounted" == true ]]; then hdiutil detach "$volume" -quiet || return; fi
    rmdir "$volume" "$temp" 2>/dev/null || true
  }
  trap cleanup EXIT
  mkdir "$volume"
  hdiutil verify -quiet "$image"
  if [[ "$channel" == signed ]]; then
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature "$image"
  fi
  hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$volume" -quiet "$image"
  mounted=true
  [[ "$(readlink "$volume/Applications")" == /Applications ]]
  app="$volume/Daymail.app"
  service="$app/Contents/Library/LoginItems/DaymailMailService.app"
  worker="$app/Contents/Resources/NewsletterBrowser"
  node="$worker/playwright/driver/node"
  /usr/bin/python3 -I "$root/scripts/release/apple-bundle.py" "$app" "$3" "$4" "$5"
  [[ "$(lipo -archs "$app/Contents/MacOS/Daymail")" == arm64 ]]
  for bundle in "$app" "$service"; do
    cmp "$root/docs/marketing/product-page/brand/Daymail.icns" "$bundle/Contents/Resources/Daymail.icns"
  done
  for component in "$app" "$service" "$node" "$app/Contents/Frameworks/Sparkle.framework"; do
    codesign --verify --deep --strict "$component"
    if [[ "$channel" == signed ]]; then
      codesign -dv --verbose=4 "$component" 2>&1 | grep '^Authority=Developer ID Application:' >/dev/null
    else
      codesign -dv --verbose=4 "$component" 2>&1 | grep -Fx 'Signature=adhoc' >/dev/null
    fi
  done
  if [[ "$channel" == signed ]]; then
    codesign -d --entitlements - --xml "$app" 2>/dev/null | /usr/bin/python3 -I -c '
import plistlib, sys
if plistlib.loads(sys.stdin.buffer.read()).get("com.apple.security.cs.disable-library-validation"):
    sys.exit("Developer ID builds must retain library validation.")
'
    spctl --assess --type execute "$app"
  fi
  DAYMAIL_TEST_BROWSER="$worker" "$node" --test "$root/scripts/unsubscribe/worker.test.mjs"
  hdiutil detach "$volume" -quiet
  mounted=false
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ $# != 4 || ! -f "$1" || -L "$1" || ! "$2" =~ ^daymail-(preview|signed)-([1-9][0-9]*)-([1-9][0-9]*)$ ]]; then
    echo "Usage: $0 DMG TAG MARKETING_VERSION EXPECTED_PUBLIC_KEY" >&2
    exit 2
  fi
  verify_daymail_image "$1" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}.${BASH_REMATCH[3]}" "$3" "$4"
fi
