# Local copy: why media is not downloaded / not stored (2026-12-08)

Read-only audit of the path policy -> capture -> backfill -> download -> pool -> ledger/UI. Nothing was built or run.
Paths are under `submodules/TelegramCore/Sources/State/` unless stated. Symptom: a private chat with ~350k messages,
status "Complete", copy holds ~3.4 MB of media; "Restart History Download" changes nothing; same in other chats.

## 0. The pipeline as it actually runs

1. Every store hook (`softgramChatLocalCopyCapture`, Capture.swift:191) runs C1 `captureOne` INSIDE the transaction that
   stores the message: history fills (`historyFillStore`, Holes.swift:802, used by both the old path, Holes.swift:1584, and the
   Lean core, SyncCoreHistoryExecutors.swift:453), replay of new messages (StateReplay+Messages.swift:135/397, +Finalize:374),
   validation (HistoryViewStateValidation.swift:1012/1252/1445), sent messages (ApplyUpdateMessage.swift:477/733), deferred ids,
   secret outgoing.
2. `captureOne` (Capture.swift:57-110) writes the record and calls `SoftgramChatLocalCopyMedia.schedule` for attachments the
   policy saves. `schedule` NEVER downloads: it only hard-links a resource that is ALREADY complete in the MediaBox cache
   (`openCompleteResourceForShadow`, Media.swift:85-88); otherwise the attachment becomes `unavailable` (Media.swift:86, 195-196).
3. The backfill runner (Backfill.swift:406-685) is the ONLY code that downloads (`downloadAttachment`, Backfill.swift:961-989), and
   only for messages that have NO record yet (Backfill.swift:544).
4. Nothing ever turns `unavailable` / `pending` / `skipped*` back into a download (section 1, cause 2).

## 1. Causes, ranked

### C1. History fills capture BEFORE the backfill can download; the backfill then skips those messages  [CRITICAL, confidence high]
- Mechanism: the walk reads Postbox first; for history not stored locally (almost all of a 350k chat) `readLocal` returns
  `.hole` (Backfill.swift:902-904) and `fetchPage` calls `fillHole` (Backfill.swift:934). The fill stores the page and, in the same
  transaction, captures it (Holes.swift:801-802): records are created, every not-cached attachment is recorded `unavailable`.
  `fetchPage` then re-reads (Backfill.swift:941) and `plan` skips every message that already has a record
  (`readRecord(...) == nil` guard, Backfill.swift:544) -> no download is planned for any message the walk itself fetched.
  The same happens for every page the user scrolls to or the chat-list preload fills while the copy is ON.
- Downloads happen only for messages that were already stored in Postbox and never captured (stored before the copy was turned
  on and not refilled since): a small fraction.
- Why confident: both fill paths route through `historyFillStore`; the guard is unconditional. The C2 contract tests seed
  messages directly into Postbox (contract §"Testing", `makeFile(bytes: nil)` + `onDownload`), never through a real fill, so this
  never showed up in tests. This independently confirms finding F4 of the loading-performance audit.
- Confirm on device: open the copy viewer on older history: attachments show "not downloaded yet (it was not in the cache
  when saved)" (`SoftgramChatLocalCopyViewer.swift:80-81`); the panel's per-kind byte rows stay near 0 while the walk advances.

### C2. No retry exists in production; "Restart History Download" re-walks text only  [CRITICAL, confidence high]
- `retryChatLocalCopyAttachments` (TelegramEngineMessages.swift:417 -> Store.swift:413 -> `retryAttachments`, Capture.swift:143)
  has NO UI caller (grep: only the engine accessor). Internal callers are limited to step E/F delete flows
  (SoftgramDeleteForCompanion.swift:726, SoftgramDeleteChatForCompanion.swift:498) and secret-chat deletion
  (SoftgramSecretChatCopyPreservation.swift:34); even those only COPY FROM CACHE, they do not download.
- Restart (`SoftgramChatLocalCopyBackfillStore.restart`, Backfill.swift:245-266, button at
  SettingsUI/Sources/SoftgramChatLocalCopySettingsController.swift:508): for `complete` it clears the cursor and walks again from
  the top. All messages are now stored and all have records -> `plan` plans no download (Backfill.swift:544), `capture` hits the
  existing record and only runs `refreshEdited` (Capture.swift:67-70), which never touches attachment states. 3500 local pages
  later the walk is `complete` again. Exactly the reported "changes nothing".
- A second capture of a known message never re-schedules its attachments (Capture.swift:67-70), so even media the user later
  views (and the app caches) is never picked up.
- Confirm: press Restart, watch `pagesFetched` rise and phase return to Complete with the kind rows unchanged.

