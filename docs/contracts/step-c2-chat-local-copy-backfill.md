# Contract: full-history backfill of a per-peer local copy (step C2, 2026-12-07)

Audience: an independent test author who will NOT read the implementation (`State/SoftgramChatLocalCopyBackfill.swift`,
the hook edits in `SoftgramChatLocalCopyPolicy.swift` `setPolicy`, `Account.swift`, `TelegramEngineMessages.swift`).
Background: `docs/shadow-storage-local-copies-design.md` (user decisions 2, 3, 6, 10, "Testing protocol"), the step-A
contract `docs/contracts/step-a-chat-local-copy-policy.md` and the step-C1 contract
`docs/contracts/step-c1-chat-local-copy-capture.md` (capture, records, attachments, space status: unchanged unless stated
here). Module TelegramCore; `@testable import TelegramCore` reaches every item marked "internal".

## 1. What this step is

User decision 2 (amended 2026-12-08, step K: append only removed): a chat's copy is ON (= the former *full copy*) or OFF.
C1 captures new messages while it is ON. C2 adds what ON (`.full`) means: a **backfill** that walks the chat's existing history from the newest message down to
the very beginning of the chat, page by page, and puts every message through the **C1 capture path** (so every C1 rule
applies unchanged: message decision, date limit for text too, pinned override, protected content skipped, attachment
decisions, ledger, idempotency). The walk is a **persisted, resumable state machine per peer**; it survives app
restarts, pauses on flood waits / network trouble / low space / a reached size limit, retries a bounded number of
times, and declares itself complete only when the beginning of the chat is proven reached and no history hole remains.
Nothing in this step deletes a record, an attachment file or a ledger entry.

No UI in this step: only the status accessors a later UI reads (section 10).

## 2. Persisted state

Item-cache collection **-3** (never -1), key `shadow.copy.v1.backfill.<P>` (`P` = `peerId.toInt64()` in decimal), one
Codable entry with FLAT keyed fields (no dictionaries, enums stored as strings):

| field | type | meaning |
|---|---|---|
| `version` | Int32 | 1 (written on every save) |
| `phase` | String | `idle` / `running` / `paused` / `complete` / `failed` |
| `cursorNamespace`, `cursorId`, `cursorTimestamp` | Int32? | the OLDEST message the walk has reached (its cursor, a `MessageIndex`); absent before the first page and after a re-walk reset |
| `beginningReached` | Bool | set true only together with `complete` (and for secret chats) |
| `noProgressCount` | Int32 | consecutive pages/transient errors without progress |
| `rewalks` | Int32 | walks restarted from the top because holes remained |
| `topRewalkPending` | Bool | one more walk from the top is owed (set when re-entering full from off mid-walk) |
| `pausedUntil` | Int32? | unix time; meaningful for `floodWait`/`network` pauses |
| `pauseReason` | String? | `floodWait` / `lowSpace` / `limitReached` / `network` |
| `pagesFetched`, `messagesSeen`, `messagesCaptured` | Int64 | counters (see 5.4) |
| `startedAt`, `updatedAt` | Int32? | unix times |
| `lastError` | String? | `FLOOD_WAIT_<s>`, `network`, `noProgress`, `holesRemain`, or the text of a definite error |

Decoding is tolerant: every field optional (missing -> the fresh-state default: phase `idle`, counters 0, flags false,
optionals nil). An absent or undecodable entry reads as a fresh `idle` state. An unknown phase string (newer build)
reads as `paused` (resumed only on an external trigger, see 6). Leaving phase `paused` clears `pauseReason` and
`pausedUntil` (any `setPhase` to a non-paused phase clears them).

A second key, `shadow.copy.v1.backfill.kick` (collection -3, `{generation: Int64}`), is bumped by an explicit restart to
wake the manager. Tests may assert keys live in -3 and that collection -1 gains nothing.

## 3. Mode transitions (inside `SoftgramChatLocalCopyStore.setPolicy`, same transaction)

`setPolicy` reads the previous policy's mode (absent policy = `.off`), writes the new policy exactly as before (A/C1
behaviour unchanged), then rewrites ONLY the backfill state:

- **to `.off`**: nothing changes in the state. The running walk stops at its next step (it checks the mode); the
  persisted cursor/phase stay for a later resume. No data is deleted.
