# Daymail for Mac

Daymail runs on Apple silicon with macOS 26 or later. Open the disk image, drag Daymail to Applications and open it. Welcome offers account import and a local test of the newsletter browser. The downloadable app includes Playwright and uses Google Chrome installed in Applications for publisher preference pages. Automated website steps also require a signed-in Codex CLI. The local language model downloads separately.

## Connect the website download

After the first public release, link the jlcd.de download button to the following URL. A jlcd.de redirect can use this URL as its destination. Before enabling the button, open the URL in a signed-out browser and confirm the disk image downloads.

```text
https://github.com/DerDeathraven/daymail/releases/latest/download/Daymail.dmg
```

For the preview channel, label the button **Download unnotarized preview**. Apple has not verified its developer, and macOS Gatekeeper may block launch. When the signed channel ships, update the label to **Download for Mac**.

The SHA-256 file uses the same URL with `.sha256` appended. Both filenames stay the same across releases. Each release has its own tag, commit and download history. Actions artifacts remain available to signed-in collaborators for 14 days. The website uses the public release asset. [GitHub release links](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases) · [Downloading workflow artifacts](https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-workflow-runs/downloading-workflow-artifacts)

## Enable publishing

1. Use the public GitHub repository `DerDeathraven/daymail` for the reviewed source snapshot, set its default branch to `main`, and enable Actions. A pushed branch carries its ancestors. When local history contains private material, initialize the public repository from the reviewed files in a clean Git directory and use a public commit email.
2. In repository settings, configure a GitHub Actions environment named `daymail-release` and restrict its deployment branch to `main`. Add the secrets below through the environment’s Secrets interface. Use a Developer ID Application certificate exported with its private key and a team App Store Connect API key authorized for notarization.
3. A main-branch push or manual workflow run publishes the verified, explicitly labeled unnotarized preview. When signing credentials are configured, set the repository Actions variable `DAYMAIL_PUBLIC_RELEASES` to `true` to switch the same download URL to the signed build. Once a signed build has shipped, the workflow rejects a downgrade to a preview. A release run with missing credentials fails and preserves the existing release.
4. Push to `main` or run **Actions → Daymail DMG → Run workflow** on `main`. The macOS job builds with the checked-in dependency pins, runs synthetic mail and rendering tests, signs the Node helper and embedded Daymail Mail Service before signing the main app with hardened runtime, and mounts the disk image to verify the app and exercise the browser worker. For the signed channel, it also signs the DMG, submits it to Apple, staples the accepted ticket and checks Gatekeeper. A separate job with release write access publishes the disk image and checksum after verification. [GitHub Xcode runner inventory](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md) · [Apple notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

| Environment secret | Value |
| --- | --- |
| `DAYMAIL_CERTIFICATE_P12` | Base64-encoded Developer ID Application PKCS#12 export |
| `DAYMAIL_CERTIFICATE_PASSWORD` | Password for the PKCS#12 export |
| `DAYMAIL_NOTARY_KEY_P8` | Base64-encoded App Store Connect team API private key |
| `DAYMAIL_NOTARY_KEY_ID` | Key ID for that API key |
| `DAYMAIL_NOTARY_ISSUER_ID` | Issuer ID for the API key |

The signing step imports the certificate into a temporary keychain on a GitHub-hosted Mac. Its cleanup removes the keychain and exported files. The release tag includes the workflow run number and attempt. A retry of an older run leaves a newer published build in place.

## Verify a local preview

Use an Apple silicon Mac with Xcode 27.2, its Metal toolchain, and Google Chrome in Applications for the synthetic preference-center test.

```sh
scripts/build.sh -onlyUsePackageVersionsFromResolvedFile
scripts/package-dmg.sh --preview build/Build/Products/Release/Daymail.app build/distribution
(cd build/distribution && shasum -a 256 -c Daymail-preview.dmg.sha256)
```

To check notification permission for the installed build, run its bundled service. It reports the macOS authorization and alert style without opening a mailbox or requesting permission.

```sh
/Applications/Daymail.app/Contents/Library/LoginItems/DaymailMailService.app/Contents/MacOS/DaymailMailService --notification-status
```

A preview tests packaging with an ad-hoc signature. For a public preview, the release explicitly identifies its ad-hoc signature and unnotarized status. Signed releases require Developer ID signing, Apple notarization and Gatekeeper assessment. The distribution copy includes the Node and Playwright notices, Swift package and vendored dependency notices, and the Public Suffix List attribution. Google's development browser and Widevine component stay outside the disk image.
