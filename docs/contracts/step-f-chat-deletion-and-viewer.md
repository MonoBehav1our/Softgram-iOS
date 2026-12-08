# Contract: step F (2026-12-07) — no global limit, storage overview, chat-level delete for companion, read-only viewer

Audience: an independent test author who must NOT read the implementation files this contract covers:
`submodules/TelegramCore/Sources/State/SoftgramChatLocalCopyOverview.swift`,
`submodules/TelegramCore/Sources/State/SoftgramDeleteChatForCompanion.swift`, the step F edits of
`State/SoftgramArchiveMaintenance.swift`, `State/ShadowDeletionTracking.swift`, `ShadowStorageSettings.swift`, and the UI files
`ChatListUI/Sources/SoftgramDeleteChatForCompanionUI.swift`, `SettingsUI/Sources/ShadowStorageController.swift`,
`SettingsUI/Sources/ShadowStorageTabController.swift`, `SettingsUI/Sources/ShadowStorageCopyViewerController.swift`.
Background: `docs/shadow-storage-local-copies-design.md` ("Deleting", "One continuous copy per peer", "Shadow Storage
tab", user decisions 1, 5, 8, 11, "Testing protocol"), `docs/shadow-storage-deleted-chat-pipeline.md` (hazards), and the
earlier contracts `step-a` (policy, ledger, store), `step-c1` (capture, records, attachment statuses, fixtures section
14), `step-c2` (backfill state and status), `step-d` (settings screen, `formatBytes`), `step-e` (the switch, message-level
flow). Module TelegramCore; `@testable import TelegramCore` reaches everything marked internal. Tests go under
`submodules/TelegramCore/Tests/StateSync/` and run in both `TelegramCoreTests` and `TelegramCoreTestsLeanSyncCore`.
UI strings are English literals and are not part of the testable contract.

## F1. No global Shadow Storage limit

User decision: there is no global limit; saved data is removed only by the user's hand; nothing is evicted
automatically. Behaviour after step F:

1. The account's archive maintenance (`managedSoftgramArchiveStorage(postbox:)`, started per account) still, on start and
   on every change of the archive index or of `ShadowStorageSettings.changes`: runs stage 4 crash recovery
   (`SoftgramDeletionJournal.recover`) and finishes journaled cleanups (`SoftgramArchiveCleanup.pending` / `finish`).
   It NEVER removes saved records or generation directories for size reasons, whatever
   `ShadowStorageSettings.limitGigabytes` says (that preference is legacy: still readable/writable, kept for downgrade,
   read by nothing that evicts or refuses).
2. `softgramEnforceArchiveLimit(transaction:mediaBox:limit:)` and `softgramOldestFirstEviction` are unchanged and still
   callable explicitly (existing tests use them directly); production code no longer calls them.
3. Stage 4 preparation (`prepareShadowDeletion`, used by message-level delete for companion) no longer refuses because
   the archive would exceed the old global limit. It still refuses for device free space (free bytes minus reserve) and
   every other existing reason.
4. Settings > Shadow Storage no longer shows a "Storage limit" row or limit picker; the manual cleanup tools (per chat
   clear, attachments only, before date, clear all, snapshot viewer, secret archive viewer) are unchanged.
5. Per-chat local copies were never counted or evicted by the old archive maintenance (collection -3 and
   `-shadow-copy/`), unchanged. A per-chat size limit (step A/C1) only stops saving further attachments; it never evicts.

Adapted existing test: `SoftgramArchiveMaintenanceTests.testManagedArchiveStartupRecoversJournalBeforeApplyingLimit` now
asserts that recovery still completes (pending cleanup empty) and the over-limit saved record and its generation
directory are KEPT (it previously asserted eviction).

Test ideas: start `managedSoftgramArchiveStorage` with `setLimitGigabytes(1)` and saved records larger than 1 GB (a
sparse file in a generation directory, as the existing test does) -> records remain; a pending cleanup reference is still
finished; stage 4 preparation with a tiny legacy limit and plenty of free space is not refused for size.

## F2. Storage overview of the per-chat local copies

### Pure aggregation (public)

```swift
public struct SoftgramChatLocalCopyOverviewInput: Equatable {
    public let peerId: PeerId; public let policy: SoftgramChatLocalCopyPolicy; public let ledger: SoftgramChatLocalCopyLedger
    public let messageCount: Int; public let hasLiveDialog: Bool
    public init(peerId:policy:ledger:messageCount:hasLiveDialog:)
}
public struct SoftgramChatLocalCopyOverviewKindBytes: Equatable { public let kind: SoftgramChatLocalCopyAttachmentKind; public let bytes: Int64; public init(kind:bytes:) }
public struct SoftgramChatLocalCopyOverviewRow: Equatable {
    public let peerId: PeerId; public let totalBytes: Int64; public let textBytes: Int64
    public let attachments: [SoftgramChatLocalCopyOverviewKindBytes]; public let messageCount: Int
    public let isRecording: Bool; public let mode: SoftgramChatLocalCopyMode; public let hasLiveDialog: Bool
    public init(peerId:totalBytes:textBytes:attachments:messageCount:isRecording:mode:hasLiveDialog:)
}
public struct SoftgramChatLocalCopyOverview: Equatable {
    public let rows: [SoftgramChatLocalCopyOverviewRow]; public let totalBytes: Int64; public let textBytes: Int64
    public let attachments: [SoftgramChatLocalCopyOverviewKindBytes]
    public init(rows:totalBytes:textBytes:attachments:)
    public static let empty: SoftgramChatLocalCopyOverview   // no rows, zeros
    public static func build(_ inputs: [SoftgramChatLocalCopyOverviewInput]) -> SoftgramChatLocalCopyOverview
}
```

`build` rules:
- Inputs are processed in order; a repeated `peerId` is ignored after its first occurrence.
- A peer is listed iff `policy.enabled` OR `ledger.totalBytes > 0` OR `max(0, messageCount) > 0`. (A disabled policy
  whose copy still holds data = a paused copy, listed; a peer that never stored anything and is disabled is dropped.)
- Row fields: `totalBytes = ledger.totalBytes`; `textBytes = ledger.textBytes`; `messageCount = max(0, messageCount)`;
  `isRecording = policy.enabled`; `mode = policy.mode`; `hasLiveDialog` copied; `attachments` = every kind with
  `ledger.bytes(for:) > 0`, sorted by bytes descending, ties in `SoftgramChatLocalCopyAttachmentKind.allCases` order
  (photo, video, file, voiceOrRoundVideo, audio, stickerOrGif, other). Kinds with 0 bytes are absent.
- Rows sorted by `totalBytes` descending, then `messageCount` descending, then `peerId` ascending (PeerId's `<`).
- Overview `totalBytes` / `textBytes` = sums over listed rows, saturating at `Int64.max`; overview `attachments` = per-kind
  sums over listed rows (saturating), same filtering (> 0) and ordering as a row's.
- Empty input (or nothing listed) -> rows `[]`, zeros, attachments `[]` (equals `.empty`).
- Ledger values come from the step A ledger API (`adjust(textBytes:)`, `adjust(kind:bytes:)`; its own saturation and
  non-negativity rules apply). Build ledgers with those methods.

### Transaction reader and live accessor

```swift
extension SoftgramChatLocalCopyOverview { static func inputs(transaction: Transaction) -> [SoftgramChatLocalCopyOverviewInput] }  // internal
func _internal_chatLocalCopyOverview(postbox: Postbox) -> Signal<SoftgramChatLocalCopyOverview, NoError>                          // internal
public extension TelegramEngine.Messages { func chatLocalCopyOverview() -> Signal<SoftgramChatLocalCopyOverview, NoError> }
```
- `inputs`: one input per peer of the copy catalog (`SoftgramChatLocalCopyStore.peerIdsWithCopy`, ascending), with
  `policy`/`ledger` from the store (absent = default disabled policy / empty ledger), `messageCount` =
  `SoftgramChatLocalCopyStore.messageCount`, `hasLiveDialog = transaction.getPeerChatListIndex(peerId) != nil`.
- `_internal_chatLocalCopyOverview`: emits `build(inputs)` at once and again whenever the catalog, or any catalog peer's
  policy, ledger, copy meta (`shadow.copy.v1.meta.<peer>`, bumped by every record write) or chat-list index changes;
  `distinctUntilChanged`; never completes. Read only: writes nothing.

Storage keys used (all existing, collection -3): `shadow.copy.v1.catalog`, `.policy.<peer>`, `.ledger.<peer>`,
`.meta.<peer>`. Nothing new is persisted by F2.

UI (not unit-testable): Settings > Shadow Storage = section "Automatic Saving" (two switches: Deleted Messages, Edit
History; the two unavailable placeholder switches "Deleted Chats"/"Secret Chats" are no longer shown, their stored
preferences untouched), section "Local Copies" (total of all copies, one row per overview row in overview order: peer
name, `formatBytes(totalBytes)`, a detail line "Text and Details <bytes>, <Kind> <bytes>, …" plus "recording off" for
a paused copy; tapping opens the chat's step D settings screen), then the old archive sections and manual cleanup.
The Shadow Storage tab lists the overview rows plus deleted-chat snapshot peers, sorted by size; a row without a
live dialog (or with a snapshot) is marked "Deleted".

## F3. Chat-level "Delete for companion"

### Purpose and user-visible behaviour

The Telegram API has no "delete only for the other side". For a whole chat, "Delete for companion" = make sure the
chat's FULL history is in its local copy (by the chat's copy settings), then send the ordinary "delete chat for
everyone". After it the chat leaves the chat list and exists only in the Shadow Storage tab.

- The three official actions stay as they are: "Delete for me" (`removePeerChat`, `.forLocalPeer`: the chat leaves the
  chat list; if a copy exists it stays and the tab lists the chat as deleted) and "Delete for everyone" (official
  revoke; the copy, if any, is kept). **A chat deletion never erases an existing copy**: `removePeerChat` clears the
  chat's Postbox history and chat-list inclusion only; copy records/ledger/policy (collection -3) and attachment files
  (`<mediaBox.basePath>-shadow-copy/`) are not touched by any delete path (C1 rule: records survive deletion).
- The new action "Delete for Companion" appears in the chat delete sheet ONLY when
  `softgramDeleteForCompanionAvailability != .off` (step E's single switch, shipped `.off` -> no new UI), the injected
  settings-screen factory is installed, `SoftgramDeleteChatForCompanion.canOffer(peerId:accountPeerId:)` is true, and the
  sheet offers the official "Delete for <name>" (delete for everyone) action. Today that is the private-user-chat sheet
  (`maybeAskForPeerChatRemoval` with global removal allowed: non-bot cloud users when revoke is unlimited) of both chat
  list implementations (`ChatListControllerImpl` and `ChatListV2Screen`); the profile screen's delete button uses the
  same chat-list sheet, so it gets the action through it. Groups/channels are NOT offered yet (gap).
- Tapping it (sheet completion is reported as "not deleted") fetches the chat's copy summary once, then pushes the
  step D "what to keep" screen in confirm mode (title "Save Chat and Delete for Everyone"; the info text says the copy
  becomes a Full Copy and nothing is deleted until it is complete, or that the full history is already saved). Cancel:
  nothing happens. Confirm: the screen writes its draft policy; then the flow runs with a cancellable loading overlay
  (cancel allowed until `.removingChat`, then not cancellable).
- Outcomes: `.completed` -> alert "Chat Kept in Shadow Storage"; `.previewFinished` (availability
  `.previewWithoutServerDelete`) -> "Preview Only" (copy complete, nothing deleted); `.failed(.refused(.attachmentsIncomplete))`
  -> an alert asking "Delete Anyway?" which reruns the flow with `allowIncompleteAttachments: true`; any other failure ->
  "Couldn't Delete for Companion" with the reason; nothing was deleted in every failure case.
- **One continuous copy per peer**: the copy is keyed by `PeerId` only (record key `shadow.copy.v1.msg.<peer>.<ns>.<id>`,
  policy/ledger/meta keyed by peer), so when the same chat starts again its new messages are captured by C1 into the SAME
  copy (policy and backfill state are unchanged by the removal). Nothing in steps A–F re-includes a removed chat in the
  chat list or restores copy records into the Postbox history: the restarted chat shows only its new messages, as in
  the official client, and the old history stays in Shadow Storage only.

### Pure API (public, `enum SoftgramDeleteChatForCompanion`)

```swift
public static let disabledReason: String          // == SoftgramDeleteForCompanion.disabledReason
public static func canOffer(peerId: PeerId, accountPeerId: PeerId) -> Bool
public static func effectivePolicy(_ policy: SoftgramChatLocalCopyPolicy) -> SoftgramChatLocalCopyPolicy
public struct CopySummary: Equatable {
    mode: SoftgramChatLocalCopyMode; backfillPhase: SoftgramChatLocalCopyBackfillStatus.Phase
    backfillPauseReason: SoftgramChatLocalCopyBackfillStatus.PauseReason?; backfillLastError: String?
    backfillMessagesCaptured: Int64; topMessageId: MessageId?; scanned: Bool; localMessages: Int; messagesNotCopied: Int
    protectedMessages: Int; pendingAttachments: Int; unavailableAttachments: Int; lowSpaceAttachments: Int; missingFiles: Int
    public init(all fields, in that order)
}
public enum Problem: Equatable { case copyNotFull, historyDownloadFailed(String?),
    historyDownloadPaused(SoftgramChatLocalCopyBackfillStatus.PauseReason), historyIncomplete, emptyHistory,
    protectedContent(count: Int), messagesNotCopied(count: Int), attachmentsIncomplete(unavailable: Int, lowSpace: Int, missingFiles: Int) }
public enum Wait: Equatable { case history(messagesCaptured: Int64), attachments(pending: Int) }
public enum Readiness: Equatable { case ready, waiting(Wait), refused(Problem) }
public static func readiness(_ summary: CopySummary, allowIncompleteAttachments: Bool) -> Readiness
public enum Failure: Equatable { case notEligible, refused(Problem), historyKeptChanging, removalFailed(reason: String) }
public enum Phase: Equatable { case applyingPolicy, preservingCopy, waitingForHistory(messagesCaptured: Int64),
    waitingForAttachments(pending: Int), copyComplete(topMessageId: MessageId?), removingChat, completed, previewFinished,
    failed(Failure); public var isTerminal: Bool }   // true for completed, previewFinished, failed
public enum RemovalResult: Equatable { case removed, historyChanged, refused(Problem), failed(reason: String) }
public static func phase(wait: Wait) -> Phase   // .history(c) -> .waitingForHistory(c); .attachments(n) -> .waitingForAttachments(n)
```

- `canOffer`: true iff `peerId != accountPeerId` and the peer namespace is CloudUser, CloudGroup or CloudChannel
  (secret chats and others false).
- `effectivePolicy`: the policy with `mode = .full` (`enabled = true`); limit, kind toggles
  and pinned override unchanged; idempotent.
- `readiness` — first matching rule wins:
  1. `mode != .full` -> `.refused(.copyNotFull)`;
  2. `backfillPhase`: `.failed` -> `.refused(.historyDownloadFailed(backfillLastError))`; `.paused` with pause reason
     `.lowSpace` or `.limitReached` -> `.refused(.historyDownloadPaused(reason))`; `.paused` with `.floodWait`, `.network`
     or nil reason, `.idle`, `.running` -> `.waiting(.history(messagesCaptured: backfillMessagesCaptured))`;
     `.complete` -> continue;
  3. `scanned == false` -> `.waiting(.history(messagesCaptured:))`;
  4. `topMessageId == nil` -> `.refused(.emptyHistory)`;
  5. `protectedMessages > 0` -> `.refused(.protectedContent(count:))`;
  6. `messagesNotCopied > 0` -> `.refused(.messagesNotCopied(count:))`;
  7. `pendingAttachments > 0` -> `.waiting(.attachments(pending:))`;
  8. `unavailableAttachments + lowSpaceAttachments + missingFiles > 0` and `!allowIncompleteAttachments` ->
     `.refused(.attachmentsIncomplete(unavailable:lowSpace:missingFiles:))` (each count as given);
  9. `.ready`.
  Note: with `allowIncompleteAttachments == true` rule 8 never applies, but rule 7 (pending) still waits. Policy
  outcomes (`skippedKindDisabled`, `skippedSizeLimit`) and messages the policy does not keep (date limit) never block.

### Summary in a transaction (internal)

```swift
extension SoftgramDeleteChatForCompanion { static func summary(transaction: Transaction, mediaBox: MediaBox, peerId: PeerId) -> CopySummary }
```
- `mode` = stored policy's mode; backfill fields from `SoftgramChatLocalCopyBackfillStore.status` (absent state = idle,
  counters 0); `topMessageId = transaction.getTopPeerMessageId(peerId:namespace: Cloud)`.
- `scanned = (mode == .full && backfillPhase == .complete)`. When not scanned every count is 0.
- Scan over every stored Cloud-namespace message of the peer, skipping messages flagged Unsent/Sending/Failed:
  `localMessages += 1`; protected (C1 rule: `CopyProtected` flag, `RestrictedContentMessageAttribute`, or peer copy
  protection) -> `protectedMessages += 1`, next; `policy.decideMessage(timestamp, isPinned: tags.contains(.pinned)) != .save`
  -> next (not expected in the copy); no copy record -> `messagesNotCopied += 1`; otherwise per attachment record:
  `.pending` -> `pendingAttachments += 1`, `.unavailable` -> `unavailableAttachments += 1`, `.skippedLowSpace` ->
  `lowSpaceAttachments += 1`, `.saved` whose file `<basePath>-shadow-copy/<peer>/<ns>_<id>/att-<descriptorIndex>` is
  missing or has a size different from the recorded saved bytes -> the message counts once in `missingFiles`;
  skipped-by-policy statuses count nothing.

### Executor seam and state machine (internal)

```swift
protocol SoftgramDeleteChatForCompanionExecutor: AnyObject {
    func applyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError>
    func preserveCopy(peerId: PeerId) -> Signal<Never, NoError>
    func copySummary(peerId: PeerId) -> Signal<SoftgramDeleteChatForCompanion.CopySummary, NoError>
    func removeChat(peerId: PeerId, expectedTopMessageId: MessageId?, allowIncompleteAttachments: Bool) -> Signal<SoftgramDeleteChatForCompanion.RemovalResult, NoError>
}
func softgramRunDeleteChatForCompanion(executor: SoftgramDeleteChatForCompanionExecutor, peerId: PeerId,
    policy: SoftgramChatLocalCopyPolicy, serverDeleteEnabled: Bool, waitForHistory: Bool,
    allowIncompleteAttachments: Bool, maxRemovalAttempts: Int = 3) -> Signal<SoftgramDeleteChatForCompanion.Phase, NoError>
```
Rules (a recording fake executor is the intended fixture; `.single`, `.complete()`, `ValuePromise`/`Promise` or
`Signal { }` for controllable timing; synchronous delivery must work):
1. Peer namespace not CloudUser/CloudGroup/CloudChannel -> emits exactly `[.failed(.notEligible)]` and completes WITHOUT
   calling the executor. (The account-peer check is `canOffer`'s, not here.)
2. Emits `.applyingPolicy`, subscribes `applyPolicy(peerId, effectivePolicy(policy))` and waits for its completion.
3. Emits `.preservingCopy`, subscribes `preserveCopy(peerId)` and waits for its completion.
4. Subscribes `copySummary(peerId)`; for every summary computes `readiness(summary, allowIncompleteAttachments:)`:
   - `.waiting(.history)` and `waitForHistory == false` -> emits `.failed(.refused(.historyIncomplete))`, completes;
   - other `.waiting(w)` -> emits `phase(wait: w)` only if it differs from the last waiting phase emitted in this watch
     (consecutive equal waiting phases are emitted once); stays subscribed;
   - `.refused(p)` -> emits `.failed(.refused(p))`, completes;
   - `.ready` -> emits `.copyComplete(topMessageId: summary.topMessageId)` and stops watching (no further summaries are
     read in this round);
   - the summary signal completes before any verdict -> `.failed(.refused(.historyIncomplete))`, completes.
5. After `.copyComplete`: `serverDeleteEnabled == false` -> emits `.previewFinished`, completes; `removeChat` is NEVER called.
   Otherwise emits `.removingChat`, subscribes `removeChat(peerId, expectedTopMessageId: <that top>,
   allowIncompleteAttachments:)` and takes its FIRST value:
   - `.removed` -> `.completed`, completes;
   - `.historyChanged` -> if fewer than `max(1, maxRemovalAttempts)` removal attempts were made so far (this one
     included), runs `preserveCopy(peerId)` again and repeats step 4 with a fresh watch (the waiting-phase de-duplication
     starts over), else `.failed(.historyKeptChanging)`;
   - `.refused(p)` -> `.failed(.refused(p))`; `.failed(r)` -> `.failed(.removalFailed(reason: r))`;
   - completes without a value -> `.failed(.removalFailed(reason: "The removal stopped before it was committed. Nothing was deleted."))`.
6. Every sequence (except notEligible) starts `.applyingPolicy, .preservingCopy`, contains at most one terminal phase,
   which is last. `removeChat` is only ever called after a `.copyComplete` and `.removingChat` in the same round.
7. Disposing the returned signal disposes the executor subscriptions; before `removeChat` committed nothing was deleted
   (the policy edit stays applied, whatever the copy saved stays saved, the backfill keeps running in the background).

### Production executor (internal) and accessors

```swift
final class SoftgramDeleteChatForCompanionAccountExecutor: SoftgramDeleteChatForCompanionExecutor {
    init(postbox: Postbox, remove: @escaping (Transaction, PeerId) -> Void,
         serverDeleteEnabled: @escaping () -> Bool = { softgramDeleteForCompanionEnabled })
}
public extension TelegramEngine.Messages {
    func deleteChatForCompanionSummary(peerId: PeerId) -> Signal<SoftgramDeleteChatForCompanion.CopySummary, NoError>
    func deleteChatForCompanion(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy, waitForHistory: Bool,
        allowIncompleteAttachments: Bool) -> Signal<SoftgramDeleteChatForCompanion.Phase, NoError>
}
```
- `applyPolicy` = `SoftgramChatLocalCopyStore.setPolicy` in one transaction (all A/C1/C2 side effects: e.g. off ->
  full with an absent state leaves it absent/idle for the manager to start; full -> full leaves a `complete` state unchanged).
- `preserveCopy`: one transaction: C1 capture (`softgramChatLocalCopyCapture(transaction:postbox:ids:)`) of every stored
  Cloud message of the peer that has no copy record (the capture applies the stored policy, protection and date rules),
  then `SoftgramChatLocalCopyCapture.retryAttachments(transaction:postbox:peerId:)` (whole copy). Completes.
- `copySummary`: `summary(...)` now and on every change of the peer's copy meta, policy or backfill state keys;
  `distinctUntilChanged`; never completes.
- `removeChat`: if `serverDeleteEnabled()` is false -> `.single(.failed(reason: disabledReason))` without a transaction
  and without calling `remove` (second, independent gate). Otherwise ONE transaction: recompute `summary`; its
  `topMessageId != expectedTopMessageId` -> `.historyChanged`; `readiness` `.waiting` -> `.historyChanged`; `.refused(p)` ->
  `.refused(p)`; `.ready` -> calls `remove(transaction, peerId)` and returns `.removed`.
- Production `remove` = `_internal_removePeerChat(account:transaction:mediaBox:peerId:reportChatSpam: false,
  deleteGloballyIfPossible: true)`: in the same transaction it records `CloudChatRemoveChatOperation(topMessageId:
  getTopPeerMessageId(Cloud))` (equal to the verified top), sets the chat `notIncluded` and clears the local history
  (users/basic groups). The outbox later sends `messages.deleteHistory(revoke, max_id: topMessageId)`, so the server
  deletes only up to the verified top message: **offset-aware acknowledgement** — a message newer than the verified
  copy (not yet delivered, or arriving later) is never deleted by it. `emptyHistory` is refused because an absent top id
  would make the outbox delete with `max_id = Int32.max - 1`.
- `deleteChatForCompanion` = the state machine with the production executor and `serverDeleteEnabled:
  softgramDeleteForCompanionEnabled` (false while the switch is not `.on`). `deleteChatForCompanionSummary` = the live
  `copySummary`.
- Nothing new is persisted by F3 (no new keys). The server step's progress is the ordinary outbox entry (no
  per-operation status like stage 4: the official remove-chat operation has none; see gaps).

### Hazards covered (pipeline doc) and not covered

Covered: complete history before the server delete (C2 backfill must be `complete`, which C2 sets only when the
beginning is proven reached and no history hole remains); every stored message the policy keeps must have a record;
media durability (no pending, unavailable, low-space or failed-verification attachment unless the user explicitly
accepts it); the server delete is bounded by the verified top message id; a concurrent new message between verification
and commit is detected in the commit transaction (`historyChanged`, re-verify, at most 3 rounds); cancellation before
the commit deletes nothing; the switch keeps the server step unreachable (`.off`/preview). Not covered: thread/topic
spaces of forums beyond what C2 walks; acknowledgement of the remove-chat request (the official operation retries until
the server answers but reports no status to Softgram; a failed request is invisible to the UI); groups/channels in the
UI; a restart during waiting (the flow is not persisted: after a restart nothing continues, nothing was deleted).

### Test fixtures

- Pure: build `CopySummary` values directly (all fields), policies via `SoftgramChatLocalCopyPolicy.defaultValue` plus
  field edits (`mode` is settable).
- State machine: a `final class FakeChatExecutor: SoftgramDeleteChatForCompanionExecutor` recording calls/arguments,
  with `copySummary` returning e.g. a `ValuePromise`/`Promise`-backed signal to push successive summaries, and `removeChat`
  returning queued results; collect phases with `signal.start(next:completed:)`.
- Production executor: `StateSyncTestCase`/`StateSyncFixture` + `SoftgramChatLocalCopySupport` (C1 contract section 14:
  `setPolicy`, `store`, `makeFile(bytes:)`, `makeImage`, `capture`, `messages`, `waitForAttachments`,
  `overrideFreeSpace`, `setSpaceReserve`, `attachmentDirectoryRoot`). Mark the history complete with
  `SoftgramChatLocalCopyBackfillStore.setState(transaction:peerId:state:)` using `var s = SoftgramChatLocalCopyBackfillState();
  s.phase = "complete"; s.beginningReached = true` AFTER setting a full policy (a later off->full write on a complete state re-walks as `running`; full->full keeps it). Construct `SoftgramDeleteChatForCompanionAccountExecutor(postbox: fixture.postbox,
  remove: { transaction, peerId in <record the call; optionally transaction.updatePeerChatListInclusion(peerId,
  inclusion: .notIncluded)> }, serverDeleteEnabled: { true/false })`. The backfill manager is not running in the fixture.
  Deleting a saved `att-<n>` file under `attachmentDirectoryRoot` gives a `missingFiles` count. `TelegramEngine` itself
  has no fixture, so the two engine accessors are not unit-testable (documented gap).

## F4. Read-only viewer (UI only, no TelegramCore API)

- Tapping a row in the Shadow Storage tab: a chat WITHOUT a live dialog (no chat-list row) or with only a deleted-chat
  snapshot, or whose peer record is not available locally, opens the read-only copy viewer directly. A chat WITH a live
  dialog shows a choice "Open Chat" (the normal chat screen, as before) / "View Local Copy" (viewer, which then also has
  an "Open Chat" button).
- The viewer is a dedicated plain list (not `ChatControllerImpl`), presented modally with a Done button: a note row, a
  "Load Earlier Messages" row when older messages exist, then messages oldest first (newest 300 initially, +300 per
  tap; scrolled to the newest on first load). Each message shows its text (or "[No text]"), one line per attachment
  "[<Kind>, <size if saved>, <status>]", and "You"/author name/"Incoming" plus date. It is live: it re-reads when the
  copy's meta changes. Source: `chatLocalCopyMessageCount` + `chatLocalCopyMessages(peerId:offset:limit:)` (step C1).
- Honest limits: attachments cannot be opened or previewed; entities/formatting, replies, forwards, reactions, edits
  history and service messages are not rendered (service messages show as "[No text]" or their text); author names
  come only from locally known peers; no search, no jump to date; it does not show the old stage 2 archive (deleted
  messages saved without a copy) or deleted-chat snapshots (those stay in Settings > Shadow Storage). Nothing in it can
  send, edit, forward, react or delete.

## Verification status of step F

App build and regression of existing test classes only (see the step F report). No new tests were written by the
implementer (testing protocol). Visuals, the sheet entries (hidden while the switch is `.off`), the viewer and any
end-to-end deletion were NOT verified (no simulator interaction tools).