### C3. Live capture of new messages copies only what is already in the cache  [CRITICAL for new media, confidence high]
- New incoming messages are captured at store time (StateReplay+Messages.swift:135). Auto-download starts only after the message is
  shown/stored, so photos, voice, round videos and videos are not complete at that moment -> `unavailable` (Media.swift:85-88).
  There is no hook on "resource became complete" and no enqueue for later. Videos that autoplay are cached only partially
  (range fetch) and stay incomplete even after viewing.
- Outgoing media is usually fine (ApplyUpdateMessage copies the uploaded data to the cloud resource id on the data queue before
  the capture's `schedule` hop), confidence medium.
- Confirm: receive a photo in a copied chat, view it, open the copy viewer: the new photo shows "not downloaded yet".

### C4. "Complete" ignores attachments  [HIGH, confidence high]
- Phase `complete` is set when a page proves the beginning and no Cloud hole remains (Backfill.swift:648-666). Attachment states are
  never consulted; the panel maps it straight to "Complete" (SoftgramChatLocalCopyPanel.swift:140-141). `messagesCaptured`
  (Backfill.swift:640) also under-reports because the fill already captured the page (`after - before == 0`).

### C5. The download step itself, for the few messages that reach it  [HIGH, confidence high]
- 180 s TOTAL timeout per attachment (Backfill.swift:857, 988), not an inactivity timeout: any video above roughly
  (link speed x 180 s) never completes (500 MB needs ~22 Mbit/s sustained). On timeout the fetch is disposed (partial data stays in the
  MediaBox partial file), C1 records `unavailable`, never retried (C2).
- Strictly sequential (Backfill.swift:600-613), one runner per peer, foreground only (no `beginBackgroundTask` / BGProcessingTask):
  backgrounding the app stops a download mid-file.
- `fetchedMediaResource` with `.message(MessageReference(message))` (Backfill.swift:974-975) is correct: file-reference
  revalidation for old messages runs inside the fetch (`messages.getMessages` refresh). A definite error (message gone on the
  server) is reported as `false` -> `unavailable`, indistinguishable from a timeout. `completedResourcePath` vs
  `openCompleteResourceForShadow` check the same `storePathsForId(id).complete` path (Postbox MediaBox.swift:642-652, 1034-1040):
  consistent.
- Downloads of a page all complete before the page's capture (Backfill.swift:603); with a MediaBox cache-size limit, early files of
  a video-heavy page can be purged before C1 hard-links them -> `unavailable` (confidence low-medium).

### C6. Default kinds: stickers and GIFs OFF; silent videos are GIFs  [MEDIUM-HIGH, confidence high]
- `SoftgramChatLocalCopyPolicy.init` default `saveStickersAndGifs: false` (Policy.swift:129); `defaultValue` and absent fields decode
  to it (Policy.swift:142-163); the panel builds a new copy from the stored-or-default policy (`apply(.mode)`, Panel.swift:222-226).
  The user wants every kind ON.
- `classify` (Policy.swift:34-52) checks `isSticker || isAnimated` BEFORE `isVideo`. `isAnimated` = file has `.Animated`
  (SyncCore_TelegramMediaFile.swift:1074): Telegram sends muted videos as animations, so every muted video lands in the GIF kind and
  is skipped by default.
- A policy saved by an earlier build wrote all toggles explicitly (encode, Policy.swift:171-184) -> `saveStickersAndGifs=false` is
  persisted; changing the default does not change it. If the planned wipe keeps the `shadow.copy.v1.policy.*` keys, existing copies
  keep GIFs off. `skippedKindDisabled` is recorded per attachment and turning the toggle on later re-decides nothing (`setPolicy`,
  Policy.swift:415-426, does not call `retryAttachments`).

### C7. Media types never considered  [MEDIUM (volume low), confidence high]
- `classify` returns nil for `TelegramMediaWebpage` (link-preview photo/video/file), paid media, stories, games/invoices; capture
  skips them without even an attachment entry (Capture.swift:81, Backfill.swift:550), so they are neither downloaded nor reported.
- Photos save only the largest representation (`softgramArchivePrimaryResource`, SoftgramArchiveWebpage.swift:3-13); videos only
  `file.resource` (the original), never the `alternativeRepresentations` (HLS / quality variants) the player actually fetched, so a
  watched video is often still "not cached" for the copy (confidence medium).
- An edit that replaces media: `refreshEdited` returns early (Capture.swift:119-121); the new media is never saved (low).
- `expectedSize != contentSize` -> `unavailable` (Media.swift:90-93; size -1 on conflicting declared sizes is mapped to nil) (low).

### C8. Low-space handling  [MEDIUM, confidence medium]
- Free space is `systemFreeSize` (Store.swift:372-378), which on iOS excludes purgeable space and under-reports; the walk pauses with
  `free < 2 x expected + 64 MiB` (Backfill.swift:575-585: the "2x" assumes a copy, but the save is a hard link, i.e. ~0 extra bytes
  unless encryption re-encodes). The pause also stops the TEXT walk, and resumes only on an external trigger
  (Backfill.swift:802-803). `skippedLowSpace` attachments are terminal (no retry, C2).

### C9. Attachments stuck `pending` after process death  [MEDIUM, confidence high]
- `pendingAttemptId` is in-memory (`inFlight`, Media.swift:29); a kill between `schedule` and `finish` leaves the record `pending`
  forever ("still being saved"). Only `retryAttachments` would clear it (no caller, C2).

### C10. Secret chats  [MEDIUM, confidence high]
- The backfill marks a secret chat complete at once (Backfill.swift:432-444) and `sweepLocalHistory` only captures (copy-from-cache);
  secret media is never downloaded by the copy. Re-tries happen only on deletion (`preserve`, SoftgramSecretChatCopyPreservation.swift:22-36),
  which again only copies what the chat happened to download.

### C11. The pool save path (step L)  [no media-loss defect found, confidence medium-high]
- `place` -> `linkBlob` -> `finish` binds `saved`, `addRef`, `adjustPeer` and the ledger in one transaction (Media.swift:101-145,
  168-194; SoftgramMediaPool.swift:169-197). `.failed` falls back to a legacy per-message copy (Media.swift:127-140); `.lowSpace`
  records `skippedLowSpace` (terminal, C8). Holds protect blobs from `reconcile`/`collect` until after the binding commit
  (SoftgramMediaPool.swift:119-136, 289-304, 517-527). Over-limit and superseded results unlink correctly.
- Cost only: `reconcile` scans every record of every copy in ONE transaction, once per process (SoftgramMediaPool.swift:439-450, 552);
  at 350k records that blocks the Postbox queue for seconds. Per-message double F_FULLFSYNC (Media.swift:143-144).

### C12. What "3.4 MB" is  [confidence medium-high]
- All UI sizes come from the per-peer ledger (`SoftgramChatLocalCopyPanel.viewData`, Panel.swift:178-190; settings rows
  SoftgramChatLocalCopySettingsController.swift:420-426; overview SoftgramChatLocalCopyOverview.swift:122-134). Attachment bytes are
  added ONLY in `finish` on `.saved` (Media.swift:193); text bytes per record (Capture.swift:103). For 350k records text alone is tens
  of MB, so "3.4 MB of media" is the sum of the per-kind rows: exactly the attachments that happened to be in the cache at capture
  (stickers excluded by default). No path stores copy media without counting it; bytes kept elsewhere are separate stores, not this
  ledger: the general deleted-message archive and stage-4 / delete-for-companion snapshots (also in the pool, counted in pool stats,
  not in the chat's ledger), and viewer restores into the MediaBox cache. Pool dedupe does not reduce the ledger (logical bytes).
- Confirm: compare the panel's per-kind rows with pool per-peer stats (`SoftgramMediaPool.peerStats`); they should match for pooled
  attachments.

### Not causes (checked)
- Policy decode of older payloads: tolerant, `backfillsHistory` ignored (Policy.swift:151-168); `enabled` copies are full.
- Albums: every message of a group is its own record and own attachments; no album-specific loss.
- File reference expiry: handled by the fetch's revalidation via the message reference (C5).
- Size limit: none set by default (`.none`); a `.bytes` limit would pause the whole walk (Backfill.swift:460-466, 567-574), not the case here.
- Protected content (`isProtected`, Capture.swift:43-51): would skip text too; 350k messages saved rules it out.

## 2. Fix design (for the per-day storage rewrite; wipe instead of repair)

Existing copies are wiped by the next build, so no repair pass is needed. Wipe must include the policy keys too (or rewrite every
policy with all kinds ON), otherwise C6 survives.

### 2.1 Principle: record capture and media acquisition are separate
- Capture (all hooks, unchanged call sites) writes the message into its day part and registers each attachment in a per-attachment
  state store with state `wanted`, never `unavailable`. It does no file work inside the store transaction except enqueueing.
- One per-account media worker owns every byte: if the resource is complete in the cache it hard-links it, otherwise it downloads it,
  then links into the pool and binds. Capture from a fill, a live update, a backfill page, a secret chat or a delete flow all feed the
  same queue, so C1, C3, C9 and C10 disappear by construction and the backfill runner no longer has a download step (it only walks text).

### 2.2 Per-attachment state (separate small keys, not inside the day part)
Key `shadow.copy.v2.att.<peer>.<ns>.<id>.<idx>` (or a per-peer ordered index keyed by state+priority) holding:
`state` (wanted | downloading | linking | saved | waitingSpace | failedTransient | goneOnServer | skippedKind | skippedDate |
skippedSize), `kind`, `resourceId`, `expectedSize`, `bytesDone`, `attempts`, `retryAt`, `lastError`, `poolHash`, `attemptId`.
Rationale: a state change must not rewrite a 96 KB day part; the worker must find "next wanted" without scanning records.
The day part keeps only the descriptor and, once saved, `poolHash/length` (written in the bind transaction).
- On launch: every `downloading/linking` becomes `wanted` (fixes C9).
- `setPolicy`: re-evaluates `skipped*` against the new policy and enqueues (no hidden retry button needed); turning a kind off does
  not delete saved bytes.
- Per-peer counters key (total, saved, wanted, failed, gone, skipped; bytes saved / expected), updated in the same transactions.

### 2.3 Worker requirements
- Bounded concurrency: e.g. 3 downloads per account, at most 1 file > 50 MB at a time, cap on bytes in flight; one Postbox bind
  transaction per batch (coalesce `finish` every ~200 ms), F_FULLFSYNC of directories once per batch.
- Backpressure: the queue is persistent (keys), so the text walk is never blocked by media; the worker pulls N items at a time.
  Order: newest first per chat, live messages ahead of backfill, secret chats ahead (self-destruct).
- Fetch: `fetchedMediaResource` with a message reference (`MessageReference` from the stored message, or from peer+id when the message
  is no longer in Postbox; revalidation does the rest). Reuse running MediaBox fetch contexts (auto-download of the same resource
  shares it). Inactivity timeout (no new bytes for 60 s) instead of a total timeout; MediaBox keeps partial ranges, so a retry resumes.
- Retry with backoff that never gives up: 30 s, 1 min, 2 min ... capped at 1 h, plus immediate retry on network-up / app-active.
  Only a definite server answer (message deleted, MEDIA_EMPTY after revalidation) moves to `goneOnServer`, still retried rarely
  (e.g. daily) and on Restart. Flood waits honour the server's seconds.
- Space: `volumeAvailableCapacityForImportantUsageKey`; reserve check per NEW pool bytes (hard link costs nothing); low space moves
  attachments to `waitingSpace` and pauses downloads only (text walk continues); re-check every 60 s and on app active.
- Background: `beginBackgroundTask` around each active download/bind; optional BGProcessingTask to continue on charger/Wi-Fi.
- Keep the resource alive between completion and link (`mediaBox.keepResource` or link immediately on completion inside the worker),
  so cache cleanup cannot purge it first.

### 2.4 Coverage
- Default policy: every kind ON (`saveStickersAndGifs: true`).
- `classify`: put `isVideo && isAnimated` (muted videos) under video, or split GIF from sticker; classify web-page media by its
  content (photo/video/file), paid media by its extended media, stories when the media is present.
- Optionally save the alternative video representation the player cached when the original is not wanted (decision for the owner).
- Edit with new media: register the new attachments (the old version stays in revisions).

### 2.5 Completion and UI
- Phase shown = text walk state + media state: "Messages: complete. Media: 1 234 of 5 678 (2.1 of 6.4 GB), 12 retrying, 3 gone on
  server". `complete` only when the walk is complete AND no attachment is wanted/downloading/failedTransient/waitingSpace.
- Restart: re-walk text only if holes remain; always re-enqueue every non-saved, non-skipped attachment and clear backoffs.
- Sizes: ledger per kind stays the logical saved bytes; show expected bytes of wanted attachments next to it.

### 2.6 Functions that change (current names)
- `SoftgramChatLocalCopyCapture.captureOne/retryAttachments` -> register attachments as `wanted`; drop the direct `schedule` call.
- `SoftgramChatLocalCopyMedia.schedule/finish` -> become the worker's link+bind stage (batched), fed by the queue.
- `SoftgramChatLocalCopyBackfillRunner.plan/download` and `SoftgramChatLocalCopyPostboxBackfillSource.downloadAttachment` -> removed
  from the walk; the download moves into the worker; space/limit pauses no longer stop the text walk.
- `SoftgramChatLocalCopyBackfillStore.restart` -> also re-enqueue attachments.
- `SoftgramChatLocalCopyStore.setPolicy` -> re-evaluate skipped attachments.
- `SoftgramChatLocalCopyPolicy.init` default, `classify`.
- `SoftgramChatLocalCopyPanel.viewData/backfillState` -> media counters, completeness rule.
- `SoftgramSecretChatCopyPreservation.sweepLocalHistory/preserve` -> enqueue (download) instead of copy-from-cache only.
- Delete-for-companion flows (step E/F) already download before capture (SoftgramDeleteForCompanion.swift:690-726): switch them to
  "enqueue with high priority and wait for the attachment states", one code path.

### 2.7 Tests the contract must require
A real fill (not seeded messages) followed by downloads; a live incoming photo saved after it downloads; Restart re-enqueues; a
killed process leaves no `pending`; a timed-out large video resumes and completes; a kind toggled on later is fetched; Complete stays
false while any attachment is wanted.