- **to `.full` from `.full`**: nothing changes. (Step K: the former `.appendOnly` target and the `.appendOnly` -> `.full`
  fresh-running transition no longer exist; a converted legacy append-only copy is simply ON with an absent/`idle` state,
  which the manager starts at launch.)
- **to `.full` from `.off`** ("resume"):
  - no stored state, or phase `idle`: unchanged (the manager starts it as idle);
  - `running` / `paused`: kept as is (cursor, counters, pause reason and `pausedUntil`), plus `topRewalkPending = true`
    (after the walk reaches the beginning it walks once more from the top, to pick up messages written while recording
    was off);
  - `complete` / `failed`: phase -> `running`, cursor cleared, `beginningReached=false`, `noProgressCount=0`,
    `rewalks=0`, `topRewalkPending=false`, `lastError=nil`; counters kept.
- **to `.full` from `.full`** (e.g. raising a limit): state unchanged.

`setPolicy` still bumps the catalog generation on every call (step A), which is what wakes the manager.

## 4. The history source seam (internal)

```swift
struct SoftgramChatLocalCopyBackfillPage: Equatable {
    var messageIds: [MessageId]
    var beginningReached: Bool
    init(messageIds: [MessageId], beginningReached: Bool)
}
enum SoftgramChatLocalCopyBackfillFetchError: Equatable {
    case floodWait(seconds: Int32)
    case network
    case definite(String)
}
protocol SoftgramChatLocalCopyBackfillSource: AnyObject {
    func fetchPage(peerId: PeerId, before: MessageIndex?, limit: Int) -> Signal<SoftgramChatLocalCopyBackfillPage, SoftgramChatLocalCopyBackfillFetchError>
    func hasRemainingHoles(transaction: Transaction, peerId: PeerId) -> Bool
    func downloadAttachment(peerId: PeerId, message: Message, media: Media, resource: TelegramMediaResource) -> Signal<Bool, NoError>
}
```

Contract of a source (what the engine relies on, what a fake must do):
- `fetchPage(before:)` returns messages strictly older than `before` (`MessageIndex` order: timestamp, then
  namespace/id); `before == nil` means "from the newest". At most `limit` (the engine passes `pageSize`). The returned
  ids must be **stored in Postbox** at the time the page is processed (the capture reads them from Postbox); the engine
  ignores ids of other peers, duplicates, ids not stored, and ids whose stored index is not strictly older than `before`.
  Only the FIRST value of the signal is used.
- `beginningReached == true` claims nothing older exists. The engine additionally requires
  `hasRemainingHoles(...) == false` (called inside the capture transaction) before declaring completeness.
- `downloadAttachment` must make the resource complete in the MediaBox cache or report `false`; only the first value is
  used; the engine does not fail on `false` (C1 then records the attachment as `.unavailable`).

**Production source** (`SoftgramChatLocalCopyPostboxBackfillSource`, created in `Account.swift`): reads the Cloud
namespace of the peer from Postbox. Below the cursor it looks for the highest history hole (space `.everywhere`).
Stored messages above that hole (in index order, stopping at the first one below the hole) form the page, without
network. When the region directly below the cursor is a hole, it fills that hole with the existing machinery
(`fetchMessageHistoryHole` on the old path, `AccountStateManager.fillSparseHole` on the Lean core path; direction
`.range(start: holeUpper, end: holeLower-1)`, count 100), which stores the messages (and its own C1 hook captures them),
then reads again. A fill that ends with nil (a definite server answer) is reported as `.network`; a fill that leaves the
hole in place gives an empty page. With nothing stored and no hole below the cursor it reports `beginningReached` only
when the chat's history anchor (Postbox `MessageHistoryAnchor.id(a)`) satisfies `a >= min(cursorId-1, newest stored id)`;
otherwise an empty, not-beginning page (which counts as no progress). `hasRemainingHoles` = any Cloud-namespace hole of
the peer. `downloadAttachment` = `fetchedMediaResource` with a message reference, 180 s timeout -> `false`.

## 5. One walk step by step (the runner)

Each step is one Postbox transaction (plus an asynchronous fetch/download in between). Order:

