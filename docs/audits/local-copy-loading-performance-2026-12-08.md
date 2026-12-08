# Local copy loading performance audit (2026-12-08)

Read-only audit. Nothing was built, run or measured on a device: every number below is an ESTIMATE from reading the code
(Codable-adapter decode ~2-6 us per small field, Postbox queue is one serial queue, F_FULLFSYNC 10-50 ms on iPhone flash).
"Confirm" says what to look at on a device to turn each estimate into a measurement. Paths are under
`submodules/TelegramCore/Sources/State/` unless stated. Sources read: CLAUDE.md handoff, design doc, contracts C1/C2/H/K/L
(skimmed, code is authoritative), Store, Capture, Media, Backfill, Viewer, Overview, Holes.swift fill write, Account wiring,
`TelegramUI/Sources/SoftgramLocalCopyViewerController.swift`, `SettingsUI/Sources/ShadowStorageTabController.swift`.

## 0. Pipeline in one paragraph

Manager (Backfill.swift:705, started Account.swift:1596, main app only) runs one runner per `full` peer. A runner loops
`prepare tx -> fetchPage (read tx, maybe network fill + read tx) -> plan tx -> sequential downloads -> capture tx -> next`
(Backfill.swift:406-685), 100 messages per page. The history fill (`fetchMessageHistoryHole`, count clamped to 100,
Holes.swift:1497) itself calls the C1 capture hook inside its own write transaction (Holes.swift:802). Every record write bumps
`meta.revision` (Store.swift:162); the viewer and the overview re-run on each bump.

## 1. Answer to the two symptoms

(1) "Scroll back only 1-2 months": two independent causes, check the first before anything else.
 - The copy may simply reach only that far. The walk goes newest to oldest, so 130k of 350k saved messages is the NEWEST 130k.
   If the chat has thousands of messages a day, 130k messages is 1-2 months. Confirm: backfill status `oldestTimestamp`
   (`chatLocalCopyBackfillStatus`, shown in the panel) and `messagesSeen`/`pagesFetched` vs 350k/100. The tab count
   ("129964 messages", meta.count, written only on `isNew`) counts exactly the index entries the viewer can show
   (viewer `totalCount` = `messageIds().count`); they differ only for a record whose index entry was lost (not seen in code).
 - Independently, the viewer cannot practically scroll through 130k: window widening is quadratic and starves (findings 2, 3).
(2) "Long waits": network-bound walk of 1300+ sequential round trips that only runs in the foreground (finding 7), plus the
 viewer and the media copier hammering the single Postbox queue while the walk runs (findings 2, 4, 5).

## 2. Findings (ranked by impact; severity = effect on the user's two symptoms)

### F1. Viewer re-reads and sorts the ENTIRE index on every meta bump  [CRITICAL]
- `SoftgramChatLocalCopyViewer.swift:89-94` -> `Store.messageIds` (Store.swift:268-284): every bucket chunk decoded with the
  Codable adapter, all entries concatenated and sorted by (timestamp, namespace, id), mapped to `MessageId`, only then
  `ids[start...]`. Triggers: `.cachedItem(metaKey)` and `deletedKey` (Viewer:89) = each backfill page, each live capture,
  EACH media `finish` (Media.swift:203 `writeRecord` bumps meta), each viewer widening. Also reads and decodes the whole
  deleted-archive record list and builds a `Set` every time (Viewer:95, 109). The same pattern: `chatLocalCopyMessages`
  (Store.swift:383-391), `retryAttachments` (Capture.swift:146), `removeAllMessages` (Store.swift:233).
- Cost at 130k: ~130k entries x 3 fields decoded (est. 0.4-1.5 s) + sort + 130k `MessageId` allocations (0.05-0.1 s); at 350k
  roughly 3x (1.5-4 s), all ON THE POSTBOX QUEUE, i.e. the queue every chat, chat list and the backfill's own five transactions
  per page share.
