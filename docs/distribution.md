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

The [signed update feed](https://github.com/DerDeathraven/daymail/releases/latest/download/appcast.xml) points to the exact release tag’s disk image. The checksum URL ends in `Daymail.dmg.sha256`. Keep these addresses and the Daymail update key stable across versions. Update checks send no mail, account details or message identifiers.

## Publish an update

1. Open a pull request against `main` in `DerDeathraven/daymail`. Review the changes, especially the workflows, dependency versions and signing tools. The required **Daymail preflight** check must pass. This project has a single owner and requires no second reviewer. Keep private history out of the public branch by following the [source publication guide](public-source.md).
2. Merge the reviewed change. A push to `main` rehearses packaging, inspection, signing with a disposable key and verification. It leaves the public download unchanged. A manual run with **Publish** unchecked does the same.
3. After the rehearsal passes, select **Actions → Daymail DMG → Run workflow**, choose `main`, check **Publish this commit as an update** and start the run. This builds a fresh candidate.
4. Open the run when it pauses for approval. Match the commit SHA to the reviewed commit. Check the version, channel, build number and disk image SHA-256 in the job summaries. For a preview, the build and inspection digests must match. Select **Review deployments**, choose `daymail-release` and click **Approve and deploy** to allow Sparkle signing. Reject the deployment if any detail is unexpected.
5. Confirm the publish job reports an immutable release with exactly `Daymail.dmg`, `Daymail.dmg.sha256` and `appcast.xml`. It compares the public JLCD download and the public feed with the verified bytes. A failure during these final checks can happen after publication. Check the existing tag before retrying.

Both app bundles use the run number and attempt as the build number, such as `10.2`. A retry of publication alone keeps the original build and tag. Rebuild if `main` advances or the one-day Actions artifacts expire. A newer or equal published build blocks promotion. Once a Developer ID release ships, the workflow rejects a return to previews. To correct an immutable release, publish a newer build.

## Protect release access

Allow only `actions/checkout`, `actions/upload-artifact` and `actions/download-artifact` at their approved full commit SHAs. Require a pull request and **Daymail preflight** on `main`. Keep immutable releases enabled for future publications. These settings do not retroactively protect earlier releases.

Both `daymail-release` and `daymail-apple` accept deployments only from `main`. The repository owner is the sole required reviewer and can approve their own run. Administrator bypass is disabled. This extra confirmation guards against accidental publication. Someone who takes over the owner account could still start and approve a release.

The `daymail-release` environment holds `DAYMAIL_SPARKLE_PRIVATE_KEY`. Both release channels use this key. Keep an encrypted backup and restore the same key if needed. The public key in `Daymail-Info.plist` must match the workflow. A different key would interrupt updates for installed copies.

### Enable Developer ID releases

The `daymail-apple` environment is empty and Developer ID releases are disabled. Public previews carry an ad-hoc app signature and a signed Sparkle feed. To enable [Apple notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution), add these secrets to `daymail-apple` and then set the repository Actions variable `DAYMAIL_PUBLIC_RELEASES` to `true`.

| Apple environment secret | Value |
| --- | --- |
| `DAYMAIL_CERTIFICATE_P12` | Base64-encoded Developer ID Application PKCS#12 export |
| `DAYMAIL_CERTIFICATE_PASSWORD` | Password for the PKCS#12 export |
| `DAYMAIL_NOTARY_KEY_P8` | Base64-encoded App Store Connect team API private key |
| `DAYMAIL_NOTARY_KEY_ID` | Key ID for that API key |
| `DAYMAIL_NOTARY_ISSUER_ID` | Issuer ID for the API key |

Developer ID releases require two approvals in order. Review the build summary and approve `daymail-apple` first. The Apple job validates the preview bundle, signs the nested components and app, signs the disk image, submits it to Apple and staples the accepted ticket. It uses separate temporary keychains and never runs the candidate. A failure stops the release. Signing and stapling change the disk image. Check the final SHA-256 in the inspection summary before approving `daymail-release` for Sparkle signing. Rehearsals still use an ad-hoc preview.

## Review signing tools

The build and browser tests run without release credentials. A fresh Mac inspects the final image. The Sparkle signer receives the verified image, fetches its own checksum-pinned signing tool and signs the image and feed offline without mounting the image. Only the publisher can write a release. It verifies both signatures with the pinned public key and rechecks the commit, channel and build order.

Run `python3 scripts/release/check-pins.py` to check the release tool hashes. Only after reviewing intentional tool or entitlement changes, run `python3 scripts/release/check-pins.py --update`. Inspect the resulting diff, rerun the check and include the pins in the same pull request. Coordinate changes to the pinned Actions commits with the repository allowlist.

**Daymail release integrity** runs daily and on demand with read-only permissions. It checks the public rules on `main`, environment restrictions, release assets, JLCD download and update feed. It compares build 9.1 with the reviewed checksums and verifies both signatures on newer releases. Check Actions for warnings about missing approval or admin bypass. An administrator can change the workflow itself. Keep GitHub account recovery methods and a backup of the update key separate from GitHub.

## Verify a local preview

Use an Apple silicon Mac with Xcode 27.2 or later, its matching Metal toolchain, and Google Chrome in Applications for the synthetic preference-center test. Locally signed builds and unnotarized previews use `Daymail-AdHoc.entitlements` because both the app and Sparkle lack a team identity. The Developer ID packaging step signs the nested helpers, framework and app with the same identity and enforces library validation.

```sh
scripts/build.sh -onlyUsePackageVersionsFromResolvedFile
python3 scripts/release/check-pins.py
python3 scripts/release/test-policy.py
scripts/release/test-feed.sh "$PWD/.build/xcode-packages/artifacts/sparkle/Sparkle/bin/sign_update"
scripts/package-dmg.sh --preview build/Build/Products/Release/Daymail.app build/distribution
(cd build/distribution && shasum -a 256 -c Daymail-preview.dmg.sha256)
```

To check notification permission for the installed build, run its bundled service. It reports the macOS authorization and alert style without opening a mailbox or requesting permission.

```sh
/Applications/Daymail.app/Contents/Library/LoginItems/DaymailMailService.app/Contents/MacOS/DaymailMailService --notification-status
```

A preview tests packaging with an ad-hoc signature. For a public preview, the release explicitly identifies its ad-hoc signature and unnotarized status. Signed releases require Developer ID signing, Apple notarization and Gatekeeper assessment. The distribution copy includes the Node and Playwright notices, Swift package and vendored dependency notices, and the Public Suffix List attribution. Google's development browser and Widevine component stay outside the disk image.