### 5.1 Prepare (transaction)
1. If the peer's policy mode is not `.full` -> stop, outcome `.stopped(status)`; state untouched.
2. Secret chat peer (`peerId.namespace == Namespaces.Peer.SecretChat`): no server history -> phase `complete`,
   `beginningReached = true`, `startedAt` set if missing; outcome `.finished`. No source call at all.
3. Phase `complete` or `failed` -> `.finished(status)`, no source call.
4. Phase `paused` with reason `floodWait`/`network` and `pausedUntil > now` -> `.finished(status)` unchanged, no source
   call. Any other paused state (expired, `lowSpace`, `limitReached`, unknown) continues.
5. Phase becomes `running` (pause cleared), `startedAt` set if missing.
6. Size limit: policy limit `.bytes(l)` and ledger `totalBytes >= l` -> phase `paused`, reason `limitReached`
   (`pausedUntil` nil), C1 space status set to `sizeLimitReached`; `.finished`. No source call.
7. Free space: `SoftgramChatLocalCopySpaceProbe.freeBytes(path: mediaBox.basePath) < SpaceProbe.reserveBytes`
   -> `paused` / `lowSpace`, C1 space status `lowDeviceSpace`; `.finished`. (nil free space = unknown = continue.)
8. Fetch a page with the persisted cursor (`nil` on a fresh walk).

### 5.2 Fetch errors (transaction)
- `.floodWait(s)` -> `paused`, reason `floodWait`, `pausedUntil = now + max(0,s)`, `lastError = "FLOOD_WAIT_<s>"`.
  Cursor and `noProgressCount` unchanged.
- `.network` -> `noProgressCount += 1`, `lastError = "network"`; if `noProgressCount >= maxNoProgress` -> `failed`;
  else `paused`, reason `network`, `pausedUntil = now + networkBackoff(noProgressCount)`.
- `.definite(text)` -> `failed`, `lastError = text`.
All end the run (`.finished`). The cursor never moves on an error.

### 5.3 Plan the page (transaction, before anything of the page is saved)
For the accepted page messages (5.1 filtering rules of section 4) that have NO record yet, are not unsent/sending/
failed, not protected (C1 rules), and whose `decideMessage == .save`: every attachment (photo/file with a primary
resource, as C1) is decided with `decideAttachment` against a running total starting at the ledger total.
- If ANY attachment of the page is refused with `.skip(.sizeLimitReached)` -> `paused` / `limitReached`, space status
  `sizeLimitReached`, and **nothing of this page is captured; the cursor is not moved** (the page is fetched again on
  resume). Note: this is stricter than C1 (C1 keeps the text): user decision 3 "pause and save nothing more".
- `.save` attachments whose primary resource is not yet complete in the cache are to be downloaded. If any download is
  planned and the free space is known and `< 2 * sum(expected sizes) + reserveBytes` (download + C1 copy) ->
  `paused` / `lowSpace`, space status `lowDeviceSpace`, nothing of the page captured, cursor unchanged.
- Kind-disabled / date-skipped attachments are not downloaded.

### 5.4 Download, then capture (transaction)
Downloads run sequentially through `source.downloadAttachment`. Then in one transaction: if the mode is no longer
`.full` -> `.stopped` (nothing captured). Otherwise `SoftgramChatLocalCopyCapture.capture(ids: acceptedIds)` (the C1
function, so resources complete in the cache get copied asynchronously exactly as in C1), and the state is updated:
- `pagesFetched += 1`; `messagesSeen += acceptedIds.count`; `messagesCaptured += (copy count after - before)`.
- If at least one accepted message: cursor = the oldest accepted message's index; `noProgressCount = 0`.
- Else (no accepted message) and not `beginningReached`: `noProgressCount += 1`.
- If `page.beginningReached`:
  - holes remain (`hasRemainingHoles == true`): if `rewalks < maxRewalks` -> `rewalks += 1`, cursor cleared, walk
    continues from the top; else `failed`, `lastError = "holesRemain"`;
  - else if `topRewalkPending` -> flag cleared, cursor cleared, walk continues from the top;
  - else `complete`, `beginningReached = true`, `lastError = nil`.
- Else if `noProgressCount >= maxNoProgress` -> `failed`, `lastError = "noProgress"`.
- If still `running`, the next page starts (a fresh dispatch, not a nested signal).

