# Contract: "Delete for companion" for messages (step E, 2026-12-07)

Audience: an independent test author who must NOT read the implementation
(`submodules/TelegramCore/Sources/State/SoftgramDeleteForCompanion.swift`, the `only:` change in
`State/SoftgramChatLocalCopyCapture.swift`, `submodules/TelegramUI/Sources/Chat/ChatControllerSoftgramDeleteForCompanion.swift`,
the step E edits of `ChatControllerAdminBanUsers.swift`, `Chat/ChatControllerOpenMessageContextMenu.swift` and
`SettingsUI/Sources/SoftgramChatLocalCopySettingsController.swift`).
Background: `docs/shadow-storage-local-copies-design.md` ("Deleting: three actions", user decisions 1, 7, 8, "Testing
protocol"). Types of earlier steps are in `docs/contracts/step-a-chat-local-copy-policy.md` (policy, `decideMessage`,
`decideAttachment`, ledger), `step-c1-chat-local-copy-capture.md` (records, attachment statuses, capture, retry, space
probe, fixtures), `step-c2-…` (mode transitions) and `step-d-chat-local-copy-panel.md` (settings screen,
`SoftgramChatLocalCopyPanel.formatBytes`). Stage 4 (`prepareShadowDeletion`, `ShadowDeletionStatus`, the
`shadow.prepare.v1` journal, the executor and its acknowledgement) is unchanged and already covered by
`SoftgramShadowDeletionPreparationTests`, `SoftgramShadowDeletionExecutorTests`, `SoftgramDeletionRecoveryTests`.

Module TelegramCore; `@testable import TelegramCore` reaches everything marked internal. Tests go under
`submodules/TelegramCore/Tests/StateSync/` (e.g. `SoftgramDeleteForCompanionContractTests.swift`) and run in both
`TelegramCoreTests` and `TelegramCoreTestsLeanSyncCore`.

## 1. Purpose and user-visible behaviour

The Telegram API has no "delete only for the other side". "Delete for companion" = keep the messages in this chat's
local copy (Shadow Storage) according to the chat's copy settings, THEN send the ordinary delete-for-everyone. The
messages stay visible in the chat inline with the deleted mark (stage 2/4 behaviour, user decision 7).

1. In the message delete sheet (context menu list and alert variant) a third destructive action appears:
   "Delete for Companion" in a private chat (also used when `.unsendPersonal` applies), "Delete for Others, Keep Copy"
   in groups/channels. Shown only when ALL hold: `softgramDeleteForCompanionAvailability != .off`; the sheet offers
   `.deleteGlobally` or `.unsendPersonal`; not the scheduled-messages subject; `SoftgramDeleteForCompanion.canOffer`
   (section 3.1) is true.
2. Tapping it clears the selection and opens the step D "what to keep" screen for the chat in confirm mode
   (`confirmTitle` "Save and Delete for Everyone"; Cancel button; edits are a draft). Under the confirm row a text
   (`growthText`, section 3.3) states how much Shadow Storage will grow for the policy currently shown; it updates
   live with every draft edit. The estimate input (`deleteForCompanionEstimateInput`) is read once when the action is
   tapped.
3. Cancel: nothing is written, nothing happens.
4. Confirm: the step D screen writes the draft policy and dismisses; then the flow (section 4) runs with a loading
   overlay (cancellable until the stage 4 commit, then not). Outcomes:
   - deletion queued/confirmed -> alert "Kept in Shadow Storage" (the content is in the local copy, the messages stay
     visible marked as deleted, Telegram is deleting them); a later failure reported by the stage 4 status shows
     "Deletion Failed" with "n of m deleted" text;
   - availability `.previewWithoutServerDelete` -> alert "Preview Only" (copy saved, nothing deleted);
   - any failure before the commit -> alert "Couldn't Delete for Companion" with a reason; nothing was deleted.
   UI strings are English literals in `SoftgramDeleteForCompanionStrings` (TelegramUI) and are not part of the
   testable contract.

## 2. The switch (safety)

