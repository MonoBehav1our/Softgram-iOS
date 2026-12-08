# Contract: secret chats and the per-chat local copy (step G, 2026-12-07)

Audience: an independent test author who will NOT read the implementation. Background: step C1
(`step-c1-chat-local-copy-capture.md`, capture), C2 (backfill), E (`step-e-delete-for-companion.md`), F, and the design doc
(`docs/shadow-storage-local-copies-design.md`, decision 6: secret chats behave like other chats immediately). Module
TelegramCore, `@testable import TelegramCore`. Everything not listed here is unchanged from those contracts.

## 1. Why this step exists (reported on a real device)

(a) With the copy enabled for a secret chat, deleted messages were not in the copy; (b) self-destruct (auto-delete timer)
messages vanished from the chat and were not kept; (c) there was no "Delete for companion" in a secret chat; (d) what
happens to the copy when a secret chat is gone / restarted. Findings:

- Capture of NEW messages at arrival/delivery already existed and is correct (hooks of C1: `processAddedSecretMessages`,
  `ManagedSecretChatOutgoingOperations` send and standalone send). Policy and records are keyed by the SECRET chat peer id
  (`PeerId.namespace == Namespaces.Peer.SecretChat`), never by the cloud user id. Secret chats are not "copy protected"
  for capture (the cloud `CopyProtected` flag / peer flag never applies to them).
- Cause of (a): a secret chat has no server history, so C2's backfill finished "complete" immediately and NOTHING copied the
  messages already in the local history when the copy was enabled; and every deletion path removed local messages without
  a pre-delete capture. A copy turned on after messages existed stayed empty (service messages and only later arrivals
  appear), and attachments that were not downloaded at arrival (secret media is fetched on demand) were recorded
  `.unavailable` and never retried before the purge.
- Cause of (b): the self-destruct expiry (`ManagedAutoremoveMessageOperations`) deleted the message with
  `_internal_deleteMessages` (which also force-removes the secret media cache) with no copy step except the OLD vault
  archive, which is off by default and not part of the per-chat copy.
- Cause of (c): `SoftgramDeleteForCompanion.canOffer` and the flow's own eligibility guard accepted cloud peers and Cloud
  namespace ids only.

## 2. New rules

### 2.1 Pre-delete preservation (secret chats only)

`SoftgramSecretChatCopyPreservation` (internal, `State/SoftgramSecretChatCopyPreservation.swift`):

```swift
enum SoftgramSecretChatCopyPreservation {
    static let namespaces: [MessageId.Namespace]            // [SecretIncoming, Local]
    static func preserve(transaction: Transaction, postbox: Postbox, ids: [MessageId])
    static func preserveAll(transaction: Transaction, postbox: Postbox, peerId: PeerId)
    static func sweepLocalHistory(transaction: Transaction, postbox: Postbox, peerId: PeerId)
    static func localMessageIds(transaction: Transaction, peerId: PeerId) -> [MessageId]
}
```

- `preserve`: for ids whose peer is a secret chat AND whose copy is enabled (`enabledPolicy != nil`): run the C1 capture
  for those ids (idempotent; policy date limit, kind toggles, size limit, protected/unsent rules unchanged), then
  `retryAttachments(only: ids)`, which re-decides and re-schedules every non-saved attachment of those messages (media that
  was downloaded since arrival is hard-linked on the MediaBox data queue BEFORE the purge queued after the call). Ids of
  other peers, and secret peers without an enabled copy, are ignored (no records, no ledger, no catalog entry written).
- `preserveAll`: the same for every message the secret chat holds locally (namespaces `SecretIncoming` and `Local`).
- `sweepLocalHistory`: capture of the whole local history of an enabled secret chat (no retry pass). Idempotent.
- Nothing here removes anything. A message deleted before it exists in the Postbox cannot be preserved; text is always
  preserved when the copy is enabled and the date limit allows it. Attachments that cannot be copied (resource not
  completely in the cache, declared size differs, copy failed) are recorded honestly as `.unavailable` and shown as
  incomplete; no bytes are fabricated. Ephemeral/view-once media that has already been purged is therefore `.unavailable`.

Call sites (the deletion paths; test through them with a stored secret message plus an enabled policy):