Messages already in the copy are not re-saved (C1 idempotency); a page consisting only of them still moves the cursor.
The date limit does NOT stop the walk early (pinned messages older than the date may still be saved by the override);
older messages are simply not captured.

### 5.5 Environment (internal)

```swift
struct SoftgramChatLocalCopyBackfillEnvironment {
    var pageSize: Int            // default 100, clamped >= 1
    var maxNoProgress: Int32     // default 5, clamped >= 1
    var maxRewalks: Int32        // default 2, clamped >= 0
    var networkBackoff: (Int32) -> Int32   // default min(600, 30 * max(1, n)) seconds
    var now: () -> Int32         // default wall clock (unix seconds)
    init(pageSize: Int = 100, maxNoProgress: Int32 = 5, maxRewalks: Int32 = 2, networkBackoff: @escaping (Int32) -> Int32 = ..., now: @escaping () -> Int32 = ...)
}
```
Space probe: the C1 seams `SoftgramChatLocalCopySpaceProbe.freeSpaceOverride` / `.reserveBytes` apply.

## 6. The manager (account-level) and launch

`managedSoftgramChatLocalCopyBackfill(postbox:source:environment:) -> Signal<Void, NoError>` (internal) is started in
`Account.swift` (main app only, not the notification extension: inside `if !supplementary`, next to
`managedSoftgramArchiveStorage`). While subscribed it observes the catalog key and the kick key. Every emission
(the first one = launch) is an **external trigger**; it reconciles all catalog peers:
- mode not `.full`: a running runner for the peer is cancelled (persisted state untouched);
- mode `.full`, no runner yet, and runnable -> a runner starts. Runnable: phase `idle` or `running` (resume after
  restart); `paused` floodWait/network with `pausedUntil <= now`; `paused` lowSpace/limitReached (or unknown reason)
  ONLY on an external trigger; never `complete`/`failed`.
- the earliest future `pausedUntil` schedules a timer that reconciles again (non-external).
When a runner finishes it is removed and a non-external reconcile runs (so a lowSpace/limitReached pause does not spin).
At most one runner per peer; peers run in parallel. Disposing the signal cancels everything.

What resumes a lowSpace/limitReached pause: any `setPolicy` (e.g. raising the limit), `restartChatLocalCopyBackfill`,
or the next launch. There is no free-space watcher.

## 7. Engine accessors (public, `TelegramEngine.Messages`) and status

```swift
public struct SoftgramChatLocalCopyBackfillStatus: Equatable {
    public enum Phase: String, Equatable { case idle, running, paused, complete, failed }
    public enum PauseReason: String, Equatable { case floodWait, lowSpace, limitReached, network }
    public let phase: Phase
    public let pauseReason: PauseReason?      // nil unless phase == .paused
    public let pausedUntil: Int32?            // nil unless phase == .paused
    public let beginningReached: Bool
    public let oldestMessageId: MessageId?    // the cursor
    public let oldestTimestamp: Int32?        // "saved back to" date for the UI
    public let pagesFetched: Int64
    public let messagesSeen: Int64
    public let messagesCaptured: Int64
    public let noProgressCount: Int32
    public let lastError: String?
    public var isComplete: Bool { get }       // phase == .complete
}

public func chatLocalCopyBackfillStatus(peerId: PeerId) -> Signal<SoftgramChatLocalCopyBackfillStatus, NoError>   // LIVE, distinctUntilChanged, never completes
public func restartChatLocalCopyBackfill(peerId: PeerId) -> Signal<Never, NoError>   // one transaction, completes
```
`restart` does nothing unless the mode is `.full`. Then: `running` unchanged; `complete` -> `running`, cursor cleared,
`beginningReached=false`, counters `rewalks`/`noProgressCount` 0, `lastError` nil; `idle`/`paused`/`failed` -> `running`
keeping the cursor, `noProgressCount`/`rewalks` 0, `lastError` nil. Always bumps the kick key (manager wakes).
A peer with no stored state reads as `idle`, no cursor, zero counters.

## 8. Internal API (declarations only)

