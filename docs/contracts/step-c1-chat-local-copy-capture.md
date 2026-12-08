# Contract: capture of new messages into a per-peer continuous local copy (step C1, 2026-12-07)

Audience: an independent test author who will NOT read the implementation (`State/SoftgramChatLocalCopy{Store,Capture,Media}.swift`,
the policy file, and the hook edits). Background: `docs/shadow-storage-local-copies-design.md` (concept, "One continuous
copy per peer", user decisions 2, 3, 4, 6, 10), and the step-A contract `docs/contracts/step-a-chat-local-copy-policy.md`
(policy, ledger, decision functions: unchanged unless stated here). Module TelegramCore; `@testable import TelegramCore`
reaches the `internal` items marked "internal".

## 1. What this step is

Per-peer "local copy" ("Keep downloaded"): while a peer's policy is enabled, every message the app stores for that peer
is copied into a durable, continuous record store that survives deletion of the message, of the chat, and turning
recording off. This step is **capture only**: no history backfill (step C2), no UI (a later step), no viewer, no user
cleanup. A single capture function is called by hooks in the message-writing paths, inside the same Postbox transaction.

## 2. Policy extension (backward compatible)

**Amended 2026-12-08 (step K, see step-k-on-off-copy.md): there is no append-only mode and no `backfillsHistory` property.**
`public var mode: SoftgramChatLocalCopyMode { get set }` with `enum SoftgramChatLocalCopyMode { case off, full }`
(`full` = ON). Getter: `off` = `!enabled`, `full` = `enabled`. Setter: `.off` sets `enabled=false`; `.full` sets
`enabled=true`. The legacy key `backfillsHistory` is still read (type-checked, value ignored) and still written, equal to
`enabled`, so older builds read an ON copy as full. Capture happens only while `enabled`; the backfill of history is C2.

## 3. What is captured and when

Eligibility of a stored message (all must hold, else nothing is recorded, silently):

- the peer's policy is enabled (checked with one item-cache key lookup per distinct peer per capture call; peers without
  a policy cost nothing more);
- namespace: `Namespaces.Message.Cloud` always; `SecretIncoming` and `Local` only for secret-chat peers
  (`Namespaces.Peer.SecretChat`). Every other namespace (scheduled, quick reply, pending Local outgoing of cloud chats,
  ephemeral...) is ignored. An outgoing message of a cloud chat is therefore captured only when it has its Cloud id;
- not `Unsent`/`Sending`/`Failed`;
- not copy-protected: the message flag `CopyProtected`, a `RestrictedContentMessageAttribute`, or a peer with
  `isCopyProtectionEnabled` skip the WHOLE message (same respect for protected content as the old archive);
- `policy.decideMessage(messageDate: message.timestamp, isPinned: message.tags.contains(.pinned)) == .save`
  (so: date limit applies to text too, inclusive boundary; pinned override beats the date limit; disabled saves nothing).

Everything else is captured: incoming and outgoing, text, service messages, any media type, forwards, replies,
authors. The record uses the existing archive message encoding (`SoftgramArchivedMessage(message:)`): text, entities,
author, forward info, reply/quote attributes, grouping, supported presentation attributes and a descriptor of every
supported media (photo, file, webpage preview). The copied message's `authorId` is always the author id stored with the Postbox
message when there is one, even if the author Peer object is not in the peer table.