- `Postbox.transaction` returns `EmptyDisposable` (Postbox.swift:4258): a transaction already dispatched is NEVER cancelled by
  `mapToSignal` dropping the inner signal. So while the backfill bumps meta about once per page (~1/s) and a recompute takes
  more than 1 s, work queues up on the Postbox queue faster than it drains, and every result except the last is thrown away
  (and, because mapToSignal switches to the newest, the newest can also be superseded before it is delivered: the viewer may
  show nothing new for as long as the walk runs).
- Confirm: Instruments/os_signpost around the transaction closure in `window(...)`; log the closure duration and count of
  concurrent in-flight windows; watch chat list latency while the viewer is open during a backfill.
- Fix (minimal): do not observe `metaKey` in the viewer; observe a dedicated "tail revision" bumped only when a message newer
  than the loaded window's newest is written (or edited within the window). Debounce 300-500 ms. Cache the sorted index in
  memory per peer (`[Entry]` maintained incrementally; backfill inserts at the front, capture appends at the end).
  Real fix: per-day objects (section 4).

### F2. Window widening is quadratic: each page re-reads ALL loaded records and rebuilds ALL messages  [CRITICAL]
- Controller `loadOlder` (ViewerController:350-363) sets `limit += 100` and resubscribes; the engine then reads
  `readRecord` for `limit` ids (Viewer:94), `build`s `limit` synthetic `Message`s (Viewer:114-116), including a
  `restoreResourceFromShadow` file check per attachment (Viewer:145-150, `openReader` + `fileExists`), then main thread
  `makeEntries` and `mergeListsStableWithUpdatesReversed` over all entries, with `SoftgramCopyViewerEntry ==`
  deep-comparing `SoftgramChatLocalCopyMessage` (incl. `archivedMessage`) for every entry (ViewerController:35-51, 395-426).
- Cumulative record decodes to reach depth N: 100+200+...+N = N^2/200: 10k deep = 500k decodes, 50k deep = 12.5M. At ~100-200 us
  per record decode that is 1 s per page at L~5-10k, growing linearly, plus the F1 index cost per page. That is why scrolling
  "stops" after a few weeks of a busy chat: not a hard cap, a wall of per-page latency (and memory: L `Message`s and the
  `viewerMessages` dictionary stay alive).
- Not a bug but note: `requestedLimit > limit` guard (ViewerController:351) is correct; it only blocks a second request in the
  gap before the async resubscribe. `hasOlder` (`messages.count < totalCount`, Viewer:40) cannot turn false wrongly:
  compactMap drops of unreadable records only make `messages.count` smaller (hasOlder stays true, window silently smaller than
  `limit`, harmless but invisible). Duplicate ids cannot occur (index `contains` check, Store.swift:246).
- Album edges: `makeEntries` groups only within the window; an album cut by the window edge shows as a partial album until
  the next page arrives, and then the entry's stableId (first message) changes -> delete+insert of that row (flicker).
- Confirm: log `limit`, `records.count`, wall time of the closure and of `apply` (main) per resubscribe.
- Fix (minimal): page by cursor, not by window: `chatLocalCopyViewerPage(before: MessageIndex, count: 100)` returns ONLY the
  next 100 older records; the controller appends. Compare entries by `(stableId, copy.revision)` instead of deep equality.

### F3. Viewer restores media eagerly for the whole window, copying whole files  [HIGH for media-heavy chats]
- Viewer:145-150 -> `MediaBox.restoreResourceFromShadow` (Postbox/MediaBox.swift:730-772) copies (or re-encrypts if media
  encryption is on) the complete file from the pool/copy into the media cache for EVERY saved attachment of the window that is
  not already cached, before the window is delivered, on the single `restoreQueue` shared with archive cleanup.
  A page of 100 messages with 20 videos of 100 MB = 2 GB of copying before the page appears (and doubles disk use; the
  cache may later purge it and the next recompute copies it again).
- Fix: restore lazily, only for messages near the viewport (or on tap); or `link()` the pool blob into the cache path instead
  of copying when unencrypted. Never block window delivery on it (deliver text first, patch media).

