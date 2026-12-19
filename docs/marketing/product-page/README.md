# Daymail product-page assets

The eight transparent compositions use native Daymail controls and fictional mail. Each one brings a detail forward, such as a prior agreement or a warning. Use the WebPs at the current image paths and keep the PNGs for editing. All eight fit the existing page dimensions.

The [individual cutouts](pieces/) let you position the parts independently. Each has a PNG and a lossless WebP at its original capture size, level and free of surrounding artwork. For example, layer [Rowan’s request](pieces/reply-request.webp) between the [first suggestion](pieces/reply-suggestion.webp) and the [revision](pieces/reply-revision.webp). Keep each image upright when swapping sides so the text reads correctly.

Place the artwork directly over the page background. The files include soft shadows and transparent gaps between the controls. The page can use a full-width hero, alternate the seven stories beside their copy and offer a full-size view on phones.

## Product images

| Placement and suggested heading | Image files | Pixels | Suggested alt text | Earlier gallery artwork |
| --- | --- | --- | --- | --- |
| Full-width hero · All your inboxes in one window | [WebP](daymail-workspace.webp) · [PNG](daymail-workspace.png) | 1428 × 850 | Iris’s email about Friday’s press slot sits between the inbox and two conversation summaries. A note in front recalls her choice of an uncoated moss-green cover. | New overview, complements the feature posters |
| Right · See why a message looks suspicious | [WebP](daymail-triage.webp) · [PNG](daymail-triage.png) | 1218 × 668 | Daymail flags “Reschedule your delivery” as an obvious scam and points to an unrelated sender domain and a shortened redelivery link. | Updates `daymail-triage.webp` |
| Left · Pick up where the thread left off | [WebP](daymail-conversation.webp) · [PNG](daymail-conversation.png) | 846 × 942 | Three numbered summaries highlight Rowan’s promise to deliver the proofs by Thursday noon between Iris’s two messages about Friday’s press run. | Updates `daymail-conversation.webp` and the thread portion of `daymail-sidebar.webp` |
| Right · Remember what you agreed last time | [WebP](daymail-contact.webp) · [PNG](daymail-contact.png) | 862 × 878 | Iris’s history links to the emails about the uncoated moss-green cover, the six-page PDF and Rowan’s Thursday deadline. | Updates `daymail-contact.webp` and the contact portion of `daymail-sidebar.webp` |
| Left · Bring earlier decisions into your reply | [WebP](daymail-reply.webp) · [PNG](daymail-reply.png) | 752 × 910 | Rowan asks for two sentences leading with the deadline. The revised suggestion keeps Iris’s paper and PDF choices, with Insert Reply ready below. | Updates `daymail-reply.webp` |
| Right · Read a notification without leaving your work | [WebP](daymail-notification.webp) · [PNG](daymail-notification.png) | 1100 × 744 | The floating Daymail Preview window shows Iris’s “Your press proof is ready” email, its Looks safe rating and the See in Daymail button. | Updates `daymail-notification.webp` |
| Left · Keep a repeat sender out of the way | [WebP](daymail-annoyance.webp) · [PNG](daymail-annoyance.png) | 1234 × 1068 | The Annoyance List includes a domain rule for catalog.example. Its “Weekend offers” email is marked as held. | Updates `daymail-annoyance.webp` |
| Right · See where an unsubscribe request stands | [WebP](daymail-unsubscribe.webp) · [PNG](daymail-unsubscribe.png) | 1060 × 670 | Studio Dispatch has an Unsubscribe button. Daymail shows that the request is waiting for confirmation from the publisher. | Updates `daymail-unsubscribe.webp` |

The reply example draws its PDF and cover details from earlier mail with Iris. The notification image shows the small macOS panel that opens when someone clicks a Daymail mail notification. **See in Daymail** takes them to the message in the main window.

## Mark and macOS icon

| File | Size | Placement and alt text |
| --- | --- | --- |
| [Daymail mark](brand/daymail-mark.svg) | Vector, 160 × 128 viewBox | Place beside the live Daymail name. Use empty alt text beside the name, or “Daymail” for a standalone link. |
| [Web icon](brand/daymail-icon-256.webp) | 256 × 256 | Use the mint envelope and rising sun beside the download. Use “Daymail” if the icon is the link’s only content. |
| [Icon artwork](brand/daymail-icon-1024.png) | 1024 × 1024 | Transparent master for large placements. Suggested alt text is “A cream sun rises behind a folded mint envelope.” |
| [macOS icon](brand/Daymail.icns) | 16, 32, 128, 256 and 512 pt at 1× and 2× | Daymail and its notification service bundle this file. Keep it in the source snapshot even when exporting only part of the gallery. |

These brand files complement the envelope used in the original campaign. The native screens use the December 14, 2026 development checkout and the campaign’s fictional print job. Rebuild instructions are in `scripts/marketing/README.md` in the Daymail repository.
