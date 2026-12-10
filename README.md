# Daymail

**Daymail was 100% AI-developed.** I wanted a tool for my own inbox that could help me spot suspicious mail and decide what needs my attention. I’m sharing it because other people might find it useful, too. Please treat it as a personal project and double-check its suggestions before you act.

A native macOS mail client for accounts already signed into Apple Mail and accounts you connect directly over IMAP/SMTP. Needs Attention brings actionable messages together across accounts. Daymail runs triage, summaries and mailbox questions on Apple silicon. Each account can keep analysis local or send uncertain cases to the OpenAI API or a signed-in Codex CLI after local redaction.

![Daymail shows the sender and explains the warning signs in a fictional parcel notice](docs/marketing/daymail-triage.webp)

## Download for Mac

Daymail requires an Apple silicon Mac running macOS 26 or later. Download `Daymail.dmg` and its SHA-256 checksum from the [latest release](https://github.com/DerDeathraven/daymail/releases/latest). Releases labeled **Preview** have no Apple notarization. macOS may block them on first open. If a release is still building, you can build from source using the steps below.

## Open Daymail

Build on an Apple silicon Mac with macOS 26 or later. This checkout was built using Xcode 27.2, Swift 6.4, and Xcode’s Metal compiler component.

1. Open `Daymail.xcodeproj`, select **Daymail** and **My Mac**, and run it. From Terminal, `scripts/build.sh` creates `build/Build/Products/Release/Daymail.app`.
2. Select **Use Apple Mail Accounts…**, allow Daymail to control Mail when macOS asks, and click **Connect** beside each account you want. If an account has aliases, choose its sending address. Daymail uses Apple Mail’s existing sign-in, including accounts that use OAuth. If an account is missing, enable Mail for it in System Settings → Internet Accounts and refresh the picker. You can manage the permission in System Settings → Privacy & Security → Automation. [Apple’s account guide](https://support.apple.com/guide/mail/mail35803/mac) · [Automation settings](https://support.apple.com/guide/mac-help/mchl07817563/mac)
3. In **Settings → Intelligence**, select **Download Local Model** (about 2.3 GB). Once it shows “Ready on this Mac,” local inference works offline.
4. Choose **Local only**, **Local + OpenAI API**, or **Local + Codex CLI** per account. The API option uses a key from Settings and starts with a $10 monthly budget. Codex uses the allowance of the ChatGPT account signed into the CLI on this Mac. Check the connection under **Settings → Intelligence**. To sign in, run `codex login` and choose ChatGPT. [Codex authentication](https://learn.chatgpt.com/docs/auth)
5. To file recurring mail automatically, open a message, choose **Create rule**, check the exact sender and subject, choose a folder, and approve the rule. Enable **Allow automatic filing for this account** in account settings. Daymail checks each new match locally and keeps uncertain, risky or actionable messages in the inbox. Activity records moves and offers Undo when it can verify the destination.

AI-chosen folders are suggestions in this release. You can apply one immediately or choose another folder. The [filing evaluation](Packages/MailIntelligence/Quality/held-out-receipts.html) explains why automatic category rules are still under evaluation.

Linked accounts start in Local Only mode. Apple Mail runs as needed, synchronizes folders and flags with the provider, and handles outgoing delivery and Sent copies. Daymail keeps its editable drafts on this Mac. For a reply to an identified message in the same account, Daymail uses Apple Mail’s reply command. The message appears in conversation history when its Sent copy is synchronized. If you disconnect an account in Daymail, it stays signed in to Apple Mail.

**Get Mail** asks Apple Mail to check each linked account for new messages. Daymail checks all inboxes ahead of older folders and continues importing the archive in batches. Click the sync status at the bottom of the sidebar to see when each inbox was checked, how many headers are left to import, and any account error. **All Inboxes** shows incoming messages as soon as their headers are available.

To connect independently, choose **Add IMAP Account…** and enter the provider’s server settings and password or app password. Ports 993 and 465 use implicit TLS. Ports 143 and 587 use STARTTLS.

In **Settings → General → Edit** beside an account, use **AI context for this account** to set separate **Summary base prompt** and **Reply base prompt** fields. Describe the project, useful terminology, and your preferred focus, tone or language (up to 4,000 characters each). Empty fields use the defaults. New summaries use that account’s summary context. Both prompts also provide business background for spam and scam checks. Changing them makes older mail eligible for background rechecks while preserving your corrections. Prompts stay on this Mac. Hybrid requests privacy-filter context, which may remove names and details.

In a reply, click **Suggest Reply** to open the conversation beside your draft. Ask for changes, then choose **Insert Reply** or **Replace Reply** when a version is ready. You can undo that edit. Your signature and the folded **Original message** are included when you send. Hiding the panel keeps the conversation available until you close the draft or change the sending account.

With **Local + Codex CLI**, each suggestion and revision is written by Codex. The local model anonymizes the source thread, current draft, revision history and reply guidance first. Sender and link domains stay on the Mac for these requests. If anonymization fails, Daymail keeps your draft and shows the reason. **Settings → Privacy** shows the sanitized input Daymail gave Codex. Mailbox questions spanning accounts use remote inference only when every source account selects the same provider.

Settings also controls launch at login and actionable-mail notifications. The app can continue running with its window closed. Keep the Mac awake and signed in for continuous processing.

## Data

Daymail stores its private SQLite database, downloaded model, cloud receipts and extracted attachments under `~/Library/Application Support/Daymail`. Apple Mail retains its account credentials. Daymail stores its direct IMAP/SMTP passwords and optional OpenAI API key in Keychain. Reading mail preserves unread status.

Use All Mail to search your folders. Combine keywords with `from:sender`, `after:YYYY-MM-DD` and `before:YYYY-MM-DD`. Search coverage grows as bodies download. Mailbox chat cites messages from its local retrieval set.

## Filter and sort a mailbox

Click an account name to open its inbox. The chevron beside it opens its folder list. Use **All risks** above the messages to choose **Safe**, **Suspicious** or **Obvious Scam** within the current mailbox. The sidebar shortcuts still show those verdicts across accounts. Unassessed messages remain visible with **All risks**.

**Newest first** is the default. Choose **Oldest first** to work through a backlog, or **Important first** to bring completed, safe mail marked for attention to the top. Each priority group shows the newest mail first. In date order, Today and Yesterday have their own headings. Warning rows show the full sender domain beneath the subject so you can check who sent the message before opening it.

If a connected mailbox search finds messages whose headers are still missing, Daymail tells you that the list is partial. Choose **All risks** and **Load More Messages** to fetch another batch.

## Read a conversation

Open a mailbox row to see its sent and received messages together. Daymail opens at the newest message that matches your current folder, filter or search. The stack runs oldest first. Click a number in the map on the right to jump to that message. In a narrow window, click **Message 2 of 4** (or the current position) to open the map.

Blue outgoing arrows mark **Sent** and purple incoming arrows mark **Received**. Each message has its own reply controls, safety verdict and attachments. Browsing the conversation preserves unread flags. Daymail matches reply headers within each account and counts a message copied to multiple folders once. Emails that only share a subject stay separate.

## Open a sender’s profile

Choose **Profile** beside the conversation map, or open it in a draft after entering a recipient. A personal profile shows earlier exchanges with that address in the sending or receiving account, across subjects. Each note opens its source message. Daymail prepares the notes on this Mac as incoming mail and confirmed Sent copies sync. Older mail fills in as the local model has capacity.

For newsletters and automated company mail, Profile shows a dated snapshot of distinct received messages in synced mail. Counts refresh daily while Daymail is running and catch up when it next runs. **Sender domain authenticated** means the account’s trusted receiving service reported a DMARC pass for the displayed message’s From domain.

## Read formatted mail

Open a newsletter or receipt marked **Safe** to read its HTML in **Formatted** view. The body fits the width of the reading pane. Use **Plain text** above the body to switch for that message. Messages awaiting a verdict or carrying a warning start in plain text.

## Read a triage warning

The sidebar offers four views across accounts and folders. **All Mail** includes every indexed message. **Safe** shows messages whose completed assessment found no warning signs. **Suspicious** includes suspected spam and sender mismatches. **Obvious Scam** shows messages with corroborating evidence of fraud. Mail still awaiting assessment stays visible in All Mail.

**Review** is for messages with a warning or an unresolved assessment. When the local model finds a routine message ordinary and the only open question is where to file it, Daymail marks it **Looks safe** and leaves it in its folder. This also applies to previously assessed mail.

Each message row has a slim colored edge and a symbol beside the sender. A green shield means Looks safe, an amber triangle means Suspicious or Suspected spam, and a red octagon means Obvious scam. A neutral question mark marks mail awaiting analysis or review. Hover over the symbol for its meaning, or use VoiceOver. Open the message to see the verdict in plain text and the reason for a warning.

For example, a message claiming to be Hermes Germany from an unrelated domain earns an amber warning. A request to reschedule delivery through a shortened link can raise it to red. The sender check uses the claimed identity and the actual From domain. A Japanese address alone is neutral. [Hermes Germany’s security guidance](https://business.myhermes.de/sicherheit/)

A message posing as Spotify from an unrelated sender domain and asking you to update your payment details is marked **Obvious Scam**. Daymail checks the request locally, including in previously classified mail. [Spotify’s guidance on suspicious email](https://support.spotify.com/us/article/spotify-email-legit/)

Daymail checks cached sender and link evidence locally, even before a model is installed. Header-only mail may need its body to arrive before enough evidence is available.

For English and German mail, the triage prompt asks what the sender wants you to do and what evidence supports the request. A vendor asking for a new bank account can warrant review even in a familiar thread with passing authentication. The model should explain the change and identify anything that needs independent confirmation. All three modes use the same criteria. Remote assessments use the locally redacted evidence.

## Keep a company's promotions out of the inbox

Open a newsletter and click **Unsubscribe**. Daymail immediately filters mail from the sender’s domain across your accounts. For a known shared mail provider it filters the individual address. The unsubscribe itself uses the account that received the newsletter. In the downloadable app, website preference pages use a separately installed Google Chrome. Email and one-click unsubscribe work without Chrome.

Daymail sends the list’s unsubscribe email, submits a verified one-click request, or opens the publisher’s preference center in a private Playwright browser. Website steps use your signed-in Codex CLI, including on Local Only accounts. The CLI receives control types and identifiers. The browser keeps the actual links, form values and receiving address on your Mac and submits them to the publisher when needed. Daymail selects all clearly labeled marketing options for removal and preserves receipts and account notices.

Open **Annoyance List → Manage Senders…** to see progress. **Unsubscribe requested** means the request was submitted. **Unsubscribed** means Daymail found a publisher confirmation or verified the saved preferences. If the site requires a login or CAPTCHA, choose **Finish in browser** when convenient. Removing a local rule restores normal inbox routing. Resubscribing is a separate action with the publisher.

Open a message and choose **Add to Annoyance List…**. Choose the sender address to match just that mailbox, or **Company domain** to include other addresses at that domain and its subdomains. For example, enter `shop.example` to cover both `offers.shop.example` and `orders.shop.example`. The rule applies to incoming mail across your Daymail accounts, including messages already in your inbox.

Matching mail waits in **Annoyance List**. A completed, safe assessment returns high-priority messages to the inbox with the **Important** Smart Tag. Normal-priority messages can also get through when they require action or are recognized as a receipt, order or delivery. Promotions, uncertain messages and mail still waiting for analysis stay available in the separate mailbox. Open **Annoyance List → Manage Senders…** to edit the list. Removing the last matching rule restores the usual inbox view. Sorting happens on this Mac and leaves the provider's folders intact.

## Find older mail with Smart Tags

Choose **Newsletter**, **Important**, **Shopping** or **Delivery** under **Smart Tags** in the sidebar. The views collect assessed mail across your accounts and folders. Each message row shows its tags below the safety icon. A shipping confirmation can show both the Shopping bag and the Delivery parcel. Hover over a symbol to see its name, or open the message to read its tags. Newsletters need evidence of a publication, and Important reflects the assessment’s high-priority rating. Tags are local and leave the message in its folder.

With the model installed, Daymail gives new mail and explicit retries priority and works through older mail when the Mac has capacity. It fetches missing historical bodies from eligible folders, including mail older than 90 days. Sent, draft, outbox, deleted and junk folders are excluded. Archive work uses the account’s selected AI mode. API requests count toward the monthly API budget and Codex requests consume the signed-in account’s allowance.

**Settings → Intelligence** shows the current prompt version and archive status. In a message, choose **Show details** to see which version assessed it. Hover over the short version to see the full fingerprint. A prompt change queues older assessments for another pass, including mail assessed before version tracking. Daymail keeps the previous verdict while waiting and preserves your corrections.

## Development

The Xcode app depends on the DaymailBridge package in the project root. Packages under `Packages/` own persistence, mail transport and intelligence. The [offline handbook](docs/index.html) records capabilities, decisions, history, release checks and porting contracts. The [release guide](docs/distribution.md) covers packaging, signing and the website download. The [source publication guide](docs/public-source.md) describes the reviewed export. See [AGENTS.md](AGENTS.md) before changing behavior. Rebuild the handbook with `python3 scripts/docs.py` and check for stale pages with `python3 scripts/docs.py --check`.

The transport loopback runner uses synthetic accounts and a local test server. The scale test uses a temporary SQLite database.

The first app build downloads pinned Playwright and Chromium archives, verifies their SHA-256 digests, and caches them under `.build`. The bundled Apple silicon browser adds about 518 MB to the app. A signed-in Codex CLI is needed for automated website steps.

```sh
Packages/MailTransportKit/Scripts/test-loopback.sh
DAYMAIL_SCALE_TEST=1 swift test --package-path Packages/MailStore
scripts/test-mail-integration.sh
```

To include the end-to-end filing test, set `MAIL_AI_MODEL_CACHE` to a directory containing the verified `Models/` folder when running the integration script. The default installation uses `~/Library/Application Support/Daymail/Intelligence`. The test reads the model and keeps its accounts, mail and AI ledger in a temporary directory.

To exercise the signed-in Codex reply path, set `DAYMAIL_LIVE_CODEX_REPLY=1` in the DaymailBridge test environment and run `signedInCodexWritesAnAnonymizedReply`. It uses the installed local model and a temporary mailbox. It requests a suggestion and a revision in two Codex turns, then checks both sanitized receipts and the API spending total.

Open the Daymail scheme in Xcode and run its UI tests. Run MailIntelligence package tests through Xcode so the MLX Metal resources are compiled. Xcode’s Components settings can install the Metal Toolchain.
