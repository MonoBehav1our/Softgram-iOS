# Contract: the general pool, secret chats and "Delete for companion" (step I, 2026-12-07)

Audience: an independent test author who will NOT read the implementation. Module TelegramCore, `@testable import
TelegramCore`. Builds on step C1/E/G contracts; everything not listed here is unchanged. Nothing here was built or run
when written (the implementer was not allowed to run Bazel); every claim comes from reading the code.

## 1. Product model

1. GENERAL POOL (`State/SoftgramMessageArchive.swift`, item-cache collection -1, key `deletedKey(peer)`; shown inline in the
   live chat with the "deleted" mark through `TelegramEngine.Messages.softgramArchivedMessages(peerId:)`):
   - passive routes (the other side deletes, remote clear, self-destruct timer, discarded secret chat, notifications) are
     saved ONLY while the global switch `ShadowStorageSettings.isEnabled(.deletedMessages)` is on (default on);
   - "Delete for companion" is an explicit user action: it ALWAYS saves, regardless of that switch;
   - own plain "Delete for me" / "Delete for everyone" in a CLOUD chat are not saved (unchanged official behaviour);
   - SECRET chats: every deletion route (own manual delete, other side's delete, timer, clear, removal/discard) is saved
     under the passive rule (global switch). The old secret-chat switch `ShadowStorageSettings.secretChats` (default false)
     does NOT gate anything of this; the old encrypted vault (`SoftgramSecretChatArchive`) is untouched and independent;
   - "Save edit history" (`.editHistory`) stays a separate switch for revisions.
2. PER-CHAT LOCAL COPY (steps A-H): unchanged; when a chat has an enabled copy, deleted messages are additionally in it.

## 2. Pool for secret chats: what changed

Records are `SoftgramArchivedMessage` keyed by the SECRET peer id with the ORIGINAL id (namespace `SecretIncoming` or
`Local`), under the same keys as cloud records (`deletedKey(secretPeer)`, archive index, suppression marker).

- `SoftgramMessageArchive.allowsMessage` accepts a message whose id is a secret-chat id (`isSecretMessageId`: peer
  namespace `SecretChat` and message namespace `SecretIncoming`/`Local`) as well as Cloud; `incomingOnly` is false for the
  deletion path, so own outgoing messages are kept. `.CopyProtected` and `RestrictedContentMessageAttribute` still refuse.
  Non-empty text, or any media, is still required (service messages are not saved).
- `allowsContent(attributes:media:isSecretChat:)`: for a secret chat the timer attributes
  (`AutoremoveTimeoutMessageAttribute`, `AutoclearTimeoutMessageAttribute`, ephemeral ones) do NOT exclude the message, and
  any media except `TelegramMediaAction` is allowed (unsupported media records the message as media-incomplete). Timer
  attributes are not stored in the record (metadata whitelists attributes).
- `allowsPeer`: a `TelegramSecretChat` is allowed (also for the read side `SoftgramMessageArchive.observe`, i.e. the
  inline display and `softgramArchivedMessages(peerId: secret)`).
- Media bytes: `SoftgramShadowMedia` capture/restore for secret chats no longer requires an encrypted media file
  (`requireEncryption: false`); no vault key is needed. Only resources completely in the media cache at the time of the
  deletion are saved; anything else leaves the record `isMediaIncomplete == true` (never fabricated). View-once/ephemeral media
  that is already gone is therefore incomplete; text and metadata are always saved.
- `softgramArchiveReceivedDeletions(transaction:ids:postbox:force:)`: new parameter `force: Bool = false`. With `force`
  the global "Save deleted messages" switch is not consulted. Everything else (suppression, existing media state kept) as before.
- `SoftgramArchivedMessage.displayId` (internal): the id in the synthetic `SoftgramArchived` namespace. Equal to `id.id`
  except for own outgoing secret messages (namespace `Local`) whose displayId is `id.id | 0x4000_0000`, so incoming and
  outgoing secret messages with the same numeric id never collide inline. `restoredMessage()`, `softgramRemoveArchivedMessage`
  and `softgramPrepareArchivedMessage(id:stableId:)` use it (matching `displayId == id.id && stableId == stableId`).
- UI: `ChatHistoryListNode` no longer excludes secret chats when it loads `softgramArchivedMessages` for the inline display.
  The inline merge (`ChatHistoryEntriesForView`) shows an archived record only when its original id is not in the live view
  (full id compare including namespace) and the usual earlier/later-history timestamp rules hold. (There is no `.suffix(80)`
  anywhere in the current code.)

## 3. Every secret-chat deletion route and its exact hook

One function does the work: `SoftgramSecretChatCopyPreservation.preserve(transaction:postbox:ids:forcePool:)` (default
`forcePool: false`) and `preserveAll(transaction:postbox:peerId:forcePool:)`. `preserve`: (1) pool: calls
`softgramArchiveReceivedDeletions(... force: forcePool)` for the secret ids (message must exist in the Postbox now);
(2) copy: for each secret peer with an enabled policy, C1 capture + `retryAttachments(only:)` as in step G. It never
deletes. Ids of non-secret peers are ignored. The pool step needs NO copy and NO secret switch.

| Route | Where (call chain) | Pool gating |
|---|---|---|
| Self-destruct / read-timer expiry | `Account.swift` starts `managedAutoremoveMessageOperations` (isRemove true and false) -> `ManagedAutoremoveMessageOperations.swift` timer fires -> `preserve(ids: [message.id])` -> `_internal_deleteMessages` | passive (switch) |
| Own delete of a message (context menu "Delete for me" / "Delete for <Name>") | `ChatControllerAdminBanUsers.swift presentDeleteMessageOptions` -> `beginDeleteMessagesWithUndo` -> `engine.messages.deleteMessagesInteractively` -> `_internal_deleteMessagesInteractively` -> `deleteMessagesInteractively(transaction:...)` (`DeleteMessagesInteractively.swift`): queues the secret `deleteMessages` operation for the peer (BOTH menu choices do this in a secret chat) then `preserve(ids)` then `_internal_deleteMessages` | passive (switch) |
| Own clear history | `_internal_clearHistoryInteractively`, secret branch: `preserveAll` before `_internal_clearHistory` | passive |
| Leave/remove the secret chat | `_internal_removePeerChat` secret branch: `preserveAll` before the history clear | passive |
| Other side deletes messages | `StateReplay+Finalize processAddedSecretMessages` -> `processSecretChatIncomingDecryptedOperations(... postbox:)` action `.deleteMessages`: `preserve(filtered ids)` before `_internal_deleteMessages` | passive |
| Other side clears history | same function, action `.clearHistory`: `preserveAll` | passive |
| Other side discards AND removes the chat (`encryptedChatDiscarded` with the removal flag) | `ReplayContext.applyUpdateSecretChat` -> `updateSecretChat(... postbox:)` (new optional `postbox: Postbox? = nil`): `preserveAll` before `_internal_clearHistory` (NEW; was a documented gap) | passive |
| Delete for companion in a secret chat | `SoftgramDeleteForCompanionAccountExecutor.prepareDeletion` (secret branch): `preserve(ids, forcePool: true)` then `deleteMessagesInteractively(type: .forEveryone)` in the same transaction | ALWAYS (forced) |

Why nothing was saved before (found by tracing; not reproduced on a device):
1. The only secret saving code was the per-chat COPY net (needs an enabled policy) and the old vault (needs the secret switch
   that is off by default AND a keychain key, only wired in the timer route). Neither is the "general pool".
2. The pool writer `softgramArchiveReceivedDeletions` was never called for a secret chat anywhere: the callers are cloud
   difference/replay paths, and it itself refused secret chats three times (`allowsMessage`: Cloud namespace only;
   `allowsPeer`: not user/group/channel; `allowsContent`: timer attributes) and the reader (`observe`) filtered the peer.
3. The inline display skipped secret chats (`ChatHistoryListNode`: `peerId.namespace != SecretChat` around
   `softgramArchivedMessages`).
4. Secret media copy demanded an encrypted media reader (`requireEncryption: true`), which a plain cache file never is.
5. The step G delete-for-companion on a secret peer needed a settings screen (the copy settings), which is why "Delete for
   companion" appeared to do nothing in a secret chat; it also ran only after enabling a copy.

## 4. "Delete for companion" (any chat)

UI (`TelegramUI/Sources/Chat/ChatControllerSoftgramDeleteForCompanion.swift`, `ChatControllerAdminBanUsers.swift`):
- Entry visible only when `softgramDeleteForCompanionAvailability != .off` and `SoftgramDeleteForCompanion.canOffer(...)`;
  server step additionally needs `.on` (double gate unchanged).
- NO settings screen. A short alert "Delete for Companion?" (text says the message is deleted for everyone and stays visible
  to the user, marked deleted, and in Shadow Storage), buttons Cancel / Delete. Then the loading overlay (cancellable until
  the stage 4 commit), then the result alert ("Kept in Shadow Storage" / failure text).
- Menu order, top to bottom, in the context menu AND the alert: [cancel sending, if any], "Delete for me" (local),
  "Delete for me and <Name>" / "Delete for everyone" (global), "Delete for Companion". Never reordered.
- The second stage 4 entry "Delete for everyone and keep local copy" in `ChatControllerOpenMessageContextMenu.swift` was
  REMOVED; the delete sheet entry is the only preserve-and-delete entry. (`confirmAndPrepareShadowDeletion`/
  `prepareShadowDeletion` remain as unused private code.)

Engine: `TelegramEngine.Messages.deleteMessagesForCompanion(peerId:messageIds:) -> Signal<SoftgramDeleteForCompanion.Phase, NoError>`
(NEW overload; the policy overload with `policy:` is unchanged and still tested). Implemented by
`softgramRunDeleteForCompanionPooled(executor:peerId:messageIds:serverDeleteEnabled:)`:
- not eligible (`isEligibleSelection` false, empty, duplicates) -> exactly `.failed(.notEligible)`, no executor call;
- phases: `.preservingCopy`; `executor.preservePool(peerId:messageIds:)` emits ONE verdict (first only); then
  `.durable` -> `.copyDurable` then (server gate true) the deletion phases, or (gate false) `.previewFinished`;
  `.pending` -> `.failed(.copyNotDurable(.timedOut))`; `.notDurable(p)` -> `.failed(.copyNotDurable(p))`;
  an executor that completes without a verdict -> `.failed(.copyNotDurable(.timedOut))`.
- NO `applyPolicy` call, NO `.applyingPolicy` phase, the peer's policy is never changed or created.
- The deletion phases are the same as in the policy flow (shared private function): cloud `prepareDeletion` result
  `.queued(id)` -> `.deleting(id,0,total)` then the stage 4 status phases; `.failed` -> `.failed(.preparationFailed)`;
  secret peer: `.queued` -> `.completed(operationId)` immediately.
- `SoftgramDeleteForCompanionExecutor` has a new requirement `preservePool(peerId:messageIds:)` with a protocol-extension
  default returning `.single(.durable)`, so existing fakes compile. Production implementation: for a SECRET peer every
  attachment (primary resource of any described image/file) that is not completely cached is downloaded first (best effort,
  120 s each; a failure only leaves the pool record media-incomplete); then, only when the peer has an ENABLED local copy, the
  existing `preserveCopy` runs under the copy's own policy (kind toggles, limits; unavailable attachments or low space refuse
  the deletion with the existing `copyNotDurable` failures). A peer without a copy yields `.durable` right away. For cloud peers
  the pool record and its media are produced by the stage 4 preparation (`prepareShadowDeletion`, not gated by the switch).