```swift
public enum SoftgramDeleteForCompanionAvailability: Equatable { case off, previewWithoutServerDelete, on }
public let softgramDeleteForCompanionAvailability: SoftgramDeleteForCompanionAvailability   // shipped value: .off
public var softgramDeleteForCompanionEnabled: Bool { get }   // == (availability == .on)
```

- `.off` (shipped): no delete-sheet entry, no behaviour change; the server step is unreachable. The stage 4 context
  menu entry "Delete for everyone and keep local copy" (single message) is ALSO hidden unless
  `softgramDeleteForCompanionEnabled` (it was live before step E; now gated by the same switch).
- `.previewWithoutServerDelete`: entry and flow run through policy, copy and verification, then end with
  `.previewFinished`; no stage 4 preparation, no snapshot in the deleted archive, no outbox entry, no request.
- `.on`: full flow.
- Two independent gates: the engine accessor passes `serverDeleteEnabled: softgramDeleteForCompanionEnabled` to the
  state machine, and the production executor's `prepareDeletion` itself returns
  `.single(.failed(reason: SoftgramDeleteForCompanion.disabledReason))` without calling stage 4 when its
  `serverDeleteEnabled()` closure is false.
- The switch is a compile-time constant; tests cannot flip it. Tests exercise both branches through the injectable
  parameters (`serverDeleteEnabled:` of `softgramRunDeleteForCompanion`, `serverDeleteEnabled:` of the executor init).
  A test MAY assert the shipped value is `.off` and `softgramDeleteForCompanionEnabled == false` (the user wants it off
  until checked in the simulator; such a test is expected to be updated when the user enables it).

## 3. Pure functions (enum `SoftgramDeleteForCompanion`, public)

### 3.1 `canOffer(peerId:accountPeerId:messageIds:) -> Bool`
True iff: `messageIds` non-empty and without duplicates; `peerId != accountPeerId` (no Saved Messages); peer namespace
is `CloudUser`, `CloudGroup` or `CloudChannel` (secret chats and others: false); every id has `peerId == peerId` and
namespace `Namespaces.Message.Cloud`.

### 3.2 `effectivePolicy(_:) -> SoftgramChatLocalCopyPolicy`
Returns the policy with `mode == .off` turned into `.full` (ON; step K: was `.appendOnly`, removed 2026-12-08);
an ON policy and every other field (limit, kind toggles, pinned override) unchanged. Idempotent.

### 3.3 Growth estimate
```swift
public struct AttachmentCandidate: Equatable { kind; byteSize: Int64?; isSavedInCopy: Bool; init(kind:byteSize:isSavedInCopy:) }
public struct MessageCandidate: Equatable { id: MessageId; timestamp: Int32; isPinned: Bool; isProtected: Bool;
    attachments: [AttachmentCandidate]; snapshotBytes: Int64; snapshotHasUnknownSizes: Bool; init(all, in that order) }
public struct EstimateInput: Equatable { messages: [MessageCandidate]; storedBytes: Int64; init(messages:storedBytes:) }
public struct GrowthEstimate: Equatable { localCopyBytes, snapshotBytes, totalBytes: Int64; attachmentsToSave,
    attachmentsWithUnknownSize, attachmentsAlreadySaved, attachmentsSkippedByPolicy, messagesSkippedByPolicy,
    protectedMessages: Int; snapshotHasUnknownSizes: Bool; memberwise public init in that order }
public static func growthEstimate(messages: [MessageCandidate], policy: SoftgramChatLocalCopyPolicy, storedBytes: Int64) -> GrowthEstimate
public static func growthText(_ estimate: GrowthEstimate) -> String
```
`growthEstimate` rules (policy first goes through `effectivePolicy`, so a disabled policy estimates as an ON copy):
- `running` starts at `max(0, storedBytes)`. Messages in the GIVEN order, attachments in array order.
- For every message: `snapshotBytes += message.snapshotBytes` (negative treated as 0, saturating at Int64.max) and
  `snapshotHasUnknownSizes ||= message.snapshotHasUnknownSizes` — for EVERY message, protected or skipped too
  (stage 4 snapshots the whole selection).
