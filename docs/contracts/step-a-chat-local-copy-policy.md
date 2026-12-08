# Contract: per-chat local copy policy, size ledger and persistence (step A, revised 2026-12-07)

Audience: a test author who must NOT read the implementation (`SoftgramChatLocalCopyPolicy.swift` and the four
`TelegramEngine.Messages` accessors). Everything a black-box test needs is here. Design background:
`docs/shadow-storage-local-copies-design.md` (user decisions 4, 10). Module: TelegramCore (`@testable import TelegramCore`
gives access to the `internal` items marked "internal" below).

## 1. Purpose and user-visible meaning

A **local copy** ("Keep downloaded") is a per-chat, user-enabled durable mirror of a chat. This step contains only the
decision rules, the persisted per-chat settings (the **policy**), and a per-chat size accounting record (the
**ledger**). Nothing here deletes, downloads or shows anything: a future backfill/capture component and a future chat
settings panel will call it. The user's choices per chat:

- enabled or not (default: NOT enabled);
- a limit: none, a size limit in bytes, or a date limit ("keep everything from this date on");
- seven attachment-kind toggles (photos, videos, files, voice/round video, audio, stickers/GIFs, other);
- a "pinned override" toggle.

Overall semantics, which every decision function implements:

1. **Disabled copy saves nothing**, not even pinned messages.
2. **Date limit applies to EVERYTHING** (user decision 10): a message dated before the limit date is not saved at all,
   text and metadata included, and all its attachments are skipped. (The earlier "text is always saved" rule is
   withdrawn.) The boundary is inclusive: `messageDate == limitDate` is saved, `messageDate < limitDate` is skipped.
3. **Size limit applies to attachments only.** Text and metadata of an enabled copy are never refused because of a size
   limit (this is why there is no size rule in the message-level decision).
4. **Kind toggles apply to attachments only.** The message-level decision ignores them.
5. **Pinned override** (decision 4): if the policy's `pinnedOverride` is true AND the message is pinned (pinned for both
   sides OR pinned only for me; the caller passes one boolean `isPinned` and the policy does not distinguish), then the
   message and its attachments ignore the kind toggles, the size limit AND the date limit. Pinned messages with
   `pinnedOverride == false` get no special treatment. The override never beats "disabled".
6. **Nothing is ever erased because of a limit.** Changing, tightening or removing a limit, or turning a copy off,
   changes only what FUTURE capture saves. Data already stored (and ledger entries) stays; copies are cleaned only by
   the user's hand. No function in this contract deletes anything except by explicit ledger arithmetic (section 6).

## 2. Types and public API (declarations only)

