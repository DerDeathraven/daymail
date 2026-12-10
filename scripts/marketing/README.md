# Daymail promotional screenshots

The seven WebPs in `docs/marketing/` use native macOS views and fictional mail. The **1600 × 1640 reader sidebar poster** captures the local development build’s per-email reader in one continuous view. It uses a short masthead so the selected email, correspondent history and numbered message summaries stay in view. Display it at its intrinsic aspect ratio and let phone users open the full-size image to read the individual messages.

The six earlier gallery stills measure 1600 × 1000. Their source was an earlier local working tree. In particular, `daymail-conversation.webp` depicts the earlier whole-thread recap. Conversation, contact history, reply and the current sidebar follow the same fictional print job with Iris Vale at Alder Press.

| Asset | Suggested alt text |
| --- | --- |
| `daymail-annoyance.webp` | The Annoyance List offers sender and domain rules. A message titled “Weekend offers” is marked as held by the list. |
| `daymail-unsubscribe.webp` | Studio Dispatch shows an Unsubscribe button. The request status says it is waiting for confirmation from the publisher. |
| `daymail-triage.webp` | Daymail flags a parcel notice and explains that its sender domain and redelivery link suggest impersonation. |
| `daymail-conversation.webp` | Iris’s Friday press slot conversation appears with a saved recap in the reader sidebar. |
| `daymail-contact.webp` | Iris’s contact history links to her earlier message about the uncoated moss-green cover. |
| `daymail-reply.webp` | A suggested reply to Iris draws on previous exchanges to confirm the six-page PDF and cover stock. |
| `daymail-sidebar.webp` | Iris Vale asks about Friday’s press run. The sidebar shows all three messages with their senders and summaries, her contact card, and earlier exchanges about the cover and proof pages. |

## Refresh the current sidebar poster

Run the native fixture from the repository root on Apple silicon with the project's Xcode toolchain. `DaymailRendering` hosts the views directly. The fixture uses fictional mail, renders in Dark Aqua and writes PNGs into the build directory. Use an English macOS test environment for the English campaign. The poster generator requires Python 3 and Pillow with WebP support.

```sh
export TEST_RUNNER_DAYMAIL_TEST_ARTIFACTS="$PWD/build/marketing-fixtures"
xcodebuild test -project Daymail.xcodeproj -scheme DaymailRendering \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -only-testing:DaymailRenderingTests/ScreenTests/testPrintProofContextCampaignScreens
python3 scripts/marketing/compose.py "$TEST_RUNNER_DAYMAIL_TEST_ARTIFACTS" --only sidebar
```

The `--only sidebar` command reads `Press proof complete sidebar dark.png` and writes only the current sidebar poster. Inspect it at full size and at the gallery's mobile width. The earlier stills use their corresponding historical PNG captures; the generator's other `--only` choices can render individual historical assets from those inputs.
