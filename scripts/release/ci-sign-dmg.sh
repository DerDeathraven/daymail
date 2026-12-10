#!/bin/bash
# GitHub-hosted runner only. Keep the import out of the user's login keychain.
set -euo pipefail
umask 077
: "${RUNNER_TEMP:?}" "${DAYMAIL_CERTIFICATE_P12:?}" "${DAYMAIL_CERTIFICATE_PASSWORD:?}"
: "${DAYMAIL_NOTARY_KEY_P8:?}" "${DAYMAIL_NOTARY_KEY_ID:?}" "${DAYMAIL_NOTARY_ISSUER_ID:?}"
private="$(mktemp -d "$RUNNER_TEMP/daymail-signing.XXXXXX")"
export DAYMAIL_SIGNING_KEYCHAIN="$private/release.keychain-db"
cleanup() {
  security delete-keychain "$DAYMAIL_SIGNING_KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$private"
}
trap cleanup EXIT
printf '%s' "$DAYMAIL_CERTIFICATE_P12" | /usr/bin/base64 -D > "$private/release.p12"
printf '%s' "$DAYMAIL_NOTARY_KEY_P8" | /usr/bin/base64 -D > "$private/notary.p8"
password="$(openssl rand -hex 32)"
security create-keychain -p "$password" "$DAYMAIL_SIGNING_KEYCHAIN"
security set-keychain-settings -lut 7200 "$DAYMAIL_SIGNING_KEYCHAIN"
security unlock-keychain -p "$password" "$DAYMAIL_SIGNING_KEYCHAIN"
security import "$private/release.p12" -k "$DAYMAIL_SIGNING_KEYCHAIN" -P "$DAYMAIL_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$DAYMAIL_SIGNING_KEYCHAIN" >/dev/null
DAYMAIL_SIGNING_IDENTITY="$(security find-identity -v -p codesigning "$DAYMAIL_SIGNING_KEYCHAIN" | awk '/"Developer ID Application:/ {print $2; exit}')"
export DAYMAIL_SIGNING_IDENTITY
: "${DAYMAIL_SIGNING_IDENTITY:?The certificate must be a valid Developer ID Application identity with its private key}"
export DAYMAIL_NOTARY_PROFILE=daymail-ci
xcrun notarytool store-credentials "$DAYMAIL_NOTARY_PROFILE" --keychain "$DAYMAIL_SIGNING_KEYCHAIN" \
  --key "$private/notary.p8" --key-id "$DAYMAIL_NOTARY_KEY_ID" --issuer "$DAYMAIL_NOTARY_ISSUER_ID"
unset DAYMAIL_CERTIFICATE_P12 DAYMAIL_CERTIFICATE_PASSWORD DAYMAIL_NOTARY_KEY_P8 DAYMAIL_NOTARY_KEY_ID DAYMAIL_NOTARY_ISSUER_ID password
scripts/package-dmg.sh --release "$@"