| Path | Hook |
|---|---|
| Self-destruct / read-timer expiry of a secret message (`managedAutoremoveMessageOperations`, both timer tags) | `preserve([message.id])` before `_internal_deleteMessages` |
| Local "delete for me"/"delete for everyone" in a secret chat (`deleteMessagesInteractively`) | `preserve(all ids)` before the local delete (and before the secret `deleteMessages` operation is applied locally) |
| Clear history in a secret chat (`_internal_clearHistoryInteractively`, secret branch) | `preserveAll` before the clear |
| Removing/terminating a secret chat (`_internal_removePeerChat`, secret branch) | `preserveAll` before the history clear |
| Peer deletes messages (`processSecretChatIncomingDecryptedOperations`, action `deleteMessages`) | `preserve(filtered ids)` |
| Peer clears history (same function, action `clearHistory`) | `preserveAll` |
| Copy set to `.full` (`_internal_setChatLocalCopyPolicy`, i.e. `engine.messages.setChatLocalCopyPolicy`) for a secret peer | `sweepLocalHistory` in the same transaction as the policy write |
| C2 backfill runner, secret peer, mode `.full` | `sweepLocalHistory` each time the runner visits the peer, then phase `complete` as before |

`processSecretChatIncomingDecryptedOperations(encryptionProvider:mediaBox:transaction:peerId:postbox:)` gained the last
parameter `postbox: Postbox? = nil`; with nil there is no pre-delete preservation (the production caller passes it).
The discarded-by-peer path (`updateSecretChat`, `encryptedChatDiscarded` with removal) is NOT hooked (gap, see 6).

Mode semantics for secret chats (step K: append only removed; ON = `.full`): an ON copy copies messages arriving/sent while
enabled, plus any message that is about to be deleted while the copy is enabled (the pre-delete net above, so a message that
existed before enabling is kept when it is deleted afterwards), and additionally copies the existing local history at once. `.off` copies nothing and the
net is inactive (`enabledPolicy == nil`).

### 2.2 Delete for companion in secret chats

- `SoftgramDeleteForCompanion.canOffer(peerId:accountPeerId:messageIds:)`: non-empty, unique, `peerId != accountPeerId`, and
  - cloud user/group/channel peer: every id has `peerId == peerId` and namespace `Cloud` (unchanged);
  - secret chat peer (NEW): every id has `peerId == peerId` and namespace `SecretIncoming` or `Local` (mixing both is
    allowed); a Cloud-namespace id on a secret peer is NOT eligible;
  - any other peer namespace (`Empty`, ...): false.
  Internal helper `SoftgramDeleteForCompanion.isEligibleSelection(peerId:messageIds:)` is the shared rule (no account/
  uniqueness checks). `softgramRunDeleteForCompanion` uses it, so an ineligible selection still emits exactly
  `.failed(.notEligible)` and calls the executor never.
- The flow for a secret chat: `.applyingPolicy` -> `.preservingCopy` -> (verified durable) `.copyDurable` -> the server-side
  step. The double gate is unchanged: with `softgramDeleteForCompanionAvailability != .on` (or the runner's
  `serverDeleteEnabled == false`) the flow ends with `.previewFinished` after the copy and nothing is deleted; the
  account executor's `prepareDeletion` additionally refuses with `SoftgramDeleteForCompanion.disabledReason` when its own
  gate is closed.
- The server-side step for a secret peer (production executor `SoftgramDeleteForCompanionAccountExecutor.prepareDeletion`):
  there is no stage 4 snapshot/journal/outbox/acknowledgement. In one Postbox transaction it calls
  `deleteMessagesInteractively(... type: .forEveryone ...)`, which queues the secret-chat `deleteMessages` operation to the
  peer and removes the messages locally, and returns `.queued(operationId: "secret.<uuid>")`. The runner maps
  `.queued` for a secret peer directly to `.completed(operationId:)` (no `.deleting`, no status observation) and finishes.
  Honest limit: "completed" for a secret chat means "deleted locally and queued for delivery to the companion", because a
  secret chat has no server-side delete acknowledgement the app can observe.
- The copy-first guarantees of step E apply unchanged (the same `preserveCopy`: downloads of undownloaded media with the
  120 s timeout, capture, retry, settle verdict; unavailable attachments / low space refuse the deletion with the existing
  `.failed(.copyNotDurable(...))`). Secret media that cannot be fetched makes the action refuse; the user can still use plain
  delete for everyone.
- The message-menu code in TelegramUI needs no change: it already offers the entry when `canOffer` is true and the
  available options contain `.deleteGlobally` (secret chats always get it) or `.unsendPersonal`.
- The chat-level companion action (`SoftgramDeleteChatForCompanion.canOffer(peerId:accountPeerId:)`) is NOT changed: secret
  chats stay ineligible there (unchanged test).

### 2.3 One continuous copy per peer, restarted secret chats, overview

- A secret chat has its own peer id (`Namespaces.Peer.SecretChat`, id = the secret chat id). A restarted/new secret chat with
  the same person is a NEW peer id: it has its own policy, ledger, catalog entry and copy; copies are NOT merged. The old
  copy stays under the old peer id and remains listed in Shadow Storage after the chat is deleted or discarded (deleted
  secret chats are removed from the chat list, the copy keeps its records and attachment files; `hasLiveDialog == false`).
