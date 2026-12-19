# Daymail

**Daymail was 100% AI-developed.** I wanted a tool for my own inbox that could help me spot suspicious mail and decide what needs my attention. I’m sharing it because other people might find it useful, too. Please treat it as a personal project and double-check its suggestions before you act.

A native macOS mail client for accounts already signed into Apple Mail and accounts you connect directly over IMAP/SMTP. Needs Attention brings actionable messages together across accounts. Daymail runs triage, summaries and mailbox questions on Apple silicon. Each account can keep analysis local or send uncertain cases to the OpenAI API or a signed-in Codex CLI after local redaction.

![Daymail shows the sender and explains the warning signs in a fictional parcel notice](docs/marketing/daymail-triage.webp)

## Download for Mac

Daymail requires an Apple silicon Mac running macOS 26 or later. Download `Daymail.dmg` and its SHA-256 checksum from the [latest release](https://github.com/DerDeathraven/daymail/releases/latest). Releases labeled **Preview** have no Apple notarization. macOS may block them on first open. If a release is still building, you can build from source using the steps below.

The first version with automatic updates requires a one-time download. Drag Daymail to Applications and open it there. Daymail checks daily and shows a notice when a new version is ready. Choose **Review Update…** to install and restart, or let it install the next time you quit. Use **Daymail → Check for Updates…** to check now. Change automatic checks and installation in **Settings → General → Software updates**. See [distribution and update signing](docs/distribution.md) for release setup.

## Set up Daymail

Drag Daymail from the disk image to Applications and open it. Welcome lets you connect mail and check which features are ready on your Mac.

1. Select **Choose Apple Mail Accounts…**, allow Daymail to control Mail when macOS asks, and click **Connect** beside each account you want. If an account has aliases, choose its sending address. Daymail uses Apple Mail’s existing sign-in, including accounts that use OAuth. If an account is missing, enable Mail for it in System Settings → Internet Accounts and refresh the picker. You can manage the permission in System Settings → Privacy & Security → Automation. For a direct IMAP/SMTP connection, choose **Add IMAP Account…**. [Apple’s account guide](https://support.apple.com/guide/mail/mail35803/mac) · [Automation settings](https://support.apple.com/guide/mac-help/mchl07817563/mac)
2. Select **Check My Setup**. Daymail opens a blank page locally to test the newsletter browser and checks whether Codex can automate website steps. If a check fails, follow the suggested fix or choose **Copy Repair Prompt** and paste it into your preferred assistant. Select **Check Again** after the fix. Email and verified one-click unsubscribe can work without a browser.
3. For on-device triage, summaries and mailbox questions, select **Download Local Model** (about 2.3 GB). Once it shows “Ready on this Mac,” local inference works offline. Return to the guide from **Help → Welcome to Daymail…** at any time or choose **Open Setup Guide…** in an empty mailbox.
4. Choose **Local only**, **Local + OpenAI API**, or **Local + Codex CLI** per account. The API option uses a key from Settings and starts with a $10 monthly budget. Codex uses the allowance of the ChatGPT account signed into the CLI on this Mac. Check the connection under **Settings → Intelligence**. To sign in, run `codex login` and choose ChatGPT. [Codex authentication](https://learn.chatgpt.com/docs/auth)
5. To file recurring mail automatically, open a message, choose **Create rule**, check the exact sender and subject, choose a folder, and approve the rule. Enable **Allow automatic filing for this account** in account settings. Daymail checks each new match locally and keeps uncertain, risky or actionable messages in the inbox. Activity records moves and offers Undo when it can verify the destination.

Open **Mailbox → Filing Rules** for **Suggestions** and **Saved Rules**. Review matching suggestions together, open an example, then choose the destination and whether to approve the rule. Saved Rules shows the filing status and account settings. AI-chosen folders are suggestions in this release. You can apply one immediately or choose another folder. The [filing evaluation](Packages/MailIntelligence/Quality/held-out-receipts.html) explains why automatic category rules are still under evaluation.

Linked accounts start in Local Only mode. Apple Mail runs as needed, synchronizes folders and flags with the provider, and handles outgoing delivery and Sent copies. Daymail keeps its editable drafts on this Mac. For a reply to an identified message in the same account, Daymail uses Apple Mail’s reply command. The message appears in conversation history when its Sent copy is synchronized. If you disconnect an account in Daymail, it stays signed in to Apple Mail.

**Get Mail** asks Apple Mail to check each linked account for new messages. Daymail checks all inboxes ahead of older folders and continues importing the archive in batches. Click the sync status at the bottom of the sidebar to see when each inbox was checked, how many headers are left to import, and any account error. **All Inboxes** shows incoming messages as soon as their headers are available.

To connect independently, choose **Add IMAP Account…** and enter the provider’s server settings and password or app password. Ports 993 and 465 use implicit TLS. Ports 143 and 587 use STARTTLS.

In **Settings → General → Edit** beside an account, use **AI context for this account** to set separate **Summary base prompt** and **Reply base prompt** fields. Describe the project, useful terminology, and your preferred focus, tone or language (up to 4,000 characters each). Empty fields use the defaults. New summaries use that account’s summary context. Both prompts also provide business background for spam and scam checks. Changing them makes older mail eligible for background rechecks while preserving your corrections. Prompts stay on this Mac. Hybrid requests privacy-filter context, which may remove names and details.

In a reply, click **Suggest Reply** to open the conversation beside your draft. Suggestions and revisions use the selected email and its earlier thread messages. When available, they also use the saved message summary and a conversation recap that applies to the selected email. A one-to-one reply can draw on up to three earlier exchanges with that person on other subjects in the same account.

Ask for changes, then choose **Insert Reply** or **Replace Reply** when a version is ready. You can undo that edit. Your signature and the folded **Original message** are included when you send. Hiding the panel preserves your suggestions. Changing the sending account or recipients clears suggestions prepared for the previous audience.

With **Local + Codex CLI**, each suggestion and revision is written by Codex. The local model anonymizes the source thread, current draft, revision history and reply guidance first. Sender and link domains stay on the Mac for these requests. If anonymization fails, Daymail keeps your draft and shows the reason. **Settings → Privacy** shows the sanitized input Daymail gave Codex. Mailbox questions spanning accounts use remote inference only when every source account selects the same provider.

Under **Settings → General → Background mail**, turn on **Mail notifications** and choose **All new inbox mail** or **Important or actionable only**. All new inbox mail alerts as headers arrive, including while analysis is pending. **Send Test Notification** lets you try the whole interaction. macOS lists the sender as **Daymail Mail Service**.

Click an alert to preview the sender, subject, threat rating and email without changing its read status. The preview stays above the active app, including in full screen. Choose **See in Daymail** to open the full conversation and mark that email as read.

Turn on **Keep checking after Quit** to receive incoming-mail alerts after the main app exits. Allow the service under **System Settings → General → Login Items & Extensions** if prompted. **Check Account Access** checks the service’s access to your linked accounts. Closing the window keeps the full app running. Keep the Mac awake and signed in for continuous checking. **Launch Daymail at login** controls the main app separately.

## Troubleshoot sync and replies

Open **Settings → General → Open Diagnostic Log…** to see the last 48 hours of activity, newest first. After a problem, look near the time it happened. **Errors only** narrows the list, and **Copy Visible Log** copies the displayed entries. Turn the filter off to see the steps before a failure and whether a later attempt recovered.

The app and background mail service write to `~/Library/Application Support/Daymail/Diagnostics/activity.sqlite`. Entries identify operations, outcomes and short local IDs. Mail text, addresses, prompts and credentials stay out of the log.

## Data

Daymail stores its private SQLite database, downloaded model, cloud receipts and extracted attachments under `~/Library/Application Support/Daymail`. Apple Mail retains its account credentials. Daymail stores its direct IMAP/SMTP passwords and optional OpenAI API key in Keychain.

Use All Mail to search your folders. Combine keywords with `from:sender`, `after:YYYY-MM-DD` and `before:YYYY-MM-DD`. Search coverage grows as bodies download. Mailbox chat cites messages from its local retrieval set.

## Filter and sort a mailbox

Daymail opens to **All Inboxes**. Click an account name for its full inbox, or click its **Unread today** count for messages dated today that are still unread. The **Unread today** toggle above the list also works with search and risk filters. The chevron beside the account opens its folder list. Use **All risks** above the messages to choose **Safe**, **Suspicious** or **Obvious Scam** within the current mailbox. Expand **More Mailboxes** for risk views across accounts. Unassessed messages remain visible with **All risks**.

Opening a message in Daymail marks it as read once its contents appear. It stays open when it leaves **Unread today**. To keep it for later, choose **Message Actions → Mark as Unread**. If you’re offline, Daymail saves the change and retries it during sync.

**Newest first** is the default. Choose **Oldest first** to work through a backlog, or **Important first** to bring completed, safe mail marked for attention to the top. Each priority group shows the newest mail first. In date order, Today and Yesterday have their own headings. Warning rows show the full sender domain beneath the subject so you can check who sent the message before opening it.

If a connected mailbox search finds messages whose headers are still missing, Daymail tells you that the list is partial. Choose **All risks** and **Load More Messages** to fetch another batch.

## Read a conversation

Open a mailbox row to see its sent and received messages together. The newest email is at the top of the conversation. Scroll down for earlier emails. Daymail opens at the newest message matching your current folder, filter or search.

Right-click a mailbox row and choose **Copy as AI Context**, or use **Message Actions → Copy as AI Context** on a specific email in the reader. The Markdown includes the full message, visible addresses, attachment details, Daymail’s assessment and a conversation timeline with saved summaries. Copying sends nothing to an AI service. Check the unredacted text, including quoted history, for private details before pasting it into an assistant.

When a reply quotes earlier mail, Daymail folds recognizable quoted history so you can scroll straight to the next message. Choose **Show quoted history** on a reply to read its full body. The oldest message in the conversation is shown in full.

Under **Conversation**, each numbered entry shows who wrote the email and a one- or two-sentence AI summary of what they said. For example, a recruiter’s invitation might read “Asked whether Thursday morning works for an interview and requested a portfolio.” Click the entry to read the email. Message 1 is the newest. Click the **Conversation** heading to fold the list and reach the sender’s profile. The list starts with up to five messages around the email you opened. Its rows stay in place as you scroll. The position indicator tracks the email you’re reading, even beyond those five. Choose **Expand to see more** for additional rows, or use the arrow keys to move through the numbered list. In a narrow window, open **Details** for the same list and contact history.

Daymail prepares these summaries in the background as incoming email and confirmed Sent copies sync. For an email with no replies, look under **Email summary** in the sidebar. Install the local model in **Settings → Intelligence** to start generating recaps. Daymail uses it first in every account mode. In **Local + OpenAI API** or **Local + Codex CLI** mode, an uncertain result can go to that provider after local redaction. The sidebar shows whether a recap is pending or unavailable. Saved summaries are available offline.

To read a thread’s missing summaries sooner, click the icon at the upper right of **Conversation** or **Email summary**. In a narrow window, the icon sits beside **Details**, where you can follow a priority request even with the panel closed. For example, **2 of 6 ready · Up next** means two emails already have summaries and this thread’s next summary is first in the priority queue. **3 ahead** means three priority summaries are ahead of it. **Summarizing…** means Daymail is working on this thread. A checkmark appears when all its summaries are ready. You can open another conversation while you wait.

Blue outgoing arrows mark **Sent** and purple incoming arrows mark **Received**. Each message has its own reply controls, safety verdict and attachments. Other messages in the conversation keep their read status. Daymail matches reply headers within each account and counts a message copied to multiple folders once. Emails that only share a subject stay separate.

## Open a sender’s profile

The reader shows the correspondent alongside the message. In a draft, enter a recipient to see their profile. For a person, **Last time you spoke** shows the latest available exchange with the contact selected for the email you opened. Scrolling through the thread keeps that history in place. If the email has several correspondents, use the contact picker to switch profiles. Open **Earlier interactions** in the reader to see up to two older notes, including exchanges on other subjects in the same account. Choose **Expand to see more** for older notes or **View message** to read the source. Daymail prepares these notes on this Mac as incoming mail and confirmed Sent copies sync.

To see details you saved for a correspondent, click **Use Contacts** in the sidebar and grant Daymail access when macOS asks. Daymail looks up their exact email address in Contacts on this Mac. A matching card can show their name, job title and organization under **From Contacts**. Those details appear only in the profile.

For newsletters and automated company mail, Profile shows a dated snapshot of distinct received messages in synced mail. Counts refresh daily while Daymail is running and catch up when it next runs. **Sender domain authenticated** means the account’s trusted receiving service reported a DMARC pass for the opened email’s From domain.

## Read formatted mail

HTML messages open in **Original**, which keeps the sender’s layout, colors, buttons, and images. Choose **Reader** for Daymail’s typography and a layout that reflows in a narrow pane. Daymail remembers your last choice of Original or Reader across launches. **Plain Text** applies to the message you’re reading.

Images included in the email appear offline. If the sender hosts images on a website, click **Show Images** to load them for the open message. This can tell the sender you opened their email.

Click a web link or linked image to open it in your default browser. In mail marked **Suspicious**, **Suspected spam**, or **Obvious scam**, Daymail shows the destination for confirmation first. An email-address link opens an editable draft in the message’s account.

## Read a triage warning

The sidebar offers four views across accounts and folders. **All Mail** includes every indexed message. **Safe** shows messages whose completed assessment found no warning signs. **Suspicious** includes suspected spam and sender mismatches. **Obvious Scam** shows messages with corroborating evidence of fraud. Mail still awaiting assessment stays visible in All Mail.

**Review** is for messages with a warning or an unresolved assessment. When the local model finds a routine message ordinary and the only open question is where to file it, Daymail marks it **Looks safe** and leaves it in its folder. This also applies to previously assessed mail.

Each message row has a slim colored edge and a symbol beside the sender. A green shield means Looks safe, an amber triangle means Suspicious or Suspected spam, and a red octagon means Obvious scam. A neutral question mark marks mail awaiting analysis or review. Hover over the symbol for its meaning, or use VoiceOver. Open the message to see the verdict in plain text and the reason for a warning.

For example, a message claiming to be Hermes Germany from an unrelated domain earns an amber warning. A request to reschedule delivery through a shortened link can raise it to red. The sender check uses the claimed identity and the actual From domain. A Japanese address alone is neutral. [Hermes Germany’s security guidance](https://business.myhermes.de/sicherheit/)

A message posing as Spotify from an unrelated sender domain and asking you to update your payment details is marked **Obvious Scam**. Daymail checks the request locally, including in previously classified mail. [Spotify’s guidance on suspicious email](https://support.spotify.com/us/article/spotify-email-legit/)

A loyalty club using an unrelated sender domain can trigger **Suspicious** if the mailbox name is mostly digits or the email has a web link alongside dummy unsubscribe and legal or privacy controls. A request to take a survey for a reward can raise the warning to **Obvious Scam** when the web links also use unrelated domains. Daymail checks the HTML without opening the links. A familiar form host cannot verify the sender.

Daymail checks cached sender and link evidence locally, even before a model is installed. Header-only mail may need its body to arrive before enough evidence is available.

For English and German mail, the triage prompt asks what the sender wants you to do and what evidence supports the request. A vendor asking for a new bank account can warrant review even in a familiar thread with passing authentication. The model should explain the change and identify anything that needs independent confirmation. All three modes use the same criteria. Remote assessments use the locally redacted evidence.

## Keep a company's promotions out of the inbox

Open a newsletter and click **Unsubscribe**. Daymail immediately filters mail from the sender’s domain across your accounts. For a known shared mail provider it filters the individual address. The unsubscribe itself uses the account that received the newsletter. In the downloadable app, website preference pages use a separately installed Google Chrome. Email and one-click unsubscribe work without Chrome.

Daymail sends the list’s unsubscribe email, submits a verified one-click request, or opens the publisher’s preference center in a private Playwright browser. Website steps use your signed-in Codex CLI, including on Local Only accounts. The CLI receives control types and identifiers. The browser keeps the actual links, form values and receiving address on your Mac and submits them to the publisher when needed. Daymail selects all clearly labeled marketing options for removal and preserves receipts and account notices.

Open **Annoyance List → Manage Senders…** to see progress. **Unsubscribe requested** means the request was submitted. **Unsubscribed** means Daymail found a publisher confirmation or verified the saved preferences. If the site requires a login or CAPTCHA, choose **Finish in browser** when convenient. If the browser fails to open, choose **Check browser setup…** beside the request. Removing a local rule restores normal inbox routing. Resubscribing is a separate action with the publisher.

Open a message and choose **Add to Annoyance List…**. Choose the sender address to match just that mailbox, or **Company domain** to include other addresses at that domain and its subdomains. For example, enter `shop.example` to cover both `offers.shop.example` and `orders.shop.example`. The rule applies to incoming mail across your Daymail accounts, including messages already in your inbox.

Matching mail waits in **Annoyance List**. A completed, safe assessment returns high-priority messages to the inbox with the **Important** Smart Tag. Normal-priority messages can also get through when they require action or are recognized as a receipt, order or delivery. Promotions, uncertain messages and mail still waiting for analysis stay available in the separate mailbox. Open **Annoyance List → Manage Senders…** to edit the list. Removing the last matching rule restores the usual inbox view. Sorting happens on this Mac and leaves the provider's folders intact.

## Find older mail with Smart Tags

Choose **Newsletter**, **Important**, **Shopping** or **Delivery** under **Smart Tags** in the sidebar. The views collect assessed mail across your accounts and folders. Each message row shows its tags below the safety icon. A shipping confirmation can show both the Shopping bag and the Delivery parcel. Hover over a symbol to see its name, or open the message to read its tags. Newsletters need evidence of a publication, and Important reflects the assessment’s high-priority rating. Tags are local and leave the message in its folder.

With the model installed, Daymail gives new mail and explicit retries priority and works through older mail when the Mac has capacity. It fetches missing historical bodies from eligible folders, including mail older than 90 days. Sent, draft, outbox, deleted and junk folders are excluded. Archive work uses the account’s selected AI mode. API requests count toward the monthly API budget and Codex requests consume the signed-in account’s allowance.

**Settings → Intelligence** shows the current prompt version and archive status. In a message, choose **Show details** to see which version assessed it. Hover over the short version to see the full fingerprint. A prompt change queues older assessments for another pass, including mail assessed before version tracking. Daymail keeps the previous verdict while waiting and preserves your corrections.

## Share new mail with an assistant

The optional local bridge is off by default. **Settings → Assistant Access** controls each account separately. An approved client can read short, fixed summaries of eligible new arrivals and their request status. Even these details can leave the Mac. A selected brief and a draft proposal each require separate, temporary access. Saving a proposal keeps it in Daymail’s Assistant Access settings on this Mac.

The [local adapter guide](scripts/assistant-access/README.md) covers the stdio tools, the one-shot dry run, revocation and synthetic tests. The bridge requires Daymail to be open. It installs no ChatGPT connection, background task or notification channel.

## Development

To build from source, open `Daymail.xcodeproj`, select **Daymail** and **My Mac**, and run it. From Terminal, `scripts/build.sh` creates `build/Build/Products/Release/Daymail.app`. This checkout was built using Xcode 27.2, Swift 6.4, and Xcode’s Metal compiler component.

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
