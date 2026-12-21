#!/bin/bash
# No network, inherited environment or writes outside the staging folder.
set +x
set -euo pipefail
: "${DAYMAIL_SPARKLE_PRIVATE_KEY:?Missing update signing key}"
export -n DAYMAIL_SPARKLE_PRIVATE_KEY
stage="$(cd "$1" && pwd -P)"
tool="$(cd "$(dirname "$0")" && pwd -P)/sign-feed.sh"
printf '%s' "$DAYMAIL_SPARKLE_PRIVATE_KEY" | /usr/bin/env -i PATH=/usr/bin:/bin \
  /usr/bin/sandbox-exec -D "STAGE=$stage" -p '(version 1) (allow default) (deny network*)
    (deny file-write*) (allow file-write* (subpath (param "STAGE")) (literal "/dev/null"))' \
  /bin/bash "$tool" "$stage" "$RELEASE_TAG" "$MARKETING_VERSION" "$DMG_SHA" "$2" >/dev/null 2>&1 ||
  { echo "Sparkle signing failed. No signer output is forwarded to the workflow log." >&2; exit 1; }