- protected message: `protectedMessages += 1`, nothing else from it.
- `policy.decideMessage(messageDate: timestamp, isPinned:) != .save` (date limit): `messagesSkippedByPolicy += 1`.
- otherwise per attachment: `isSavedInCopy` -> `attachmentsAlreadySaved += 1` (adds no bytes, does not move
  `running`); else `policy.decideAttachment(kind:byteSize:messageDate:isPinned:storedBytes: running)`:
  `.save` -> `attachmentsToSave += 1`, and with a known size >= 0 `localCopyBytes += size`, `running += size`
  (saturating); with nil (or negative) size `attachmentsWithUnknownSize += 1` and no bytes; any `.skip` ->
  `attachmentsSkippedByPolicy += 1`.
- `totalBytes = localCopyBytes + snapshotBytes` saturating at Int64.max.
- Text/metadata bytes of new records are NOT estimated.
So: the size limit applies cumulatively within the selection (the first attachments that fit are saved, a later one
that would exceed is skipped); the pinned override saves regardless of kind/size/date; disabled kinds are skipped.

`growthText`: deterministic English. Always starts with "Shadow Storage will grow by about <formatBytes(total)>:
<formatBytes(local)> of attachments for this chat's local copy and <formatBytes(snapshot)> for the deleted messages
shown in the chat." Adds "Some attachment sizes are unknown and not included." iff `attachmentsWithUnknownSize > 0 ||
snapshotHasUnknownSizes`; adds "<n> of the selected messages are outside the date limit and are kept only as deleted
messages in the chat." iff `messagesSkippedByPolicy > 0`; adds "Protected messages cannot be saved; nothing will be
deleted while they are selected." iff `protectedMessages > 0`; always ends with "The messages are saved on this device
first, then deleted for everyone." Parts are joined by single spaces in that order. (`formatBytes` per step D.)

### 3.4 Durability verdict
```swift
public enum CopyProblem: Equatable { case messageMissing(MessageId), protectedContent(MessageId), messageNotCopied(MessageId),
    attachmentUnavailable(MessageId), lowDeviceSpace(MessageId), fileMissing(MessageId), timedOut }
public enum CopyVerdict: Equatable { case durable, pending, notDurable(CopyProblem) }
public static func copyVerdict(selected: [MessageId], messages: [MessageCandidate], policy: SoftgramChatLocalCopyPolicy,
    copies: [MessageId: SoftgramChatLocalCopyMessage], missingFiles: Set<MessageId>) -> CopyVerdict
```
Policy through `effectivePolicy`. For each id of `selected`, in order (the FIRST problem returns immediately; if no
problem, any pending gives `.pending`; else `.durable`; empty `selected` -> `.durable`):
1. no candidate with that id in `messages` -> `.messageMissing(id)` (first candidate wins on duplicate ids);
2. candidate `isProtected` -> `.protectedContent(id)`;
3. `decideMessage(timestamp, isPinned) != .save` -> fine, nothing expected in the copy (continue);
4. no `copies[id]` -> `.messageNotCopied(id)`;
5. `missingFiles.contains(id)` -> `.fileMissing(id)`;
6. per attachment status of the copy: `.saved`, `.skippedKindDisabled`, `.skippedSizeLimit` fine (policy outcomes);
   `.pending` -> remember pending, continue; `.unavailable` -> `.attachmentUnavailable(id)`; `.skippedLowSpace` ->
   `.lowDeviceSpace(id)`.
Note a size-limit skip is accepted (the full message is still kept by the stage 4 snapshot for the inline display).
`SoftgramChatLocalCopyMessage` has an internal memberwise init (`id, timestamp, text, isIncoming, authorId, threadId,
attachments, textBytes, hasIncompleteAttachments, archivedMessage`) and `SoftgramChatLocalCopyAttachment` likewise
(`kind, status, byteSize, mediaIndex`); build fixtures directly (an `archivedMessage` can come from
`SoftgramArchivedMessage(message:)` of a stored message) or read real ones from a fixture copy.

### 3.5 Phases, failures, mapping
```swift
public enum Failure: Equatable { case notEligible, copyNotDurable(CopyProblem), preparationFailed(reason: String),
    deletionFailed(operationId: String, confirmed: Int, total: Int) }