### F4. Hole fill captures BEFORE the backfill downloads: attachments of backfilled history are recorded `unavailable` forever  [HIGH, correctness]
- The fill's write calls `softgramChatLocalCopyCapture` inside the same transaction (Holes.swift:802). `captureOne`
  (Capture.swift:57-110) then creates the record; each attachment that the policy would save goes to
  `SoftgramChatLocalCopyMedia.schedule`, which finds the resource not complete (`openCompleteResourceForShadow` nil,
  Media.swift:85-88) and records `unavailable` (Media.swift:195). Afterwards the backfill's `plan` skips every message that already
  has a record (Backfill.swift:544 `readRecord(...) == nil` guard), so its sequential `download` step (Backfill.swift:600-613)
  runs only for messages that were stored before the copy was enabled. Net: for the normal "fresh history" path no attachment
  is downloaded at all; the viewer shows "not downloaded yet (it was not in the cache when saved)". Nothing retries:
  `retryChatLocalCopyAttachments` has no caller outside the engine accessor (no UI, no manager, no launch hook).
- It also means the fill transaction itself carries the capture work (index+record writes for 100 messages) and the backfill's
  later capture is a second pass over already-written records (3 decodes per message per page: plan, fill hook check, capture;
  `messagesCaptured` counts `after-before` = 0 for those pages, so the panel counter under-reports).
- Confirm: count attachment states in records after a backfill (`unavailable` vs `saved`), or the overview ledger attachment
  bytes staying near 0 while the walk advances.
- Fix (minimal): when the backfill owns the peer's walk, make the fill hook skip attachment scheduling (mark attachments
  `pending` without schedule) and let the runner download then call a "bind pending attachments" step; or run
  `retryAttachments(only: pageIds)` right after the page's downloads (Capture.swift:143 already supports `only`).

### F5. Media copier: per-message mkdir, two F_FULLFSYNC, an extra Postbox transaction, unbounded queue, no backpressure  [HIGH]
- Media.swift:67-148: for EVERY message with a saved-kind attachment (even when nothing can be staged) it creates a stage dir,
  a message dir, syncs the message directory and the peer directory with `F_FULLFSYNC` (Media.swift:143-144, `sync` at :48),
  then `finish` (Media.swift:150-214) runs a Postbox transaction that rewrites the record and bumps meta (-> F1). `copyQueue` is
  one serial queue, the walk never waits for it. Est. 20-100 ms per media message => 40k media messages (30% of 130k) = 15-60+ min
  of backlog, 40k extra transactions, 40k viewer recomputes (F1), memory growth of queued closures. `SoftgramMediaPool.scheduleReconcile`
  runs per `schedule` call (Media.swift:70).
- Fix: skip fsync of the peer directory per message (once per batch); skip creating directories when `staged` is empty; coalesce
  `finish` results into one transaction per 200 ms; bound the queue (the runner waits for `inFlight` < N before the next page).

### F6. The size limit pauses the whole TEXT walk; low space and limit pauses have no automatic resume  [HIGH if a byte limit is set]
- Backfill.swift:460-466 and 559-574: a byte limit reached (or one attachment refused by it) pauses the walk (`limitReached`);
  older TEXT is not fetched at all although it costs almost nothing. Resumes only on `external` triggers (Backfill.swift:802-803:
  launch, policy write, restart); `lowSpace` likewise (467-473, 575-586; `required*2 + 64 MB`), no free-space watcher (documented gap).
  A user who frees space or raises the limit in iOS settings waits until relaunch.
- A `.fromDate` limit does not stop the walk either: it fetches the whole history and skips every older record
  (`decideMessage`, Policy.swift:214; capture skips) - wasted round trips for chats older than the limit.
- Confirm: backfill `phase == paused`, `pauseReason`, panel notice. Fix: on a limit/space pause continue the walk in
  text-only mode (attachments skipped, `skippedSizeLimit`); stop the walk at the date limit; re-evaluate lowSpace on a 60 s timer
  and on `UIApplication` active.