**Hook locations** (each calls the one function `softgramChatLocalCopyCapture(transaction:postbox:ids:)` /
`(…stored:)`, internal): `ReplayContext.applyAddMessages` right after `transaction.addMessages` (the shared replay of
the old state-manager path AND the Lean core path; covers incoming new messages, own messages arriving from another
device, difference and channel updates); `ReplayContext.applyEditMessage` after the edit is stored; the secret-chat
incoming pass `processAddedSecretMessages` (`StateReplay+Finalize.swift`); history-hole fills (`Holes.swift`, after
`addMessages`) and the validation stores of `HistoryViewStateValidation.swift`; confirmed sent messages
(`applyUpdateMessage` single and album); sending copies that take their Cloud id later (`applyDeferredCloudIds`);
secret-chat outgoing messages when delivered (`ManagedSecretChatOutgoingOperations`: sendMessage and
sendStandaloneMessage). Not hooked (documented gaps): scheduled messages, messages stored only by reference/follow-up
fetches (reply targets), the pin tag set after capture (the record's `isPinned` is the value at capture), and
messages written while the policy is disabled (C2's backfill covers those).

## 4. Idempotency, edits, deletion

- Records are keyed by `(peer, namespace, id)`. Capturing the same message again (same ids in one call, repeated calls,
  several hooks seeing it) leaves ONE record, an unchanged `count`, ledger, and record contents. Re-capture must not
  schedule a second media copy.
- **Edits**: a later capture whose message has a strictly newer edit date (`EditedMessageAttribute.date`) AND the same
  media updates the record's text/metadata and `textBytes` (the ledger text bytes change by the exact delta). A newer
  edit that changes the media, or an equal/older edit date, changes nothing. "Same media" is judged on the authored media
  content of the original descriptors, independent of the attachments' saved state; a refresh keeps saved attachments, their
  statuses and ledger bytes. Previous versions are the existing
  edit-history feature's job and are not duplicated here.
- **Deletion semantics**: nothing removes a copied record or its attachment files: not `transaction.deleteMessages`,
  remote deletion replay, clearing the chat, deleting the chat locally, restarting the chat (new messages append to the
  same copy), disabling recording (`mode = .off`), or changing/tightening limits. Only a future user-initiated cleanup.
  A message deleted before it was captured is of course not captured (the hook runs on write).
- Cleanup/eviction/inventory of the OLD archive never see these data (collection -3 and a separate directory), so the
  old global limit neither counts nor evicts them; those files carry a note and behave unchanged (existing archive tests
  must stay green).

## 5. Storage layout the tests may observe

Item-cache collection **-3** (never -1; step A already owns `shadow.copy.v1.{policy,ledger,catalog}.<peer>`). Keys
(`<peer>` = `PeerId.toInt64()`): `shadow.copy.v1.msg.<peer>.<namespace>.<id>` one record per message (Postbox object
array of one `SoftgramChatLocalCopyRecord`: archived message, attachment states, `textBytes`, `editDate`, `isPinned`,
`pendingAttemptId`); `shadow.copy.v1.idx.<peer>.<namespace>.<bucket>` (bucket = `id >> 10`) ordered-reading index
chunks; `shadow.copy.v1.buckets.<peer>`; `shadow.copy.v1.meta.<peer>` (count + revision; the revision changes on every
record write, which is what observers watch); `shadow.copy.v1.status.<peer>` (present = alert, absent = fine). Tests
should prefer the read API (section 8) over decoding these; asserting that keys live in collection -3 and that
collection -1 gained no entries is valid. A peer appears in `peerIdsWithCopy` once it has a policy or ledger bytes.

Attachment bytes: `<mediaBox.basePath>-shadow-copy/<peer>/<namespace>_<id>/att-<descriptorIndex>` (outside the old
`-shadow` root, so the old archive inventory never counts them). `.stage-<attemptId>` directories exist only transiently.

## 6. Attachments

An **attachment** is a photo (`TelegramMediaImage`) or file (`TelegramMediaFile`) of the message; webpage previews and
other media are not attachments (their descriptors are kept in the record, nothing is fetched). Only the **primary
resource** is stored (largest photo size / the file); thumbnails and other sizes are not copied (the immediate
thumbnail data stays in the descriptor).

For each attachment, at capture time, in order, with `storedBytes` = ledger total plus the expected sizes already
accepted for this message:
`policy.decideAttachment(kind:byteSize:messageDate:isPinned:storedBytes:)`. `byteSize` is the declared resource/file size
(nil when unknown). Outcomes become the attachment status (public enum `SoftgramChatLocalCopyAttachment.Status`):

- `.save` -> `.pending`, an asynchronous durable copy is scheduled (below);
- `.skip(.kindDisabled)` (and any other skip that is not a size-limit skip) -> `.skippedKindDisabled`: text and metadata
  are still kept; this is a user choice and does NOT make the message "incomplete";
- `.skip(.sizeLimitReached)` -> `.skippedSizeLimit` and the space status becomes `sizeLimitReached`; text still kept.

The size limit therefore stops attachments only; text is always saved for an enabled copy (the date limit skipping the
whole message is section 3).

**Durable copy** (asynchronous, after the transaction): stage a hard link of the complete cache file on the MediaBox
data queue; copy on a background queue; check free space (section 7); fsync the file and directories; validate that the
stored length equals the source's length and, when a size is declared, equals it; then ONE transaction binds the
result: the record's attachment becomes `.saved` with `byteSize`, `pendingAttemptId` clears, and the ledger gets
`adjust(kind: attachmentKind, bytes: byteSize)`. At bind time a `.bytes` limit is re-checked with the actual size
(pinned override exempts): exceeding it deletes the copied file and marks `.skippedSizeLimit` (status
`sizeLimitReached`). A resource that is not completely in the cache (not downloaded), whose length differs from the
declared size, or whose copy/validation failed becomes `.unavailable`; **no bytes are ever fabricated**. If the record
no longer exists at bind time its files are removed. Messages with `hasIncompleteAttachments == true`
(any `.pending/.unavailable/.skippedSizeLimit/.skippedLowSpace`) are "incomplete".

**Retry**: `retryAttachments` (engine: `retryChatLocalCopyAttachments(peerId:)`) re-decides every non-saved attachment
of the peer's copy with the CURRENT policy and re-schedules copies from the descriptors stored in the record (the live
message need not exist); in-flight attempts are left alone, pending ones left by a previous process are retried.
Nothing is deleted by it. This is the hook C2 / a later "download available" action uses.

Secret chats: media copy passes `requireEncryption: false` (the user dropped separate vault encryption); bytes are
encrypted at rest only if the MediaBox encryption is on, exactly like cache files. Documented risk, no vault work.

## 7. Space handling and the status

Before bytes are written the free space of the MediaBox volume (`systemFreeSize`) must be at least
`attachmentSize + reserve` (default reserve 64 MiB). If not: that attachment becomes `.skippedLowSpace`, nothing is
written, text is still saved, and the status becomes `lowDeviceSpace`. Test seams (internal):
`SoftgramChatLocalCopySpaceProbe.freeSpaceOverride: ((String?) -> Int64?)?` (nil = real probe) and
`SoftgramChatLocalCopySpaceProbe.reserveBytes`.

`SoftgramChatLocalCopySpaceStatus { needsSpaceAttention: Bool; reason: Reason? }`, `Reason` = `lowDeviceSpace` |
`sizeLimitReached`; `.none` = no alert. Transitions:
- set `sizeLimitReached` when an attachment is skipped by the size limit (at capture or at bind);
- set `lowDeviceSpace` when the free-space check fails;
- the later event replaces an earlier reason;
- cleared (entry removed) when: a copy completes with at least one attachment saved while the reason is `lowDeviceSpace`;
  `setPolicy` is called and (reason `sizeLimitReached` and the limit is no longer a `.bytes` limit or the ledger total is
  below it) or (reason `lowDeviceSpace` and free space is now >= reserve) or the policy is disabled (`enabled == false`).
  Raising the limit above the current total therefore clears it. A status is never created by `setPolicy`.
- stored per peer; observed through the Signal in section 8.

## 8. Ledger effects

`SoftgramChatLocalCopyStore.ledger` (step A): on creating a record the ledger's `textBytes` grows by the record's
`textBytes` (the encoded size of the record at capture; exposed as `SoftgramChatLocalCopyMessage.textBytes`; an edit
refresh adjusts by the delta); each saved attachment adds its bytes to its kind bucket (photo/video/file/voice/
audio/sticker/other by `classify`). Invariants a test may assert: `ledger.textBytes == sum(messages.textBytes)`;
`ledger.bytes(for: k) == sum(saved attachment byteSize of kind k)`; skipped/unavailable attachments add nothing;
idempotent re-capture changes nothing; deletion of messages changes nothing; turning recording off changes nothing.

## 9. Reading and ordering API

Ascending by `(timestamp, namespace, id)` (oldest first), across all index chunks and namespaces. Count and listing
are consistent. Windows: `offset`/`limit` apply to the ordered list (offset beyond the end -> empty). Observers
re-emit when the copy changes (record write, attachment status change) and are `distinctUntilChanged`.

## 10. Threading

Capture runs synchronously on the Postbox queue inside the caller's transaction. Attachment copying runs on the
MediaBox data queue (staging) and a background queue (copy), and binds in a later Postbox transaction, so a test must
wait for `pending` attachments to disappear (helper `waitForAttachments`). Observers deliver on the Postbox/Signal
queues as other engine accessors do.

## 11. Secret chats

Decrypted secret-chat messages are ordinary Postbox messages with a secret peer id (namespace `SecretIncoming` for
incoming, `Local` for outgoing, ids stable). The same hooks see them (incoming: `processAddedSecretMessages`, outgoing:
the secret send completion), and they are listed under the secret peer id with the same rules. Test: store a message
with `peerId.namespace == Namespaces.Peer.SecretChat`, namespace `SecretIncoming` (or `Local`), capture, read back. No
vault, no encryption work. A `Local`-namespace message of a NON-secret peer is not captured.

## 12. NOT done in C1

History backfill and the "full" mode's effect; any UI, alert view, viewer, restore-for-display of copied attachments
(files are only stored and sized); user-initiated cleanup of a copy; reacting to a pin set after capture; capturing
scheduled messages; thumbnails/secondary resource sizes; automatic attachment retry (only the explicit retry).

## 13. Public / internal API (declarations only)

```swift
public enum SoftgramChatLocalCopyMode: Equatable { case off, full }
extension SoftgramChatLocalCopyPolicy {
    // (step K: no `backfillsHistory` property or init parameter any more)
    public var mode: SoftgramChatLocalCopyMode { get set }
}

public struct SoftgramChatLocalCopyAttachment: Equatable {
    public enum Status: String, Equatable { case saved, pending, unavailable, skippedKindDisabled, skippedSizeLimit, skippedLowSpace }
    public let kind: SoftgramChatLocalCopyAttachmentKind
    public let status: Status
    public let byteSize: Int64          // 0 unless saved
    public let mediaIndex: Int32        // index in the message's media list
}
public struct SoftgramChatLocalCopyMessage: Equatable {
    public let id: MessageId; public let timestamp: Int32; public let text: String; public let isIncoming: Bool
    public let authorId: PeerId?; public let threadId: Int64?
    public let attachments: [SoftgramChatLocalCopyAttachment]
    public let textBytes: Int64
    public let hasIncompleteAttachments: Bool
    public let archivedMessage: SoftgramArchivedMessage
}
public struct SoftgramChatLocalCopySpaceStatus: Equatable {
    public enum Reason: String, Equatable { case lowDeviceSpace, sizeLimitReached }
    public let needsSpaceAttention: Bool
    public let reason: Reason?
    public init(reason: Reason?)
    public static var none: SoftgramChatLocalCopySpaceStatus { get }
}

extension SoftgramChatLocalCopyStore {   // all synchronous, inside a transaction
    public static func messageCount(transaction: Transaction, peerId: PeerId) -> Int
    public static func messageIds(transaction: Transaction, peerId: PeerId) -> [MessageId]
    public static func message(transaction: Transaction, id: MessageId) -> SoftgramChatLocalCopyMessage?
    public static func messages(transaction: Transaction, peerId: PeerId, offset: Int = 0, limit: Int? = nil) -> [SoftgramChatLocalCopyMessage]
    public static func spaceStatus(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopySpaceStatus
}

// TelegramEngine.Messages (additive; forward 1:1 to the _internal_ functions with the account's postbox)
public func chatLocalCopyMessages(peerId: PeerId, offset: Int = 0, limit: Int? = nil) -> Signal<[SoftgramChatLocalCopyMessage], NoError>
public func chatLocalCopyMessageCount(peerId: PeerId) -> Signal<Int, NoError>
public func chatLocalCopySpaceStatus(peerId: PeerId) -> Signal<SoftgramChatLocalCopySpaceStatus, NoError>
public func retryChatLocalCopyAttachments(peerId: PeerId) -> Signal<Never, NoError>

// internal (@testable)
func softgramChatLocalCopyCapture(transaction: Transaction, postbox: Postbox, ids: [MessageId])
func softgramChatLocalCopyCapture(transaction: Transaction, postbox: Postbox, stored: [StoreMessage])   // only `.Id` messages
enum SoftgramChatLocalCopyCapture { static func capture(transaction:postbox:ids:); static func retryAttachments(transaction:postbox:peerId:) }
func _internal_chatLocalCopyMessages(postbox: Postbox, peerId: PeerId, offset: Int, limit: Int?) -> Signal<[SoftgramChatLocalCopyMessage], NoError>
func _internal_chatLocalCopyMessageCount(postbox: Postbox, peerId: PeerId) -> Signal<Int, NoError>
func _internal_chatLocalCopySpaceStatus(postbox: Postbox, peerId: PeerId) -> Signal<SoftgramChatLocalCopySpaceStatus, NoError>
func _internal_retryChatLocalCopyAttachments(postbox: Postbox, peerId: PeerId) -> Signal<Never, NoError>
enum SoftgramChatLocalCopySpaceProbe { static var freeSpaceOverride: ((String?) -> Int64?)?; static var reserveBytes: Int64 }
```
Existing step-A store API (`setPolicy`, `policy`, `ledger`, `adjustLedger`, `state`, `peerIdsWithCopy`, `enabledPeerIds`)
is unchanged. `SoftgramChatLocalCopyStore.setPolicy` additionally reconciles the status (section 7).

## 14. Building fixtures

Use `StateSyncTestCase` / `StateSyncFixture` (`Tests/StateSync`): `fixture.transaction { }`, `fixture.postbox`,
`fixture.seedPeers`, `fixture.storeMessage(...)` (writes a message WITHOUT calling the capture hook, Cloud namespace),
`fixture.eventually { }`. The fixture does not by itself simulate "incoming message" through the hooks; for black-box
tests of the hooks use the real path: the scripted server (`ScriptedServer.push` of `Api.Updates.updateNewMessage`,
`updateDeleteMessages` for a remote deletion, see existing replay tests such as `DifferenceCharacterizationTests`) with
`makeStateManager` (both targets run old and Lean paths), then assert the copy. For direct tests of the capture
function and everything below it, use the support helper added for this step:
**`Tests/StateSync/SoftgramChatLocalCopySupport.swift`**, `enum SoftgramChatLocalCopySupport` with:

```swift
static func setPolicy(_ fixture: StateSyncFixture, peerId: PeerId, _ policy: SoftgramChatLocalCopyPolicy)
static func makeFile(_ fixture: StateSyncFixture, fileId: Int64, bytes: Data?, declaredSize: Int64? = nil, mimeType: String = "application/octet-stream") -> TelegramMediaFile   // bytes nil = not downloaded
static func makeImage(_ fixture: StateSyncFixture, imageId: Int64, bytes: Data?) -> TelegramMediaImage
@discardableResult static func store(_ fixture: StateSyncFixture, peerId: PeerId, namespace: Int32 = Cloud, id: Int32, timestamp: Int32, authorId: PeerId?, text: String, incoming: Bool = true, media: [Media] = [], attributes: [MessageAttribute] = [], flags: StoreMessageFlags = [], tags: MessageTags = []) -> MessageId   // no capture
static func capture(_ fixture: StateSyncFixture, ids: [MessageId])           // calls the single capture function in a transaction
static func deleteFromHistory(_ fixture: StateSyncFixture, ids: [MessageId]) // local/remote deletion effect on history
static func messages(_ fixture: StateSyncFixture, peerId: PeerId, offset: Int = 0, limit: Int? = nil) -> [SoftgramChatLocalCopyMessage]
static func count(_ fixture: StateSyncFixture, peerId: PeerId) -> Int
static func state(_ fixture: StateSyncFixture, peerId: PeerId) -> SoftgramChatLocalCopyState?      // policy + ledger
static func spaceStatus(_ fixture: StateSyncFixture, peerId: PeerId) -> SoftgramChatLocalCopySpaceStatus
static func waitForAttachments(_ fixture: StateSyncFixture, peerId: PeerId, timeout: Double = 15.0, file:line:)
static func attachmentDirectoryRoot(_ fixture: StateSyncFixture) -> String
static func overrideFreeSpace(_ bytes: Int64?)   // reset with nil in tearDown
static func setSpaceReserve(_ bytes: Int64)
```
Tips: store the file bytes through `makeFile(bytes:)` BEFORE capture (the resource must be complete in the MediaBox
when the capture hook runs); a declared size that differs from the stored length must give `.unavailable`; for the
size-limit cases use `policy.limit = .bytes(n)`; low space via `overrideFreeSpace(100)` with `setSpaceReserve(0)` and a
non-empty file. Remember the date limit compares `message.timestamp`. Secret-chat peer ids: `PeerId(namespace:
Namespaces.Peer.SecretChat, id: ...)`.

## 15. Suggested test matrix

Policy: legacy payloads (with or without `backfillsHistory`, true or false, enabled) decode to ON; mode getter/setter table; encode/decode round trip.
Capture: disabled/never-configured peer -> no records, no ledger, no catalog entry; enabled -> incoming, outgoing,
service message, text with entities, reply/forward metadata; idempotency (twice in one call, twice in two calls);
date limit (text too, boundary inclusive, pinned override); size limit (text kept, attachment skipped, status set,
raising the limit clears it via `setPolicy`); kind toggle (text kept, `.skippedKindDisabled`, not incomplete); low
space (status, text kept, then clearing after a later successful copy and via setPolicy); unavailable (not downloaded,
wrong declared size) and then retry after the bytes arrive; attachment bytes in ledger per kind; deletion of the
message / `.off` mode / restart (new messages after deletion append to same copy: count, order); ordering across
timestamps/namespaces/ids and buckets (ids across multiple 1024 ranges); offset/limit; observers (message list, count,
status); protected messages skipped; secret chat captured under its peer id; non-secret `Local` namespace ignored;
edit refresh (newer edit updates text and `textBytes` ledger delta; equal/older ignored); end-to-end through the
scripted server on both targets (new message pushed -> copy; remote deletion -> copy stays); collection -1 untouched;
existing archive inventory unaffected (a copy with attachments adds nothing to `SoftgramArchiveInventory`).