- The old copy is never shown inside a live chat: the chat history reads Postbox only. If a peer id returns (cloud chats),
  its copy is shown only by the Shadow Storage viewer; nothing in this step changes that.
- Overview (`chatLocalCopyOverview` / `SoftgramChatLocalCopyOverview.build`, unchanged): a secret peer with an enabled policy
  is listed even when it has captured nothing, with `messageCount == 0`, `totalBytes == 0` and `isRecording == true`; the
  overview never hides such a row and never invents messages. `textBytes` in the ledger equals the sum of the
  records' `textBytes` (including service messages such as "timer changed", which are real messages).

## 3. Unchanged edge cases that matter here

- Policy off/never configured: no capture, no sweep, no pre-delete record, no catalog entry.
- Date limit: applies to messages (text too); pinned override beats it; pre-delete preservation honours it like any capture.
- Secret attachments use `requireEncryption: false` (no vault, no separate encryption); the old per-account vault archive
  (`ShadowStorageSettings.secretChats`) is independent and untouched.
- Local-namespace messages of non-secret peers are never captured (C1) and never preserved here.
- Idempotency: preserving/sweeping a message that is already in the copy changes nothing (same record, count, ledger).

## 4. Public / internal API summary

```swift
// public, behaviour changed
SoftgramDeleteForCompanion.canOffer(peerId: PeerId, accountPeerId: PeerId, messageIds: [MessageId]) -> Bool
// internal (@testable)
SoftgramDeleteForCompanion.isEligibleSelection(peerId: PeerId, messageIds: [MessageId]) -> Bool
SoftgramSecretChatCopyPreservation.preserve / preserveAll / sweepLocalHistory / localMessageIds   // section 2.1
processSecretChatIncomingDecryptedOperations(encryptionProvider:mediaBox:transaction:peerId:postbox: Postbox? = nil)
```
Storage keys and formats are those of C1/step A (collection -3, `shadow.copy.v1.*`); step G adds no keys.

## 5. How to build fixtures

Use `StateSyncFixture` and `SoftgramChatLocalCopySupport` (see step C1 section 14).
- Secret peer: `PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(n))`.
- Store with `SoftgramChatLocalCopySupport.store(fixture, peerId: secret, namespace: Namespaces.Message.SecretIncoming
  (or Local), id:..., ...)` (no capture), enable with `setPolicy(...)` (use `mode = .full`).
- Pre-delete tests: call `SoftgramSecretChatCopyPreservation.preserve(transaction:postbox:ids:)` inside
  `fixture.transaction { }` then `deleteFromHistory` (or `_internal_deleteMessages`), then read the copy with
  `SoftgramChatLocalCopySupport.messages`, `waitForAttachments` for media (store the file bytes BEFORE, with
  `makeFile(bytes:)`; bytes nil -> `.unavailable`).
- Self-destruct end-to-end needs the timer manager and real time; cover it through the hook function plus
  `_internal_deleteMessages` instead.
- Sweep: store several secret messages, set the policy `.full` through `SoftgramChatLocalCopyStore.setPolicy` THEN call
  `SoftgramSecretChatCopyPreservation.sweepLocalHistory` (the engine accessor, `_internal_setChatLocalCopyPolicy(postbox:peerId:policy:)`,
  does both in one transaction; it is the way to test the wiring).
- Delete for companion on a secret chat: `FakeDeleteExecutor` of `SoftgramDeleteForCompanionContractTests` with the
  secret peer; `canOffer` truth table: (secret, SecretIncoming/Local ids) true, (secret, Cloud ids) false, (secret, mixed
  Cloud+Secret) false, (Empty peer, any) false, selection containing the account peer id false, duplicates false, empty false.
  With a secret peer and `serverDeleteEnabled: true` the fake's `prepareDeletion` returning `.queued(operationId: "x")`
  must produce `.copyDurable` then `.completed(operationId: "x")` and no `.deleting`; with `serverDeleteEnabled: false`
  the flow ends with `.previewFinished` and `prepareDeletion` is never called.

## 6. Not done / unverified (honest list)

- No test ran against a real secret chat or a real timer; the incoming/outgoing capture hooks and the expiry hook were
  verified by reading only. The root cause of the reported empty copies is established by analysis (nothing copied
  pre-existing history; no pre-delete capture), not by reproducing it on the device.
- `updateSecretChat` (the other side discards the chat and requests removal) does not preserve first: messages not yet in the
  copy are lost at that moment. Messages that arrived while the copy was enabled are already in it.
- Secret media is not fetched proactively; only what is in the cache at capture/retry time is saved.
- Viewing a deleted secret chat's copy in the Shadow Storage UI (SettingsUI, another agent's area) was not examined here.
- "Delete for companion" completion in a secret chat is local+queued, not server-acknowledged (section 2.2).