```swift
public enum SoftgramChatLocalCopyAttachmentKind: String, Codable, CaseIterable, Equatable {
    case photo
    case video
    case file
    case voiceOrRoundVideo
    case audio
    case stickerOrGif
    case other
    public static func classify(_ media: Media) -> SoftgramChatLocalCopyAttachmentKind?
}

public enum SoftgramChatLocalCopyLimit: Codable, Equatable {
    case none
    case bytes(Int64)
    case fromDate(Int32)
    public init(from decoder: Decoder) throws
    public func encode(to encoder: Encoder) throws
}

public enum SoftgramChatLocalCopySkipReason: Equatable {
    case disabled
    case kindDisabled
    case olderThanDate
    case sizeLimitReached
}

public enum SoftgramChatLocalCopyDecision: Equatable {
    case save
    case skip(SoftgramChatLocalCopySkipReason)
}

public struct SoftgramChatLocalCopyPolicy: Codable, Equatable {
    public var enabled: Bool
    public var limit: SoftgramChatLocalCopyLimit
    public var savePhotos: Bool
    public var saveVideos: Bool
    public var saveFiles: Bool
    public var saveVoiceAndRoundVideo: Bool
    public var saveAudio: Bool
    public var saveStickersAndGifs: Bool
    public var saveOther: Bool
    public var pinnedOverride: Bool
    public init(enabled: Bool = false, limit: SoftgramChatLocalCopyLimit = .none, savePhotos: Bool = true, saveVideos: Bool = true, saveFiles: Bool = true, saveVoiceAndRoundVideo: Bool = true, saveAudio: Bool = true, saveStickersAndGifs: Bool = false, saveOther: Bool = true, pinnedOverride: Bool = false)
    public static var defaultValue: SoftgramChatLocalCopyPolicy { get }
    public init(from decoder: Decoder) throws
    public func saves(kind: SoftgramChatLocalCopyAttachmentKind) -> Bool
    public func decideMessage(messageDate: Int32, isPinned: Bool) -> SoftgramChatLocalCopyDecision
    public func decideAttachment(kind: SoftgramChatLocalCopyAttachmentKind, byteSize: Int64?, messageDate: Int32, isPinned: Bool, storedBytes: Int64) -> SoftgramChatLocalCopyDecision
}

public struct SoftgramChatLocalCopyLedger: Codable, Equatable {
    public private(set) var textBytes: Int64
    public private(set) var attachmentBytes: [String: Int64]   // keyed by the kind's rawValue
    public private(set) var revision: Int64
    public init(textBytes: Int64 = 0, attachmentBytes: [SoftgramChatLocalCopyAttachmentKind: Int64] = [:], revision: Int64 = 0)
    public init(from decoder: Decoder) throws
    public func encode(to encoder: Encoder) throws
    public func bytes(for kind: SoftgramChatLocalCopyAttachmentKind) -> Int64
    public var breakdown: [SoftgramChatLocalCopyAttachmentKind: Int64] { get }
    public var totalBytes: Int64 { get }
    public mutating func adjust(textBytes delta: Int64)
    public mutating func adjust(kind: SoftgramChatLocalCopyAttachmentKind, bytes delta: Int64)
}

public struct SoftgramChatLocalCopyState: Equatable {
    public let peerId: PeerId
    public let policy: SoftgramChatLocalCopyPolicy
    public let ledger: SoftgramChatLocalCopyLedger
    public init(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy, ledger: SoftgramChatLocalCopyLedger)
}

public enum SoftgramChatLocalCopyStore {
    public static func policy(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyPolicy
    public static func ledger(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyLedger
    public static func peerIdsWithCopy(transaction: Transaction) -> [PeerId]
    public static func enabledPeerIds(transaction: Transaction) -> [PeerId]
    public static func setPolicy(transaction: Transaction, peerId: PeerId, policy: SoftgramChatLocalCopyPolicy)
    @discardableResult
    public static func adjustLedger(transaction: Transaction, peerId: PeerId, _ f: (inout SoftgramChatLocalCopyLedger) -> Void) -> SoftgramChatLocalCopyLedger
    public static func state(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyState
}

// The four public engine accessors, on TelegramEngine.Messages:
public func chatLocalCopyPolicy(peerId: PeerId) -> Signal<SoftgramChatLocalCopyPolicy, NoError>
public func setChatLocalCopyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError>
public func chatLocalCopyState(peerId: PeerId) -> Signal<SoftgramChatLocalCopyState, NoError>
public func chatLocalCopyEnabledPeerIds() -> Signal<[PeerId], NoError>

// Internal (reachable with @testable import); the engine accessors above forward to these 1:1 with the account's postbox:
func _internal_chatLocalCopyPolicy(postbox: Postbox, peerId: PeerId) -> Signal<SoftgramChatLocalCopyPolicy, NoError>
func _internal_setChatLocalCopyPolicy(postbox: Postbox, peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError>
func _internal_observeChatLocalCopy(postbox: Postbox, peerId: PeerId) -> Signal<SoftgramChatLocalCopyState, NoError>
func _internal_observeEnabledChatLocalCopyPeerIds(postbox: Postbox) -> Signal<[PeerId], NoError>
```