### F7. The walk is round-trip bound, foreground only, with no throughput control  [HIGH]
- 100 messages per `getHistory` (Holes.swift:1497 `min(100, rawCount)`; server max). 350k messages = 3500 sequential pages
  (130k = 1300). Per page: 5-6 Postbox transactions + one network round trip (+ possible follow-up of reply targets/stories
  inside the fill) = est. 0.5-1.5 s => 1300 pages ~ 11-30 min, 3500 pages ~ 30-90 min of FOREGROUND time. `next()` is
  `queue.after(0.0)` (Backfill.swift:399-404): no pacing, so FLOOD_WAIT is likely on long runs.
- No background execution: no `beginBackgroundTask`, no BGProcessingTask; the app is suspended seconds after backgrounding, the walk
  silently stops, and resumes at the next launch/foreground (cursor persisted per page, fine). The runner has no timeout around
  `fillHole` (`fetchPage`, Backfill.swift:934, `take(1)` without timeout): a fill that never answers (core path
  `fillAwaitedHole`, SyncCoreHost.swift:913, completes only when the machine's want finishes; or `kind != .mainApp` returns nil)
  leaves the runner `running` forever with no counter moving. FLOOD_WAIT from the production source is never reported
  (floodWait is handled inside the fill), so the `floodWait` pause state is unreachable in production.
- Confirm: `pagesFetched` per minute in the panel; log timestamps at prepare/fetch/plan/capture; Logger tag
  `fetchMessageHistoryHole` and `SyncCoreHost: history wanted by sparse`.
- Fix: pipeline (start the next fill while capturing the previous page), 20 s watchdog on `fillHole` that re-issues it,
  counters for time per stage, keep the screen awake option / `beginBackgroundTask` for the duration of a page, and a clearly
  visible "keep the app open" notice in the panel.

### F8. Terminal `failed` states without automatic recovery  [MEDIUM-HIGH]
- `noProgressCount >= maxNoProgress (5)` (Backfill.swift:312, 645-669): an empty page whose fill stored nothing
  (Backfill.swift:947-950: e.g. the fill's "answer older than record of recent deletions: storing none", or a hole that stays)
  is retried immediately 5 times (no backoff; `next()` has delay 0) and then the walk is `failed` ("noProgress"), permanent until the
  user presses restart in the panel (`restartBackfill`, SettingsUI controller:508). Manager treats `failed` as not runnable
  (Backfill.swift:792-793) at every launch.
- `.network` from a nil fill result: 5 attempts with backoff 30,60,90,120 s then `failed` (Backfill.swift:502-509).
- `holesRemain`: when the beginning is reached but ANY Cloud hole of the peer exists (`hasRemainingHoles`, Backfill.swift:957 -
  includes holes at the top created by out-of-order stores / `differenceTooLong` while the walk ran) the walk restarts from the top
  at most twice (a full local re-walk of 130k records, decoding each, 1300 pages) and then fails permanently (:654-657).
- Confirm: `phase == failed`, `lastError` (`noProgress`/`holesRemain`/`network`). Fix: failed -> `paused(retryAt)` with exponential backoff
  to 1 h, never terminal (matches the project rule "we never abandon history loading"); for holes only fill the holes, don't re-walk.

### F9. Capture write path cost per message  [MEDIUM]
- Per new message: `readRecord` (decode), build `SoftgramArchivedMessage`, `encodeRecords` TWICE (Capture.swift:101 for textBytes,
  :102 again in `writeRecord`, Store.swift:156), `addToIndex` (Store.swift:240-260: decode the whole bucket chunk, linear `contains`
  over up to 1024 entries, re-encode all, rewrite), bucket list read/decode/append/encode when a chunk is new (3000+ buckets for a sparse
  account-wide id space), meta read+decode+encode (Store.swift:160-165), ledger read/encode (`adjustLedger` + catalog read in `register`,
  Policy.swift:430-438). Est. 0.5-1.5 ms per message => 50-150 ms per page, 10% of the page's network time: bounded (chunk <= 1024 entries,
  no growth beyond that), so "chunks grow" is not the bottleneck. `isProtected` calls `getPeer` per message.
- Fix: batch per page (one index read-modify-write per touched chunk, one meta/ledger write per page).

### F10. Viewer main-thread work and subscription churn  [MEDIUM]
- `apply` (ViewerController:395-426) runs on the main queue per emission: `makeEntries` O(L), `byId` dictionary O(L), merge O(L) with deep
  `==`; with F1 emissions at ~1/s during a walk this is a continuous main-thread tax at L>5k. Every `subscribe()` replaces the disposable,
  so each widening is a new full pipeline (F1+F2).
- `displayedItemRangeChanged` triggers at `lastIndex >= entryCount - 8` (:199) = 8 entries (~8-20 messages) of lookahead: a fast fling
  outruns a page that takes 1-5 s, so the user "waits for the next records". Lookahead should be ~1 page and the page must be cheap.

### Other situations checked (no defect, or low)
- Resume/restart: cursor persisted each page (Backfill.swift:642-644); app relaunch resumes `idle`/`running` and expired `floodWait`/`network`
  pauses (apply, 789-805); `complete` is final; opening the chat does not interfere (fills are shared, and the open chat's own fills
  also capture via Holes.swift:802 - those are the only "captures while viewing").
- `topRewalkPending`/`complete` re-entry: a full re-walk from the top over stored records (cheap network-wise, but 1300 pages of local decode).
- Concurrency with other peers: all runners share one manager queue and one Postbox queue; the manager serialises only `reconcile`. Several
  `full` chats walk simultaneously and compete for the single Postbox queue and the network.
- Attachments that never finish: a `pending` attachment whose process died (record has `pendingAttemptId` not in memory `inFlight`) stays
  `pending` ("still being saved") until `retryAttachments`, which nobody calls (F4). Download step timeout is 180 s TOTAL, not inactivity
  (Backfill.swift:988): large videos on a slow link never complete; the partial is abandoned, attachment `unavailable`, no retry.
  Downloads are strictly sequential (Backfill.swift:608) for the rare messages that reach it.
- Messages seen vs captured: `ids` includes every stored page message; protected (`isProtected`), Unsent/Failed, date-limited ones are seen
  but not captured (counts differ legitimately). Non-Cloud namespaces are never walked (`readLocal` Cloud only, Backfill.swift:877); secret chats are
  complete immediately via `sweepLocalHistory`.
- Truncations/caps: none found in index chunks (no entry cap, no value-size cap beyond ~60 KB per chunk), bucket list (`values` array, rewritten
  whole), MessageId ordering (timestamp, namespace, id - consistent between `messageIds` and the viewer's `<`). No LRU on item-cache collection -3
  (`ItemCacheTable.put` is a plain set; the meta-table argument is unused). Sort by timestamp but walk by (timestamp, id): a message whose id order
  disagrees with its timestamp order across the hole floor (`message.id.id < floorId`, Backfill.swift:894) could be skipped at a hole boundary; not
  observed, low.
- Overview/tab: recompute per meta bump per peer is O(peers) key reads (cheap), but `softgramShadowStorageStats()` is also combined in the tab
  (ShadowStorageTabController.swift:140-142); its cost was not read here (unknown).

## 3. Quick wins, in order (each independent, no data migration)

1. Viewer: cursor paging, drop meta observation, in-memory sorted index cache, lazy media restore (F1-F3). Biggest effect on symptom 1.
2. Media copier: no peer-dir fsync per message, coalesced `finish`, bounded queue (F5).
3. Backfill: run `retryAttachments(only: page)` after downloads / skip scheduling in the fill hook (F4); continue text when limit/space pauses (F6);
   watchdog + pipelining + never-terminal retry (F7, F8).
4. Counters: add `os_signpost`/Logger lines `[SoftgramCopy] page=N fetchMs planMs captureMs msgs=...`, viewer `[SoftgramCopyViewer] limit/records/idxMs/buildMs/applyMs`.

## 4. Proposed data layout: per-day objects (v2)

Goal: O(1) keys per page, no whole-index reads, in-day word search, jump to a date, paging in both directions around an anchor.

### 4.1 Keys (collection -3, same ValueBox collection)
- `shadow.copy.v2.day.<peer>.<dayNo>.<part>`: one part of one day. `dayNo` = floor(timestamp / 86400) in UTC (deterministic; local-date jumps
  query the two adjacent UTC days and filter). `part` = 0,1,2... for heavy days.
- `shadow.copy.v2.words.<peer>.<dayNo>.<part>`: sorted unique words of that part (separate key so paging never decodes it).
- `shadow.copy.v2.days.<peer>`: the tiny day index (see 4.3).
- Unchanged: `meta` (count + revision; revision now bumped only by structural changes, see 4.5), `ledger`, `policy`, `backfill`,
  revisions, pool keys, media files and `att-N` links, `deleted` archive.
- Removed after migration: `msg.*`, `idx.*`, `buckets.*`.

### 4.2 Day part blob (binary, not Codable)
Header: version u8, count u16, firstIndex (ts i32, ns i32, id i32), lastIndex, bytes u32. Body: framed records
`[ts i32][ns i32][id i32][len u32][bytes]`, sorted by (timestamp, namespace, id), where `bytes` is EXACTLY today's
`SoftgramMessageArchive.encodeRecords([record])` payload, so migration copies bytes verbatim (no decode/re-encode, no media field changes) and a
single message can be decoded lazily. Split rule: a part holds at most ~128 messages or ~96 KB; when exceeded split in half at the median message (heavy
day = many parts; parts are addressed by their firstIndex stored in the day index, not by number, so a split never invalidates an anchor). Appending to
the newest part rewrites <= 96 KB, not a 1024-entry chunk plus meta.
Words blob: NUL-joined, normalized (lowercase, diacritics folded, NFKC), unique, sorted bytes; plus a tokenizer-version byte so words can be rebuilt without
touching records. Prefix search: binary search lower bound on the sorted words of each part, newest day first, streaming results; hit parts are then scanned
by substring/prefix to find exact messages (a day part is small).

### 4.3 Day index (tiny)
`days.<peer>`: packed array of 20-byte entries `[dayNo i32][partCount u8..][count u32][minId i32][maxId i32][firstTs i32]` sorted by dayNo (10 years
= 3650 days = 73 KB, one key). Written only when a day appears or its count crosses a part boundary. Gives: jump-to-date (binary search), previous/next day
(neighbours), id-to-day lookup (binary search on min/max id, then verify in the part header) for `readRecord(id)` callers that only know the id, and a scrollbar
by cumulative counts if wanted.

### 4.4 Viewer paging around an anchor
Anchor = MessageIndex (ts, ns, id) or a date. `window(anchor, before: n, after: m)` loads the part containing it plus neighbours via the day index; `page(before:)`
/ `page(after:)` load exactly one more part (<= 128 messages, 1-2 keys, no sorting). Controller keeps a deque of parts, trims the far side beyond ~6 parts, adds
`hasNewer`, supports insert at both list ends, and observes only the loaded parts' keys (+ the newest part when at the tail) instead of `meta`.
Album grouping at an edge: parts split on album boundaries (never separate messages with equal `groupingKey` in one day when possible; load the next part when the
edge message has a groupingKey). Search results open the viewer at their anchor.

### 4.5 What must change, file by file
- `SoftgramChatLocalCopyStore.swift`: add `DayStore` (read part, merge records into parts, split, remove id, words rebuild); keep names `readRecord`, `writeRecord`,
  `messageIds`, `removeMessage`, `messageCount` as facades (v2 first, v1 fallback during migration) so the ~10 other callers compile; new
  `writeRecords(transaction:records:)` batch used by backfill/capture; meta bumped once per transaction; add `structuralRevision` for viewers.
- `...Capture.swift`: group by day per call (one read-modify-write per touched part); compute words for the part; single encode; `retryAttachments` iterates
  day parts, not `messageIds`.
- `...Media.swift`: `finish` keyed by (day, id) (the schedule call already has `messageDate`), coalesced per part; fsync fixes from F5.
- `...Backfill.swift`: `plan` existence check via part headers (no record decode), page capture via batch, `retryAttachments(only:)` after downloads; failed/limit
  changes from F6-F8 are independent of the layout.
- `...Viewer.swift`: replace `window(limit)` by `window(anchor,...)`, `page(...)`, `jump(date)`, `search(prefix)`; lazy media restore.
- `SoftgramLocalCopyViewerController.swift`: anchor state, two-way paging, date-jump UI, search UI, trimmed deque, cheap entry equality.
- `...Overview.swift`, `ShadowStorageTabController.swift`: count from meta (unchanged); optional per-day histogram.
- `...Revisions.swift`, `SoftgramDeleteForCompanion.swift`, `SoftgramDeleteChatForCompanion.swift`, `SoftgramSecretChatCopyPreservation`, `SoftgramMediaPool` removal
  paths: use the facades; removal must delete from the part, update words (or mark words dirty and rebuild lazily), day index count.
- `Holes.swift:802` hook and the other hooks: unchanged signature (they call `softgramChatLocalCopyCapture`).
- Tests: the C1/C2/H contract tests assert `shadow.copy.v1.msg/idx` keys: update them to the facade; new contract doc `step-m-day-store.md` and independent tests for
  split, ordering, dedupe, words, migration resume.

### 4.6 Migration plan (no re-download, lazy, resumable)
Marker `shadow.copy.v2.migration.<peer>` = {state: none|running|done, nextBucketIndex, migratedCount, startedAt}.
1. Release N: readers are dual (v2 part first, then v1 `msg` key); writers write v2 only for NEW messages and for edits of v2 records; for an edit of a record that
   still lives in v1, migrate that record's day first (or write the new version to v2, which then wins on merge).
2. Background migrator (foreground, one chunk per transaction, yielding between chunks, paused while the viewer is scrolling): for each v1 bucket chunk (<= 1024 ids):
   read entries and their record BYTES (no decode of attachments), group by day, merge into v2 parts keyed by message id (existing v2 wins), rebuild the words blob for the
   touched parts, update the day index, and in the SAME transaction remove those v1 `msg` keys and the chunk from `idx`/`buckets`. Idempotent: a crash re-runs the chunk;
   merge-by-id makes the second run a no-op. Cost est.: ~130 chunks at 130k, 1-3 s each => 3-6 min total in the background, no network, no file IO (media paths and pool
   hashes live inside the unchanged record bytes).
3. Verify before finishing: `sum(day counts) == meta.count`; if different, keep v1 leftovers, log, and do not mark done. On done: remove `buckets.<peer>`, stop dual reads.
4. Ledger, pool refs, attachments, revisions, deleted archive and backfill cursor are untouched (record bytes unchanged, so `textBytes` stays correct).

Risks: (a) transaction size/time (a chunk of 1024 records is ~1 MB; keep to one chunk per transaction); (b) races with live capture/edit/delete during migration (dual-read +
merge-by-id + single-transaction move; deletion must remove from both stores); (c) pending media attempts whose `finish` looks up by id (needs the id->day lookup or the
day carried in the attempt; fall back to v1); (d) UTC vs local day expectations in jump-to-date (query 2 UTC days); (e) out-of-order timestamps and split boundaries (anchor by
MessageIndex, not part number); (f) word tokenizer changes (version byte, rebuild job); (g) NO downgrade path: an older build ignores v2 keys and would show only v1 leftovers
- accept or ship a no-op reader first; (h) disk: temporary duplicate of record bytes only within one transaction; (i) value size: part cap 96 KB keeps ValueBox values small and
append cheap; (j) the existing tests and contracts reference v1 keys; (k) estimates above are unmeasured, take a baseline (section 3 item 4) before and after.