public enum Phase: Equatable { case applyingPolicy, preservingCopy, copyDurable, preparingDeletion(completed: Int, total: Int),
    committing, deleting(operationId: String, confirmed: Int, total: Int), completed(operationId: String),
    previewFinished, failed(Failure)
    public var isTerminal: Bool }   // true for completed, previewFinished, failed
public static func phase(preparation: SoftgramShadowDeletionPreparationState, total: Int) -> Phase
public static func phase(status: ShadowDeletionStatus?, operationId: String, total: Int) -> Phase
public static let disabledReason: String   // "Delete for companion is disabled. Nothing was deleted."
```
`phase(preparation:)`: `.preparing(c, t)` -> `.preparingDeletion(c, t)`; `.committing` -> `.committing`;
`.queued(id)` -> `.deleting(id, 0, total)`; `.failed(r)` -> `.failed(.preparationFailed(reason: r))`.
`phase(status:)`: nil -> `.deleting(operationId, 0, total)` (never claimed done); `.pending` ->
`.deleting(status.operationId, status.confirmedMessageCount, status.messageIds.count)`; `.confirmed` ->
`.completed(status.operationId)`; `.failed` -> `.failed(.deletionFailed(status.operationId, confirmedMessageCount,
messageIds.count))`. (`confirmedMessageCount` clamps `completedCount` into `0...messageIds.count`.)
`ShadowDeletionStatus` has an internal init `(operationId:peerId:messageIds:completedCount:state:retainedMessages:)`.

### 3.6 Restart classification
```swift
public enum ResumeState: Equatable { case nothingQueued, preparationInterrupted, deletionPending(confirmed: Int, total: Int),
    deletionConfirmed, deletionFailed(confirmed: Int, total: Int) }