```swift
struct SoftgramChatLocalCopyBackfillState: Codable, Equatable { /* fields of section 2 */ init(); func status(peerId: PeerId) -> SoftgramChatLocalCopyBackfillStatus }
enum SoftgramChatLocalCopyBackfillStore {
    static func stateKey(_ peerId: PeerId) -> ItemCacheEntryId
    static let kickKey: ItemCacheEntryId
    static func state(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyBackfillState        // fresh idle if absent/undecodable
    static func storedState(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyBackfillState?
    static func setState(transaction: Transaction, peerId: PeerId, state: SoftgramChatLocalCopyBackfillState)
    static func status(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyBackfillStatus
    static func kick(transaction: Transaction)
    static func policyChanged(transaction: Transaction, peerId: PeerId, from: SoftgramChatLocalCopyMode, to: SoftgramChatLocalCopyMode)
    static func restart(transaction: Transaction, peerId: PeerId)
}
final class SoftgramChatLocalCopyBackfillRunner {
    enum Outcome: Equatable { case finished(SoftgramChatLocalCopyBackfillStatus); case stopped(SoftgramChatLocalCopyBackfillStatus) }
}
func softgramChatLocalCopyRunBackfill(postbox: Postbox, peerId: PeerId, source: SoftgramChatLocalCopyBackfillSource, environment: SoftgramChatLocalCopyBackfillEnvironment = .init()) -> Signal<SoftgramChatLocalCopyBackfillRunner.Outcome, NoError>
func managedSoftgramChatLocalCopyBackfill(postbox: Postbox, source: SoftgramChatLocalCopyBackfillSource, environment: SoftgramChatLocalCopyBackfillEnvironment = .init()) -> Signal<Void, NoError>
final class SoftgramChatLocalCopyPostboxBackfillSource: SoftgramChatLocalCopyBackfillSource {
    init(postbox: Postbox, downloadTimeout: Double = 180.0, fillHole: @escaping (PeerId, MessageHistoryViewRelativeHoleDirection) -> Signal<FetchMessageHistoryHoleResult?, NoError>)
}
func _internal_chatLocalCopyBackfillStatus(postbox: Postbox, peerId: PeerId) -> Signal<SoftgramChatLocalCopyBackfillStatus, NoError>
func _internal_restartChatLocalCopyBackfill(postbox: Postbox, peerId: PeerId) -> Signal<Never, NoError>
extension SoftgramChatLocalCopyCapture { static func isProtected(_ message: Message, transaction: Transaction) -> Bool }  // was private
```

`softgramChatLocalCopyRunBackfill` is the deterministic driver for tests: it runs ONE peer's walk until it ends
(complete, failed, paused, not runnable -> `.finished(status)`; mode not full -> `.stopped(status)`), emits exactly one
outcome and completes. It runs regardless of an existing manager; do not run two walks of the same peer at once.
Disposing it cancels between steps (each step is one transaction, so the persisted state is always consistent).

## 9. Threading

Runner steps run on a private queue; Postbox work on Postbox's queue; source signals may deliver on any queue (the
runner hops back). Capture happens synchronously inside the runner's capture transaction; C1 attachment copies then
complete asynchronously (wait with the C1 helper `waitForAttachments`). Status observers deliver on Postbox's queue.

## 10. Fixtures for tests

Use `StateSyncTestCase` / `StateSyncFixture` and the C1 helper `Tests/StateSync/SoftgramChatLocalCopySupport.swift`
(`setPolicy`, `store` (stores WITHOUT capture), `makeFile`, `makeImage`, `messages`, `count`, `state`, `spaceStatus`,
`waitForAttachments`, `overrideFreeSpace`, `setSpaceReserve`). No new helper was added for C2.

A fake source is a test-local class:

