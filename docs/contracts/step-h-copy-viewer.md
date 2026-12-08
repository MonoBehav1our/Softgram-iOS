# Step H: read-only chat viewer of a local copy

Replaces the plain table viewer of step F4. Nothing here was seen on a screen; see "Verification status".

## Design decision

Options considered: (a) a full `ChatControllerImpl` with a read-only subject (invasive: history list node, input
panel, interface state, dozens of server-bound paths); (b) a dedicated lightweight screen with a plain `ListView`
fed with the real `ChatMessageItemImpl` items (the pattern of `ChatRecentActionsController`, the admin log, which
also shows synthetic messages, a stubbed `ChatControllerInteraction` and the chat wallpaper). (b) was chosen: the
real bubble classes render everything (entities, replies, forwards, media, stickers, albums, date headers, bubble
grouping through the list's neighbour mechanism), and nothing mutating is reachable because every mutating closure of
`ChatControllerInteraction` is a no-op and there is no input panel.

## Behaviour

- Entry: Shadow Storage tab row (live chats: sheet "Open Chat" / "View Local Copy"; chats without a live chat: direct).
  The viewer is PUSHED on the tab's `NavigationController` (back button, title = chat title).
- Content: newest messages at the bottom, chat wallpaper and theme, date headers, grouping of consecutive bubbles of
  one author, incoming/outgoing sides, text with entities, replies (saved reply preview), forwards, edited marks (via
  the saved edit attribute), albums (consecutive messages with the same grouping key, at most 10), photos, videos,
  files, voice/round video, audio, stickers and GIFs, web page previews (as saved).
- Deleted mark: a message whose id is in the stage 2 deleted archive of the peer (`deletedKey(peerId)`, which stage 4
  and step E snapshots fill) is built in the `SoftgramArchived` namespace, so the chat item draws the usual deleted mark
  (trash status, dimmed). Other messages keep their original id and show no mark. A message the copy captured but that
  was deleted without ever reaching the deleted archive is NOT marked (the copy does not record deletion).
- Attachments: a saved attachment is restored from `<mediaBox.basePath>-shadow-copy/<peer>/<ns>_<id>/att-<descriptorIndex>`
  into the media box under the stage 2 isolated resource id (`restoreResourceFromShadow`; copies once, existing files
  are kept) and shown by the normal media nodes. Tapping a photo/video/file opens the standard gallery
  (`openChatMessage`, standalone message). Any attachment that is not `saved`, or whose file is missing or fails to
  restore, is removed from the message and an italic line is put in front of the text, e.g. "Photo: not available in
  this copy", "Video: not kept (size limit)", "File: still being saved", "Sticker or GIF: not kept (this type was
  turned off)". A message with no text and nothing else gets "Content that is not saved in this copy" (service
  messages, polls, locations and other content the copy does not describe).
- Empty copy: list hidden, centred "No messages saved" / "This local copy has no saved messages yet."
- Bottom bar (no input panel): "Read-only local copy of <name>" and, when a live chat exists, an "Open Chat" button.
- Live: re-reads when the copy's meta key or the peer's deleted archive changes, and when the theme changes.
- Paging: window of the newest 100 messages; scrolling within 8 entries of the oldest loaded one widens the window by
  100 (the signal is resubscribed with the larger limit). There is no cap: the limit grows until the whole copy is
  loaded; each update re-reads the window's records, so very long scrolls (many thousands of messages) cost more per
  update. No search or jump-to-date.

## Public signatures

```swift
// TelegramCore, State/SoftgramChatLocalCopyViewer.swift
public final class SoftgramChatLocalCopyViewerMessage { let message: Message; let copy: SoftgramChatLocalCopyMessage; let isDeleted: Bool }
public final class SoftgramChatLocalCopyViewerWindow { let totalCount: Int; let messages: [SoftgramChatLocalCopyViewerMessage]; var hasOlder: Bool }
extension TelegramEngine.Messages { func chatLocalCopyViewerWindow(peerId: PeerId, limit: Int) -> Signal<SoftgramChatLocalCopyViewerWindow, NoError> }
// AccountContext: SharedAccountContext
func makeSoftgramLocalCopyViewerController(context: AccountContext, peerId: EnginePeer.Id, title: String, openLiveChat: (() -> Void)?) -> ViewController
// SettingsUI
public func presentShadowStorageCopyViewer(context:peerId:title:navigationController: NavigationController, openLiveChat:)
// TelegramUI/Sources/SoftgramLocalCopyViewerController.swift
public final class SoftgramLocalCopyViewerController: ViewController
```