public static func resumeState(journalHasOperation: Bool, status: ShadowDeletionStatus?) -> ResumeState
```
A status always wins (it exists only after the stage 4 commit): pending / confirmed / failed map as in 3.5 (counts via
`confirmedMessageCount`, `messageIds.count`). Without a status: journal entry -> `.preparationInterrupted` (nothing was
deleted; stage 4 recovery removes its staged files), else `.nothingQueued`.

## 4. The state machine (internal)

```swift
protocol SoftgramDeleteForCompanionExecutor: AnyObject {
    func applyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError>
    func preserveCopy(peerId: PeerId, messageIds: [MessageId], policy: SoftgramChatLocalCopyPolicy) -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError>
    func prepareDeletion(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError>
    func deletionStatus(operationId: String) -> Signal<ShadowDeletionStatus?, NoError>
}
func softgramRunDeleteForCompanion(executor: SoftgramDeleteForCompanionExecutor, peerId: PeerId, messageIds: [MessageId],
    policy: SoftgramChatLocalCopyPolicy, serverDeleteEnabled: Bool) -> Signal<SoftgramDeleteForCompanion.Phase, NoError>
```
Rules (a fake executor recording calls is the intended test fixture; use `.single`, `.complete()`, `ValuePromise`/
`Promise` or `Signal { }` for controllable timing; synchronous delivery must work):
1. Validation first, with `ids = messageIds.sorted()`: non-empty, no duplicates, peer namespace CloudUser/CloudGroup/
   CloudChannel, every id of that peer and Cloud namespace. Otherwise emits exactly `[.failed(.notEligible)]` and
   completes WITHOUT calling the executor at all. (The account-peer check is `canOffer`'s, not here.)
2. Emits `.applyingPolicy`, then subscribes `applyPolicy(peerId, effectivePolicy(policy))` and waits for its
   completion (it never emits). The policy passed is always the effective one (mode ON).
3. Emits `.preservingCopy`, then subscribes `preserveCopy(peerId, ids /* sorted */, effectivePolicy(policy))` and
   takes its FIRST value only:
   - `.durable` -> emits `.copyDurable`; then if `serverDeleteEnabled == false` emits `.previewFinished` and
     completes; `prepareDeletion` is NEVER called;
   - `.pending` -> `.failed(.copyNotDurable(.timedOut))`, completes;
   - `.notDurable(p)` -> `.failed(.copyNotDurable(p))`, completes;
   - completes without any value -> `.failed(.copyNotDurable(.timedOut))`, completes.
   In every non-durable case `prepareDeletion` is never called (nothing is deleted); the policy edits stay applied and
   whatever the copy already saved stays saved.
4. Only after `.copyDurable` and with `serverDeleteEnabled`: subscribes `prepareDeletion(peerId, ids)`; each state is
   mapped with `phase(preparation:total: ids.count)` and emitted:
   - `.preparing` / `.committing` -> emitted, continue;
   - `.failed(r)` -> `.failed(.preparationFailed(reason: r))`, completes;
   - `.queued(id)` -> `.deleting(id, 0, total)` emitted, then subscribes `deletionStatus(id)` and emits
     `phase(status:operationId:total:)` for every value (duplicates are emitted as delivered; nil -> deleting with 0),
     completing right after the first terminal one (`.completed` or `.failed(.deletionFailed…)`). While the status
     stays pending/nil the signal stays open.
   - the preparation completes having emitted neither `.queued` nor `.failed` -> `.failed(.preparationFailed(reason:
     "The preparation stopped before the deletion was queued. Nothing was deleted."))`, completes.
5. Every emitted sequence therefore starts `.applyingPolicy, .preservingCopy` (except notEligible), contains at most
   one terminal phase, which is last, and nothing after it.
6. Disposal: disposing the returned signal disposes the executor subscriptions (applyPolicy, preserveCopy,
   prepareDeletion, deletionStatus). Real stage 4: disposing before its commit cancels (nothing queued); after the
   commit the durable operation continues and is acknowledged by the stage 4 executor; only observation stops.

## 5. Production executor and engine accessors

```swift
final class SoftgramDeleteForCompanionAccountExecutor: SoftgramDeleteForCompanionExecutor {
    init(postbox: Postbox, prepare: @escaping (PeerId, [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError>,
         serverDeleteEnabled: @escaping () -> Bool = { softgramDeleteForCompanionEnabled },
         downloadTimeout: Double = 120.0, settleTimeout: Double = 300.0)
}
extension SoftgramDeleteForCompanion {   // internal, inside a transaction
    static func candidates(transaction: Transaction, peerId: PeerId, messageIds: [MessageId]) -> [MessageCandidate]
    static func missingFiles(transaction: Transaction, mediaBox: MediaBox, messageIds: [MessageId]) -> Set<MessageId>
}
extension SoftgramChatLocalCopyCapture {
    static func retryAttachments(transaction: Transaction, postbox: Postbox, peerId: PeerId, only: Set<MessageId>? = nil)
}
public extension TelegramEngine.Messages {
    func deleteForCompanionEstimateInput(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramDeleteForCompanion.EstimateInput, NoError>
    func deleteMessagesForCompanion(peerId: PeerId, messageIds: [MessageId], policy: SoftgramChatLocalCopyPolicy) -> Signal<SoftgramDeleteForCompanion.Phase, NoError>
    func deleteForCompanionPhase(operationId: String, total: Int) -> Signal<SoftgramDeleteForCompanion.Phase, NoError>
    func deleteForCompanionResumeState(operationId: String) -> Signal<SoftgramDeleteForCompanion.ResumeState, NoError>
}
```
- `candidates`: ids not of `peerId`, duplicates and ids without a stored message are dropped; order follows
  `messageIds`. Per message: `timestamp`, `isPinned = tags.contains(.pinned)`, `isProtected` = C1's protection rule
  (`CopyProtected` flag, `RestrictedContentMessageAttribute`, or peer copy protection); `attachments` = the media C1
  treats as attachments (photo/file that the archive can describe and that has a primary resource; webpages and other
  media are not), in media order, `kind` = `SoftgramChatLocalCopyAttachmentKind.classify`, `byteSize` = declared
  size of the primary resource (nil when unknown), `isSavedInCopy` = the copy record has an attachment of that media
  index with status `.saved`; `snapshotBytes` = sum of known declared sizes of every resource of the message's media
  (all sizes/thumbnails stage 4 copies), `snapshotHasUnknownSizes` if any resource has none.
- `missingFiles`: ids (of the given list) whose record has a `.saved` attachment whose file
  `<mediaBox.basePath>-shadow-copy/<peer>/<ns>_<id>/att-<descriptorIndex>` is missing or whose size differs from the
  recorded saved bytes. Ids without a record are not reported.
- `retryAttachments(only:)`: identical to C1's retry but limited to those ids that belong to `peerId` (ascending);
  nil = the whole copy as before (C1 contract unchanged). Records outside `only` are untouched.
- `applyPolicy` = `SoftgramChatLocalCopyStore.setPolicy` in one transaction (all C1/C2 side effects of `setPolicy`
  apply, e.g. backfill state on a mode change).
- `preserveCopy(peerId, ids, policy)`:
  1. one transaction plans downloads with the STORED policy and ledger total: for each live, unprotected message the
     policy keeps, each attachment not already `.saved` whose `decideAttachment` (running total) is `.save` and whose
     primary resource is not complete in the MediaBox is fetched (`fetchedMediaResource`), sequentially, each bounded
     by `downloadTimeout`; a failed/timed-out download is not an error (capture then records `.unavailable`);
  2. one transaction: C1 capture of `ids` (creates missing records; existing ones are only edit-refreshed) and
     `retryAttachments(only: Set(ids))` (re-decides and re-schedules not-saved attachments of those records);
  3. observes the copy's meta key; on every change computes `copyVerdict(selected: ids, messages: candidates(…),
     policy: stored policy, copies: store records, missingFiles: missingFiles(…))`, ignores `.pending`, emits the
     first settled verdict and completes; after `settleTimeout` without one emits `.notDurable(.timedOut)`.
  A durable verdict means every attachment of every kept message is `.saved` (fsynced by C1 before binding, file
  passes the size check) or skipped by the policy (`.skippedKindDisabled` / `.skippedSizeLimit`).
- `prepareDeletion`: `serverDeleteEnabled() == false` -> `.single(.failed(reason: disabledReason))` without calling
  `prepare`; else `prepare(peerId, ids)` (production: stage 4 `prepareShadowDeletion`, which copies a complete snapshot
  of every selected message into the deleted archive, re-checks the live messages, free space and the old global
  limit, and atomically commits archive + `ShadowDeletionStatus(pending)` + the `CloudChatRemoveMessages`
  delete-for-everyone outbox entry; it refuses media it cannot preserve completely, copy-protected messages,
  already-archived or already-pending ids).
- `deletionStatus` = live persisted stage 4 status (`shadow.delete.<operationId>`).
- `deleteMessagesForCompanion` = state machine with the production executor and `serverDeleteEnabled:
  softgramDeleteForCompanionEnabled`. `deleteForCompanionPhase` maps the live status with `phase(status:…)`.
  `deleteForCompanionResumeState` reads the stage 4 journal (`shadow.prepare.v1`; a damaged journal counts as no entry)
  and status, then `resumeState`.

## 6. What is persisted, and the stage 4 journal

Step E adds NO storage keys of its own. It writes: the policy (`shadow.copy.v1.policy.<peer>`, collection -3, via
`setPolicy`); C1 records/attachments/ledger for the selection (collection -3, `-shadow-copy/` files); with the server
step, stage 4's deleted-archive records (collection -1 `deletedKey(peer)`, `-shadow/` generation directories), its
`shadow.prepare.v1` journal entry during preparation, `shadow.delete.<id>` status + peer index, and the outbox entry.
Crash/restart behaviour is therefore:
- before the stage 4 journal entry: at most C1 records exist (kept forever; pending attachments are retried by C1's
  retry); nothing queued -> `.nothingQueued`;
- during stage 4 preparation: journal entry without status -> `.preparationInterrupted`; stage 4 recovery removes the
  staged/generation paths; nothing deleted;
- after the commit: status pending -> the stage 4 executor resumes sending and acknowledging batches after restart;
  confirmed / failed are terminal. The local messages are removed only per acknowledged batch, and the deleted-archive
  copies keep them visible inline with the deleted mark; the C1 copy record survives the deletion (C1 rule).

## 7. Edge cases summary (for the test matrix)

Eligibility (empty, duplicates, mixed peers, non-Cloud namespace, secret/other peer namespace, Saved Messages for
`canOffer` only); effectivePolicy (off -> on, on kept, fields kept); estimate (kind off, size limit
cumulative incl. exactly reaching it, unknown size with limit reached/not, pinned override, date limit skipping whole
message but still counting its snapshot, protected, already saved not moving the running total, negative/huge sizes
saturating, storedBytes negative); text composition; verdict precedence (problem in a later message beats an earlier
pending; first problem in order wins; date-skipped message without record is fine; missingFiles only matters for a
kept message with a record); state machine (notEligible makes no executor call; preview path never calls
prepareDeletion; non-durable never calls prepareDeletion; verdict-less completion; preparation failure; completion
without queued; status nil/pending progress/confirmed/failed; terminal is last; disposal disposes executor signals;
`ids` sorted and effective policy passed); resumeState table; production executor with a `StateSyncFixture` (below).

## 8. Fixtures

- Pure functions: build candidates/policies/copies directly.
- State machine: a `final class FakeExecutor: SoftgramDeleteForCompanionExecutor` returning configurable signals and
  recording calls/arguments; collect phases with `signal.start(next:completed:)` (all delivery may be synchronous).
- Production executor: `StateSyncTestCase`/`StateSyncFixture` and `SoftgramChatLocalCopySupport` (C1 contract section
  14: `setPolicy`, `makeFile(bytes:)`, `makeImage`, `store`, `messages`, `waitForAttachments`, `overrideFreeSpace`,
  `setSpaceReserve`). Construct `SoftgramDeleteForCompanionAccountExecutor(postbox: fixture.postbox, prepare: { _, _ in
  <fake> }, serverDeleteEnabled: { true/false }, downloadTimeout: small, settleTimeout: small)`. Store attachment bytes
  BEFORE calling `preserveCopy` (no network in tests: a not-downloaded resource cannot be fetched, so it ends
  `.unavailable` -> `.notDurable(.attachmentUnavailable)`, after the download attempt times out — keep `downloadTimeout`
  short, e.g. 0.5 s). Low space via `overrideFreeSpace(100)` + `setSpaceReserve(0)` -> `.lowDeviceSpace`. Deleting a
  saved `att-<n>` file under `attachmentDirectoryRoot` after saving gives `.fileMissing` on the next evaluation.
  Real stage 4 can be used as `prepare` via the internal preparation (see existing preparation tests) only where the
  test also asserts the outbox entry; `TelegramEngine` itself has no fixture, so the engine accessors are not unit
  testable (documented gap).
- Reset `SoftgramChatLocalCopySupport.overrideFreeSpace(nil)` in tearDown.

## 9. Not done in step E

Chat-level delete-for-companion (step F); de-duplication of the two stored copies (the C1 local copy per policy AND
the stage 4 full snapshot are both written, hence two sizes in the estimate); estimating text bytes; a free-space
pre-check before downloads (C1 marks low space per attachment); visual verification (none was possible); a
retry/dismiss action for a failed stage 4 operation (stage 4 gap); persistent progress UI beyond the alerts.