`SoftgramChatLocalCopyLedger.attachmentBytes` / `textBytes` / `revision` are `private(set)`: tests mutate only via
`adjust` or the initializer.

## 3. Defaults

`SoftgramChatLocalCopyPolicy()` == `.defaultValue`:
`enabled=false`, `limit=.none`, `savePhotos=true`, `saveVideos=true`, `saveFiles=true`, `saveVoiceAndRoundVideo=true`,
`saveAudio=true`, `saveStickersAndGifs=false` (the ONLY kind off by default), `saveOther=true`, `pinnedOverride=false`.
`saves(kind:)` maps `.photo->savePhotos`, `.video->saveVideos`, `.file->saveFiles`, `.voiceOrRoundVideo->saveVoiceAndRoundVideo`,
`.audio->saveAudio`, `.stickerOrGif->saveStickersAndGifs`, `.other->saveOther`; each toggle affects only its own kind.
An empty ledger is all zeros, `revision == 0`, `totalBytes == 0`, `breakdown == [:]`.

## 4. Decision functions (pure; no storage involved)

### 4.1 `decideMessage(messageDate:isPinned:)`

Evaluated in this order, first match wins:
1. `enabled == false` -> `.skip(.disabled)` (regardless of pinned, limit, override).
2. `isPinned && pinnedOverride` -> `.save` (regardless of date limit).
3. `limit == .fromDate(d)` and `messageDate < d` -> `.skip(.olderThanDate)`. (`messageDate >= d` saves; Int32 extremes
   behave arithmetically, e.g. `.fromDate(0)` saves every non-negative date and skips negative ones.)
4. otherwise `.save`. In particular `.none` and every `.bytes(n)` (including `.bytes(0)`) save the message; kind
   toggles are not consulted.

Possible results: `.save`, `.skip(.disabled)`, `.skip(.olderThanDate)`. Never `kindDisabled` / `sizeLimitReached`.

### 4.2 `decideAttachment(kind:byteSize:messageDate:isPinned:storedBytes:)`

`byteSize` nil = unknown size. `storedBytes` = the copy's current total size (the caller passes `ledger.totalBytes`).
Evaluated in this order, first match wins:
1. The message-level decision (4.1) with the same `messageDate` / `isPinned`; if it is a skip, return that same skip
   (so an attachment of a skipped message is skipped with the SAME reason: `.disabled` or `.olderThanDate`). This also
   means a disabled kind on an old message reports `.olderThanDate`, not `.kindDisabled`, and a disabled copy reports
   `.disabled`.
2. `isPinned && pinnedOverride` -> `.save` (ignores kind toggle and size limit; size may be nil/huge).
3. `saves(kind:) == false` -> `.skip(.kindDisabled)`.
4. By limit:
   - `.none` or `.fromDate` (its date check already passed in step 1) -> `.save`.
   - `.bytes(limit)`:
     - Negative `storedBytes` is treated as 0; a negative `byteSize` is treated as 0.
     - Known size: save iff `storedBytes + byteSize <= limit` (EXACTLY reaching the limit is allowed; one byte over is
       `.skip(.sizeLimitReached)`). If the addition overflows `Int64` -> `.skip(.sizeLimitReached)`.
     - Unknown size (`nil`): save iff `storedBytes < limit`; at `storedBytes >= limit` -> `.skip(.sizeLimitReached)`.
     - A zero-size attachment with `storedBytes == limit` is saved (0 + limit <= limit), e.g. `limit 100, stored 100,
       size 0 -> save`; `.bytes(0)` with stored 0: size 0 saves, size 1 skips, size nil skips (0 < 0 is false).
     - `Int64.max` size with any positive stored skips (overflow or over the limit).

Nothing is evicted by any of this; a reached limit only refuses further attachments.

## 5. Coding (JSON via `JSONEncoder`/`JSONDecoder`, and Postbox's `CodableEntry`)