```swift
final class FakeBackfillSource: SoftgramChatLocalCopyBackfillSource {
    var pages: [Result<SoftgramChatLocalCopyBackfillPage, SoftgramChatLocalCopyBackfillFetchError>]   // scripted, in call order
    var calls: [MessageIndex?] = []          // record `before` of each call
    var holes = false
    var downloads: [MediaResourceId] = []
    var onDownload: ((TelegramMediaResource) -> Bool)?   // e.g. store bytes into fixture.postbox.mediaBox then return true
    func fetchPage(peerId: PeerId, before: MessageIndex?, limit: Int) -> Signal<SoftgramChatLocalCopyBackfillPage, SoftgramChatLocalCopyBackfillFetchError> { ... .single(page) or .fail(error) }
    func hasRemainingHoles(transaction: Transaction, peerId: PeerId) -> Bool { return holes }
    func downloadAttachment(peerId: PeerId, message: Message, media: Media, resource: TelegramMediaResource) -> Signal<Bool, NoError> { ... }
}
```
(A fake may also derive pages from the stored messages: sort stored ids by index descending, return those older than
`before`, `beginningReached` when the rest fits in `limit`.) Drive a walk with
`fixture.wait(softgramChatLocalCopyRunBackfill(postbox: fixture.postbox, peerId:, source:, environment:))` and read the
state with `fixture.transaction { SoftgramChatLocalCopyBackfillStore.state(transaction: $0, peerId:) }` or the status.
Use a mutable clock (`var now: Int32 = 1_000_000; environment.now = { now }`) to test flood-wait expiry (run, advance
clock, run again). For a resource that must be downloaded, create the file with `makeFile(bytes: nil, declaredSize:)`
(not in cache) and have `onDownload` store the bytes with `fixture.postbox.mediaBox.storeResourceData(resource.id,
data:, synchronous: true)`. For the manager use `managedSoftgramChatLocalCopyBackfill(...).start()` and dispose it in the
test (never leave it running at tearDown: the fixture fails when the Postbox is retained). Secret peers:
`PeerId(namespace: Namespaces.Peer.SecretChat, id: ...)`.

## 11. Suggested test matrix

State coding: fresh defaults, round trip, missing fields, unknown phase -> paused, collection -3 only.
Transitions (pure `setPolicy` calls, check stored state): off->full (no state), full->off keeps state, off->full resume sets `topRewalkPending`,
complete/failed + off->full re-walk, full->full unchanged.
Runner: mode not full -> `.stopped`, nothing written; secret chat -> complete immediately with no source call;
multi-page walk to completion (count, cursor = oldest, `messagesSeen`, `messagesCaptured`, `pagesFetched`, records in
order); already-captured messages count 0 new; page with ids not older than the cursor/foreign peer/unstored ignored;
no-progress pages -> failed after `maxNoProgress` with `noProgress`; beginning + holes -> re-walk up to `maxRewalks` then
`holesRemain`; `topRewalkPending` -> exactly one extra walk; floodWait pause/expiry with a fake clock (no call before
expiry, resumes from the same cursor after); network errors back off then fail after `maxNoProgress`; definite ->
failed; limit already reached -> paused `limitReached` without a source call and space status set; page with an
attachment over the limit -> paused, page not captured, cursor unchanged; low space (free < reserve) -> paused
`lowSpace` without a source call; planned download not fitting -> paused, page not captured; kind-disabled attachment
not downloaded; date limit: old text not saved, walk continues; pinned override saves old pinned message; download
failure -> C1 `.unavailable`; switching mode to off mid-walk (between pages, e.g. inside `onDownload`) -> `.stopped`,
state kept, nothing deleted; restart accessor semantics; status signal live updates.
Manager: start with a running state -> resumes; complete/failed not restarted; lowSpace not restarted by a finishing
runner but by `setPolicy`; mode to off cancels the runner.

## 12. Known gaps (honest)

- Production never surfaces `floodWait`/`network` errors for hole fills: the existing fill machinery retries transient
  errors (flood waits included) itself, forever; the walk simply waits. A definite answer surfaces as `.network`.
- The production "beginning proven" rule depends on Postbox's history anchor; a chat whose anchor never covers its
  stored history yields empty pages and ends `failed` (`noProgress`) after 5 pages. Restartable.
- Messages whose timestamps are not monotonic in id around a hole boundary may be visited out of order; they are still
  captured when the walk reaches them, but the cursor is index-based, so an exotic ordering could skip one.
- No free-space watcher: a `lowSpace` pause resumes only on a policy write, an explicit restart or the next launch.
- A `limitReached` pause blocks text of further pages too (user decision 3), unlike C1's live capture which keeps text.
- Threads/topics are covered only through the main history (Cloud namespace, space `.everywhere`); scheduled messages,
  other namespaces and secret-chat history (none on the server) are not backfilled.
- The production source, the manager's timers and `Account.swift` wiring are not executed in any test; the hole-fill
  path is exercised only through the existing fill tests (its C1 hook captures fill results).
- No UI yet; progress has no total (the server count is not fetched).
