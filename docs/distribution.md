# Daymail for Mac

Daymail runs on Apple silicon with macOS 26 or later. Open the disk image, drag Daymail to Applications and open it. Welcome offers account import and a local test of the newsletter browser. The downloadable app includes Playwright and uses Google Chrome installed in Applications for publisher preference pages. Automated website steps also require a signed-in Codex CLI. The local language model downloads separately.

## Install and update Daymail

The [JLCD download](https://jlcd.de/daymail/download) already follows the latest public GitHub release. People with a build that predates the updater must install an update-enabled copy in Applications once. Quit Daymail before replacing an older copy. The mint envelope and sunrise match the website and also identify the notification service.

```text
https://github.com/DerDeathraven/daymail/releases/latest/download/Daymail.dmg
```

The packaged app checks daily while Daymail runs. When a new build is ready, **Review Update…** opens Sparkle’s installation dialog. Dismissing the notice leaves installation scheduled for the next quit. Closing the window keeps the app running. Save and close any draft before you restart. The mail service stops during replacement. Reopen Daymail to resume background notifications after an update.

To check now, use **Daymail → Check for Updates…**. Under **Settings → General → Software updates**, turn off automatic installation to review future updates first or disable scheduled checks entirely. Source builds, isolated tests, the notification service and notification-only launches do not check for updates.

The website labels unnotarized previews separately. Apple has not verified their developer, and macOS Gatekeeper may block launch. A Sparkle signature authenticates the update independently of Apple notarization.

The SHA-256 file uses the same URL with `.sha256` appended. Both filenames stay the same across releases. Each release has its own tag, commit and download history. Actions artifacts remain available to signed-in collaborators for 14 days. The website uses the public release asset. [GitHub release links](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases) · [Downloading workflow artifacts](https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-workflow-runs/downloading-workflow-artifacts)

## Configure update signing once

The `daymail-release` environment in `DerDeathraven/daymail` already contains `DAYMAIL_SPARKLE_PRIVATE_KEY` and allows deployments only from `main`. Routine releases reuse this secret. Use the instructions below to restore it if needed. Generating a different key would prevent existing installations from verifying updates.

Both preview and notarized releases require the same Daymail [Sparkle signing key](https://sparkle-project.org/documentation/#signing-feeds). The public key is pinned in `Daymail-Info.plist`. The matching private key belongs in the publisher’s login Keychain under the Sparkle account `local.daymail.client`. Keep an encrypted backup. Never commit the exported key or print it in build logs.

After building with `scripts/build.sh`, run the following on the signing Mac with an authenticated GitHub CLI and access to the protected `daymail-release` environment. The check compares only public values. The last command transfers the private key directly to the environment secret through a pipe.

```sh
(
  set +x
  set -euo pipefail
  gh auth status
  keys=.build/xcode-packages/artifacts/sparkle/Sparkle/bin/generate_keys
  test "$("$keys" --account local.daymail.client -p)" = "$(plutil -extract SUPublicEDKey raw Daymail-Info.plist)"
  secret="$(security find-generic-password -a local.daymail.client -s https://sparkle-project.org -w)"
  test -n "$secret"
  printf '%s' "$secret" |
    gh secret set DAYMAIL_SPARKLE_PRIVATE_KEY --env daymail-release --repo DerDeathraven/daymail
)
```

The app reads [appcast.xml](https://github.com/DerDeathraven/daymail/releases/latest/download/appcast.xml) over HTTPS. The signed feed identifies Daymail and points to the exact tag’s `Daymail.dmg`. This keeps the signature valid even if someone publishes another build between the check and the download. No mail, account data or message identifiers are attached to a check. Keep the public repository, asset names and URL stable across versions.

## Enable publishing

1. Use the public GitHub repository `DerDeathraven/daymail` for the reviewed source snapshot, set its default branch to `main`, and enable Actions. A pushed branch carries its ancestors. When local history contains private material, initialize the public repository from the reviewed files in a clean Git directory and use a public commit email.
2. In repository settings, configure a GitHub Actions environment named `daymail-release` and restrict its deployment branch to `main`. Add the secrets below through the environment’s Secrets interface. Use a Developer ID Application certificate exported with its private key and a team App Store Connect API key authorized for notarization.
3. A main-branch push or manual workflow run publishes the verified, explicitly labeled unnotarized preview. When signing credentials are configured, set the repository Actions variable `DAYMAIL_PUBLIC_RELEASES` to `true` to switch the same download URL to the signed build. Once a signed build has shipped, the workflow rejects a downgrade to a preview. A release run with missing credentials fails and preserves the existing release.
4. Push to `main` or run **Actions → Daymail DMG → Run workflow** on `main`. The macOS job builds with the checked-in dependency pins, runs synthetic mail and rendering tests, signs the Node helper and embedded Daymail Mail Service before signing the main app with hardened runtime, and mounts the disk image to verify the app and exercise the browser worker. For the signed channel, it also signs the DMG, submits it to Apple, staples the accepted ticket and checks Gatekeeper. A separate job with release write access publishes the disk image and checksum after verification. [GitHub Xcode runner inventory](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md) · [Apple notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

| Environment secret | Value |
| --- | --- |
| `DAYMAIL_SPARKLE_PRIVATE_KEY` | Daymail Sparkle signing key for both channels, configured above |
| `DAYMAIL_CERTIFICATE_P12` | Base64-encoded Developer ID Application PKCS#12 export |
| `DAYMAIL_CERTIFICATE_PASSWORD` | Password for the PKCS#12 export |
| `DAYMAIL_NOTARY_KEY_P8` | Base64-encoded App Store Connect team API private key |
| `DAYMAIL_NOTARY_KEY_ID` | Key ID for that API key |
| `DAYMAIL_NOTARY_ISSUER_ID` | Issuer ID for the API key |

The signing step imports the certificate into a temporary keychain on a GitHub-hosted Mac. Its cleanup removes the keychain and exported files. Both app bundles use the workflow run number and attempt as the build number, for example `8.2`. After all packaging and any stapling, the workflow signs the final disk image for Sparkle, signs the feed and verifies both signatures. A missing or mismatched key stops publication. The release job publishes the image, checksum and signed feed together. A retry of an older run leaves a newer published build in place.

## Verify a local preview

Use an Apple silicon Mac with Xcode 27.2 or later, its matching Metal toolchain, and Google Chrome in Applications for the synthetic preference-center test. Locally signed builds and unnotarized previews use `Daymail-AdHoc.entitlements` because both the app and Sparkle lack a team identity. The Developer ID packaging step signs the nested helpers, framework and app with the same identity and enforces library validation.

```sh
scripts/build.sh -onlyUsePackageVersionsFromResolvedFile
scripts/release/test-appcast.sh
scripts/package-dmg.sh --preview build/Build/Products/Release/Daymail.app build/distribution
(cd build/distribution && shasum -a 256 -c Daymail-preview.dmg.sha256)
```

To check notification permission for the installed build, run its bundled service. It reports the macOS authorization and alert style without opening a mailbox or requesting permission.

```sh
/Applications/Daymail.app/Contents/Library/LoginItems/DaymailMailService.app/Contents/MacOS/DaymailMailService --notification-status
```

A preview tests packaging with an ad-hoc signature. For a public preview, the release explicitly identifies its ad-hoc signature and unnotarized status. Signed releases require Developer ID signing, Apple notarization and Gatekeeper assessment. The distribution copy includes the Node and Playwright notices, Swift package and vendored dependency notices, and the Public Suffix List attribution. Google's development browser and Widevine component stay outside the disk image.
