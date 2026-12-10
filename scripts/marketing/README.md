# Daymail promotional screenshots

The three 1600 × 1000 WebP files in `docs/marketing/` show details from native macOS views. All people, addresses, messages and reply suggestions come from the offline fixtures in `Tests/DaymailRenderingTests/ScreenTests.swift`. The artwork enlarges individual panels and adds a headline outside the app.

| Asset | Suggested alt text |
| --- | --- |
| `daymail-triage.webp` | Daymail flags a fictional parcel notice and explains that its sender domain and redelivery link suggest impersonation. |
| `daymail-conversation.webp` | A six-message conversation map shows sent and received messages beside the selected exchange. |
| `daymail-reply.webp` | The reply assistant turns a request for a shorter answer into a Thursday meeting suggestion with an Insert Reply button. |

## Regenerate

From the repository root on Apple silicon with the project's Xcode toolchain, run the three native fixtures. `DaymailRendering` hosts the views directly. These tests use fictional mail and never start the production app. The second command needs Python 3 and Pillow with WebP support. Use an English macOS test environment for the English campaign.

```sh
export TEST_RUNNER_DAYMAIL_TEST_ARTIFACTS="$PWD/build/marketing-fixtures"
xcodebuild test -project Daymail.xcodeproj -scheme DaymailRendering \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -only-testing:DaymailRenderingTests/ScreenTests/testRiskFiltersAndCollapsedWarningsRenderInBothAppearances \
  -only-testing:DaymailRenderingTests/ScreenTests/testConversationMapJumpsToTheSentCardAndPreservesTheMailboxSelection \
  -only-testing:DaymailRenderingTests/ScreenTests/testAccountContextSettingsAndReplyComposerRender
python3 scripts/marketing/compose.py "$TEST_RUNNER_DAYMAIL_TEST_ARTIFACTS"
```

Inspect all three images after UI changes. The crop coordinates in `compose.py` use native macOS points and scale with the capture resolution.