- Cloud result: the message disappears for everyone after the stage 4 acknowledgement; the record in the pool is shown inline.
  Secret result: pool record written (forced) and copy updated, secret `deleteMessages` operation queued, message leaves the
  live history immediately; the pool record shows it inline with the deleted mark.
- Own cloud "Delete for everyone" / "Delete for me" do not touch the pool (no code change there).

## 5. Edit history of messages in a per-chat copy

- `State/SoftgramChatLocalCopyRevisions.swift` (new, additive; the viewer file is untouched).
- Storage: item-cache collection -3, key `shadow.copy.v1.rev.<peer>.<namespace>.<id>` = array of
  `{ date: Int32, message: SoftgramArchivedMessage }` (the version that was REPLACED). Written by
  `SoftgramChatLocalCopyCapture.refreshEdited` (C1): when a later capture of an already copied message has a newer edit date and
  the same media, the old record content is appended with `date = record.editDate ?? record.message.timestamp` (idempotent per
  date), then the record is updated to the new text as before. Not gated by "Save edit history" (the copy is a full mirror).
  Messages edited before they were copied have no earlier versions here (nothing observed them).
- Public API:
  ```swift
  public struct SoftgramChatLocalCopyRevision: Equatable { public let date: Int32; public let text: String; public let entities: [MessageTextEntity] }
  TelegramEngine.Messages.chatLocalCopyMessageRevisions(peerId: PeerId, namespace: MessageId.Namespace, id: MessageId.Id) -> Signal<[SoftgramChatLocalCopyRevision], NoError>
  ```
  Earlier versions, NEWEST FIRST; the current version is the copy record itself and is not included. Empty for a message never
  edited since it was copied or not in the copy. Re-emits when a version is added (observes the key). Entities come from the stored
  version's `TextEntitiesMessageAttribute`.