Policy keys: `enabled, limit, savePhotos, saveVideos, saveFiles, saveVoiceAndRoundVideo, saveAudio, saveStickersAndGifs,
saveOther, pinnedOverride`. Limit is an object `{"type": "none"|"bytes"|"fromDate", "value": <int>}` (`value` absent for
`none`). Round trip of every limit variant and toggle combination is lossless (`decode(encode(p)) == p`).

Decoding is tolerant:
- Every field of the policy is optional; a missing field takes its default (so `{}` decodes to `.defaultValue`, which
  is disabled). Unknown extra fields (any JSON shape, e.g. `"future":[1,2]`) are ignored.
- Limit: missing `type` -> `.none`. `"bytes"` with missing `value` -> `.bytes(0)`; negative `value` is clamped to 0.
  `"fromDate"` with missing `value` -> `.fromDate(0)`. **Unknown type string (written by a newer build) ->
  `.bytes(0)`**: conservative, never widened to "no limit" (text still saved, no attachments except pinned-override).
- A field of the WRONG TYPE (e.g. `"enabled":"yes"`) makes JSON decoding throw (`XCTAssertThrowsError`). In the store
  (section 7) an undecodable entry reads as the default policy, not a crash.

Ledger coding is flat keyed fields: `textBytes`, `revision`, and one `kind.<rawValue>` key per nonzero kind (for
example `kind.photo`). Decoding: missing fields -> 0; `textBytes < 0` -> 0; a `kind.*` value `<= 0` is dropped; unknown
kind keys (e.g. `kind.hologram`) are ignored. `{}` decodes to an empty ledger equal to `SoftgramChatLocalCopyLedger()`.
Example: `{"kind.photo":10,"kind.hologram":5,"kind.video":-3,"textBytes":-1}` -> total 10, breakdown `[.photo: 10]`.
Round trip of a ledger is lossless including `revision`. `Equatable` compares textBytes, attachmentBytes, revision.

## 6. Ledger arithmetic

- Initializer clamps `textBytes` to `>= 0` and drops attachment entries with value `<= 0`.
- `adjust(textBytes:)` and `adjust(kind:bytes:)` apply a SIGNED delta to one bucket:
  - result is `max(0, old + delta)` (clamped at zero, never negative);
  - on `Int64` overflow: a positive delta saturates the bucket at `Int64.max`; a negative overflow gives 0;
  - a kind bucket that reaches 0 is REMOVED from `attachmentBytes` / `breakdown` (`bytes(for:)` then returns 0, and
    `breakdown[kind]` is nil).
- **Every adjust call bumps `revision` by exactly 1 (wrapping arithmetic), even a delta of 0 or a clamped no-op.**
- `bytes(for:)` = that kind's bucket or 0. `breakdown` = only kinds with a positive value.
- `totalBytes` = `textBytes` + all kind buckets, saturating at `Int64.max` (never traps).
- Example: text +5, photo +100, photo +20, video +1000 -> total 1125, breakdown `[.photo:120,.video:1000]`, revision 4;
  then photo -500 -> photo 0 and absent from the breakdown, total 1005; then video + `Int64.max` -> video `Int64.max`,
  total `Int64.max`.

The ledger is fed only by callers via `SoftgramChatLocalCopyStore.adjustLedger`; nothing computes it from existing
archive data, and existing "Shadow Storage" archive records are not part of any ledger.

## 7. Persistence (Postbox item cache) and the catalog