`chatLocalCopyViewerWindow`: `limit` is clamped to at least 1; returns the newest `limit` copied messages oldest first
(order (timestamp, namespace, id) of the copy index), `totalCount` = whole copy count; emits on every change of the
peer's copy meta record and deleted archive record; file restoring runs on `SoftgramShadowMedia.restoreQueue`. Peers
for the synthetic messages come from Postbox (chat peer, secret chat's regular user, authors) plus the peers stored
in the archived metadata. Nothing is written to Postbox or deleted; nothing is sent.
Removed with this step: `SoftgramShadowCopyViewerStrings` and the table viewer class (they had no other users).

## Interaction (stubbed)

Taps on media, links (resolved, external URLs only; peers, bots, joins are ignored) work. Long press/context menu,
reactions, reply, forward, select, polls, bot buttons, peer opening, hashtags, mentions: no-ops. No copy-text or
"delete local copy of this message" menu (skipped).

## Limits and known gaps

- Web page previews keep their saved descriptor, but their images are not saved in the copy and may stay blank.
- Only the primary (largest) resource of an attachment is saved; other representations/thumbnails are missing and are
  never fetched; a video shows its inline thumbnail until played.
- Deleted-mark detection depends on the deleted archive only.
- Reply targets only appear when the capture saved them; tapping a reply does nothing.
- Secret chats and deleted chats: same path (peer id of the copy; the secret chat's user is resolved for the bubble).
- Restoring copies a saved file into the media box cache once per resource (can be large for videos); the cache may
  evict it later, it is restored again on the next load of the window.

## Verification status

Built by Bazel (see the step H report for the log); regression classes rerun. Visuals, scrolling and paging
behaviour, gallery opening, wallpaper/edge cases and every message kind were NOT looked at (no simulator interaction
was available). No new tests were written (independent agent later).

## Revision G/H2 (device report fixes)

Not built or looked at on a screen when written.

- **Order (root cause).** The viewer hosts the pi-rotated `ListViewImpl` exactly like `ChatRecentActionsController`
  (transform pi on the list, index 0 = bottom row, `mergeListsStableWithUpdatesReversed`), which requires entries in
  DESCENDING order. `makeEntries` produced ascending order (oldest first), so the oldest message sat at index 0 (bottom)
  and the newest at the top; the rotated, wrongly ordered list also made photos look upside down. `makeEntries` now
  returns the entries reversed (newest first); groups keep ascending order inside an entry. Index 0 is the newest at
  the bottom, the first window shows the newest messages, older pages load when the visible range nears the highest
  index (older), new messages appear at the bottom. Date headers and bubble grouping come from the list's neighbour
  mechanism, so they follow the corrected visual order.
- **Back navigation.** The viewer is still pushed on the root `NavigationController` like any chat. Its node had a
  transparent background (wallpaper node renders later), so during push and interactive pop the tab list showed through.
  The node now has an opaque `theme.list.plainBackgroundColor` base, clips to bounds, and keeps the bottom bar inside its
  own layout (height = 44 + `intrinsicInsets.bottom`). Best-guess diagnosis, not reproduced: nothing else differs from
  `ChatRecentActionsController`.
- **Tab title.** `ItemListController` assigns `UIViewController.title` on every state emission, and UIKit copies it into
  `tabBarItem.title`, overwriting the "Storage" set once at creation. `ShadowStorageTabItemListController` (private
  subclass in `ShadowStorageTabController.swift`) re-applies "Storage" after every `title` write. The tab bar item width
  is computed from `tabBarItem.title` only (`TabBarComponent`, `titleWidths`), so the long nav title no longer widens the
  pill. Screen title stays "Shadow Storage", VoiceOver label "Shadow Storage".
- **Edit history.** Long press on an edited message (`openMessageContextMenu`) opens an action sheet with "Edit History",
  which pushes a list screen: "Current" (the shown text) followed by saved revisions, newest first, from
  `TelegramEngine.Messages.chatLocalCopyMessageRevisions(peerId:namespace:id:)` (a tuple of date, text, entities; this
  screen uses date and text). The original copy id is used, also for messages shown as deleted.
- **Deleted mark.** Only messages whose id is in the peer's deleted archive get the trash mark. A deleted chat whose
  messages were all snapshotted into the deleted archive therefore shows it on every message.
- **Attachment placeholders.** Reasons: still being saved, type turned off, size limit, low device space, "not
  downloaded yet (it was not in the cache when saved)" for `unavailable`, "the saved file is missing" when a saved file
  cannot be restored.