- Not done: revisions of the pool records of secret chats (secret chats cannot be edited).

## 6. Fixtures for black-box tests

- Secret peer: `PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(n))`; the peer must exist
  in the transaction as a `TelegramSecretChat` (else `allowsMessage` is false); store messages with
  `SoftgramChatLocalCopySupport.store` or `StateSyncFixture` in namespace `SecretIncoming` (flags `.Incoming`) or `Local`.
- Pool read: `SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(secretPeer)))`.
- Switch: `ShadowStorageSettings.setEnabled(.deletedMessages, enabled: false)` -> after `preserve(... forcePool: false)` NO record;
  `preserve(... forcePool: true)` -> record; reset the switch at the end of the test. `ShadowStorageSettings.secretChats` stays
  false in all of these tests and must not change the outcome.
- Checks (each with and without an enabled copy policy for the peer): timer expiry hook (`preserve` then `_internal_deleteMessages`)
  leaves a record with the original id and text, `isIncoming` per the flag; a message with `AutoremoveTimeoutMessageAttribute`
  is saved; a `.CopyProtected` message is not; empty text without media is not; an own `Local` message and an incoming
  `SecretIncoming` message with the same numeric id are two records with different `displayId`; deleteMessagesInteractively on a
  secret message leaves a record and the live message gone; `processSecretChatIncomingDecryptedOperations(... postbox:)` with a
  `.deleteMessages` action and with `.clearHistory` leave records; `preserveAll` saves every message of the chat.
- Delete for companion: `FakeDeleteExecutor` of `SoftgramDeleteForCompanionContractTests` with `softgramRunDeleteForCompanionPooled`:
  expected phase sequences from section 4 (`preservePool` fake verdicts durable/pending/notDurable/no verdict; serverDeleteEnabled
  true/false; secret peer with `.queued` -> `.copyDurable`, `.completed`); `applyPolicy` of the fake is never called.
- Revisions: capture a message, edit it (same media, newer `EditedMessageAttribute` date) and capture again; the accessor returns
  the old text newest first; a second edit gives two entries; an unedited or unknown id gives `[]`.

## 7. Not verified / honest limits

- Nothing was compiled or run. Real-device behaviour of the secret routes (timer expiry in particular, which needs real time and
  the account's managed operation) is confirmed only by reading the call chain.
- A secret message deleted before it exists in the Postbox (or whose media was purged earlier, e.g. view-once) cannot be saved.
- Pool media of a secret chat is a plain copy in the shadow media directory (no encryption at rest, as decided).
- The inline display of secret-chat archive items, their context menu and "Delete local copy" were not exercised.
- Existing tests that assumed secret media capture requires encryption (none found by search) would need updating.
