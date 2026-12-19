# Daymail promotional screenshots

For the standalone website, see the [product-page assets and placement guide](../../docs/marketing/product-page/README.md).

The eight 1600 × 1000 WebPs in `docs/marketing/` use native macOS views and fictional mail. Three posters use the local development build. **Who said what?** enlarges the numbered message summaries and an earlier exchange from the reader sidebar. **Ask for a rewrite.** follows a suggested reply through a requested edit. **Read it right here.** shows the floating Daymail Preview window that opens when someone clicks a mail notification. Use the same landscape artwork in the gallery and in the full-size view.

The other five gallery stills come from an earlier local working tree. In particular, `daymail-conversation.webp` depicts the earlier whole-thread recap. Conversation, contact history, reply, preview and sidebar follow the same fictional print job with Iris Vale at Alder Press.

| Asset | Suggested alt text |
| --- | --- |
| `daymail-annoyance.webp` | The Annoyance List offers sender and domain rules. A message titled “Weekend offers” is marked as held by the list. |
| `daymail-unsubscribe.webp` | Studio Dispatch shows an Unsubscribe button. The request status says it is waiting for confirmation from the publisher. |
| `daymail-triage.webp` | Daymail flags a parcel notice and explains that its sender domain and redelivery link suggest impersonation. |
| `daymail-conversation.webp` | Iris’s Friday press slot conversation appears with a saved recap in the reader sidebar. |
| `daymail-contact.webp` | Iris’s contact history links to her earlier message about the uncoated moss-green cover. |
| `daymail-reply.webp` | Rowan asks the reply assistant to lead with the deadline and use two sentences. The revised reply retains the six-page PDF and moss-green cover, with Insert Reply available. |
| `daymail-notification.webp` | A floating Daymail Preview window shows Iris’s email that the press proof is ready. Looks safe and the See in Daymail button appear above the message. |
| `daymail-sidebar.webp` | Numbered Received and Sent summaries show Iris asking about Friday’s print run and Rowan promising proofs by Thursday noon. Last time you spoke links to Iris’s earlier email choosing an uncoated moss-green cover. |

## Refresh the current posters

Run the native fixture from the repository root on Apple silicon with the project's Xcode toolchain. `DaymailRendering` hosts the views directly. The fixture uses fictional mail, renders in Dark Aqua and writes PNGs into the build directory. Use an English macOS test environment for the English campaign. The poster generator requires Python 3 and Pillow with WebP support.

```sh
export TEST_RUNNER_DAYMAIL_TEST_ARTIFACTS="$PWD/build/marketing-fixtures"
xcodebuild test -project Daymail.xcodeproj -scheme DaymailRendering \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -only-testing:DaymailRenderingTests/ScreenTests/testPrintProofContextCampaignScreens \
  -only-testing:DaymailRenderingTests/ScreenTests/testPrintProofFloatingPreviewCampaignScreen
python3 scripts/marketing/compose.py "$TEST_RUNNER_DAYMAIL_TEST_ARTIFACTS" --only reply notification sidebar
```

Use individual names after `--only` to refresh a single poster. The reply capture is `Press proof reply revision dark.png`, the window capture is `Press proof floating preview dark.png`, and the sidebar capture is `Press proof complete sidebar dark.png`. Inspect the results at full size and at the gallery's mobile width. The earlier stills use their corresponding historical PNG captures.

## Rebuild the standalone page assets

Run the following from the repository root in an English macOS test environment. The fixtures render in Dark Aqua. The first run captures Iris’s print job, expanded history and notification window. The second captures the full inbox, risk assessment, Annoyance List and unsubscribe states. Feature controls render at 2× and the complete inbox window uses the display’s native resolution.

```sh
export TEST_RUNNER_DAYMAIL_RETINA_FIXTURES=1
export TEST_RUNNER_DAYMAIL_TEST_ARTIFACTS="$PWD/build/product-page-context-fixtures"
xcodebuild test -project Daymail.xcodeproj -scheme DaymailRendering \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -only-testing:DaymailRenderingTests/ScreenTests/testPrintProofContextCampaignScreens \
  -only-testing:DaymailRenderingTests/ScreenTests/testPrintProofFloatingPreviewCampaignScreen

export TEST_RUNNER_DAYMAIL_TEST_ARTIFACTS="$PWD/build/product-page-fixtures"
xcodebuild test -project Daymail.xcodeproj -scheme DaymailRendering \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -only-testing:DaymailRenderingTests/ScreenTests/testProductPageWorkspaceHero \
  -only-testing:DaymailRenderingTests/ScreenTests/testRiskFiltersAndCollapsedWarningsRenderInBothAppearances \
  -only-testing:DaymailRenderingTests/ScreenTests/testAnnoyanceListFromAMessageAndFromTheSidebar \
  -only-testing:DaymailRenderingTests/ScreenTests/testUnsubscribeInReaderAndAnnoyanceList
python3 scripts/marketing/product_hero.py
python3 scripts/marketing/product_features.py
```

Both generators export transparent WebP and PNG compositions to `docs/marketing/product-page/`. Each also writes level, independently placeable controls to `pieces/` at the native capture resolution. Crop coordinates in `Composition.place` are macOS points. Positions and widths are final image pixels. Check the enlarged controls against the original rows after changing any UI spacing. Use `--only reply notification` with `product_features.py` to rebuild selected stories.

For the brand files, edit `docs/marketing/product-page/brand/daymail-mark.svg` and run `python3 scripts/marketing/product_icon.py`. The icon renderer requires Pillow, librsvg’s `rsvg-convert` and macOS `iconutil`.