All data lives in the Postbox item-cache collection **-3** (`ItemCacheCollectionId`), deliberately NOT collection -1
(which holds the older archive; its inventory counts every unknown entry of -1 as archive bytes). A test must be able
to assert `transaction.getItemCacheEntries(collectionId: -1).isEmpty` after any of these operations (on a fresh fixture).
Keys (the `ValueBox` key is the UTF-8 string; `P` = `peerId.toInt64()` printed in decimal, e.g. `"shadow.copy.v1.policy.5"`):
- `shadow.copy.v1.policy.<P>` -> the policy (Codable entry)
- `shadow.copy.v1.ledger.<P>` -> the ledger
- `shadow.copy.v1.catalog` -> the catalog: `{"peerIds":[Int64...], "generation": Int64?}`
Internal helpers (via `@testable`): `SoftgramChatLocalCopyStore.collectionId` (-3), `.catalogKey`, `.policyKey(_:)`,
`.ledgerKey(_:)` (each an `ItemCacheEntryId`). Black-box tests should normally go through the public store functions;
writing a hand-made entry to `policyKey` is the supported way to test "undecodable payload reads as default".

Store functions:
- `policy(transaction:peerId:)`: the stored policy, or `.defaultValue` if absent OR undecodable (e.g. an entry whose
  `enabled` field is a string).
- `ledger(transaction:peerId:)`: the stored ledger, or an empty one if absent/undecodable.
- `setPolicy`: replaces the peer's policy (always writes, even if equal), registers the peer in the catalog and bumps
  the catalog `generation` on EVERY call (so observers of the catalog also see enable/disable toggles).
- `adjustLedger(transaction:peerId:f)`: loads the ledger (or empty), applies `f`, stores it, registers the peer in the
  catalog if new (no generation bump unless the peer was newly inserted), and returns the new ledger. The closure's
  `revision` bump rule is section 6. It does not touch the policy: a peer that only has ledger bytes keeps
  `policy == .defaultValue` (disabled).
- `peerIdsWithCopy`: **the catalog**: every peer that has EVER had a policy stored (enabled or not) or ledger bytes
  recorded via `adjustLedger`; sorted ascending by `PeerId.toInt64()`, no duplicates; peers are never removed (an existing
  copy may be paused). Empty list on a fresh store.
- `enabledPeerIds`: the catalog peers whose CURRENT policy has `enabled == true`, same order. A peer with only a ledger,
  or a policy with `enabled == false`, is not listed. Re-enabling/disabling is reflected immediately.
- `state(transaction:peerId:)`: `SoftgramChatLocalCopyState(peerId, policy, ledger)` combining the two reads.
- Peers are independent: policies/ledgers of different peers never affect each other. All peer kinds (user, group,
  channel, secret chat ids) are keyed by their `toInt64()`.

## 8. Engine accessors: async / Signal behaviour

Postbox work runs on Postbox's queue; signals deliver on that queue, not the main queue. Tests should use the fixture's
`wait`/`observe` helpers (section 9).
- `chatLocalCopyPolicy(peerId)`: a ONE-SHOT signal: emits the current policy (default if none) once, then completes.
- `setChatLocalCopyPolicy(peerId, policy)`: `Signal<Never, NoError>`: emits nothing, completes after the write
  transaction has run (equivalent to `setPolicy` in one transaction). Nothing happens until it is subscribed.
- `chatLocalCopyState(peerId)`: LIVE: emits the current `SoftgramChatLocalCopyState` immediately on subscription, then a
  new value whenever the peer's policy entry or ledger entry changes (including a ledger `adjust` with delta 0, because
  `revision` changes). Consecutive equal states are suppressed (`distinctUntilChanged`). Never completes. Other peers'
  writes do not cause emissions for this peer (equal states are suppressed anyway).
- `chatLocalCopyEnabledPeerIds()`: LIVE: emits the current enabled-peer list (sorted, possibly `[]`) on subscription, then
  again whenever it changes, driven by the catalog entry (updated by every `setPolicy` and by the first ledger write of a
  new peer). Consecutive equal lists suppressed. Disabling a peer emits the list without it. A ledger-only change of an
  already-known peer does not change the list. Never completes.
Because `fixture.wait(signal)` takes only the first value, use `fixture.observe(signal)` (a recorder) plus
`recorder.wait { $0.last == ... }` to check that a LATER emission arrives; always leave no subscription that keeps the
Postbox alive (the fixture disposes recorders on `close()`).

## 9. Test fixtures (existing, in `submodules/TelegramCore/Tests/StateSync/`)

Read these for conventions; they are test helpers, not the implementation under test.
- `StateSyncTestCase` (`StateSyncTestCase.swift`): `XCTestCase` base; `setUp` creates `self.fixture` (a `StateSyncFixture`,
  a real temporary Postbox, main-app profile), plus a scripted server/network that these tests do not use. `tearDown`
  closes the fixture and FAILS the test if the Postbox is still retained after 5 s, so never leak subscriptions or long-held
  references to the postbox. Subclass it for any test that needs storage.
- `StateSyncFixture` (`StateSyncFixture.swift`): `fixture.postbox: Postbox`;
  `fixture.transaction { transaction in ... } -> T?` runs a synchronous Postbox transaction (10 s timeout);
  `fixture.wait(signal) -> T?` takes the first value of a signal; `fixture.eventually { predicate }` polls;
  `fixture.observe(signal) -> SignalRecorder<T>` records every value (`recorder.values`, `recorder.wait { values in Bool }`);
  `StateSyncFixture.userPeerId(_ id: Int64)` and `.channelPeerId(_ id: Int64)` build `PeerId`s (use distinct ids per test,
  e.g. 2101...). The existing `SoftgramChatLocalCopyPolicyTests.swift` shows the store/signal conventions (it calls the
  `_internal_*` functions with `fixture.postbox` since the fixture has no full `Account`/`TelegramEngine`).
- Pure decision/coding/ledger tests need no Postbox: a plain `XCTestCase` suffices (see `SoftgramTabSettingsTests.swift`
  for a plain-XCTestCase style); there is no rule against subclassing `StateSyncTestCase` either.
- Test files placed in `Tests/StateSync/` are compiled into BOTH test targets `//submodules/TelegramCore:TelegramCoreTests`
  and `:TelegramCoreTestsLeanSyncCore`; run a class with `--test_filter=<ClassName>` (comma-separated filters only).
- Media for `classify` can be built with TelegramCore's own model types: `TelegramMediaImage`, `TelegramMediaFile`
  (whose `attributes` select voice, round video, sticker, animated, video, music; see the existing
  media-building helpers in the other StateSync tests for how to construct them), `TelegramMediaAction(action: .historyCleared)` (non-attachment). Rules: image -> `.photo`; file that is
  voice or instant (round) video -> `.voiceOrRoundVideo`; else sticker or animated (GIF) -> `.stickerOrGif`; else video ->
  `.video`; else music -> `.audio`; any other file -> `.file`; any non-image, non-file media -> `nil`. `.other` exists as a
  toggle/ledger bucket but `classify` never returns it. (The order above is the precedence when a file has several flags.)

## 10. Edge-case checklist implied by this contract

Default policy disabled; each kind toggle isolated; date boundary at limit-1 / limit / limit+1 for both message and
attachment decisions; old message with disabled kind -> `.olderThanDate`; pinned + override saves old/oversized/kind-off
message and attachment; pinned without override behaves as unpinned; pinned but disabled -> `.disabled`; unpinned message
with override on behaves as unpinned; `.bytes` exact fit / one over / stored==limit with size 0 / nil size at limit-1 and
at limit / negative size and negative stored / `Int64.max` overflow; `.bytes(0)` and unknown-limit-type decode both
refuse every non-pinned attachment but save messages; text of an old message under `.fromDate` is NOT saved; text under
`.bytes` is saved even when the limit is reached; ledger clamp at zero, saturation, revision +1 per adjust (also for
delta 0), kind removal from breakdown at 0, decode ignoring negative/unknown; store defaults, undecodable entry,
catalog contents/order/dedupe, enabled filtering, peers independent, collection -1 untouched, signals (one-shot vs live,
dedupe, ordering after set/adjust).
