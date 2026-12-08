# Contract: the shared, deduplicated media pool (step L, 2026-12-08)

Audience: an independent test author who will NOT read the implementation. Module TelegramCore, `@testable import TelegramCore`.
Nothing here was compiled or run when written (the implementer may not run Bazel); every claim comes from reading the code.

## 1. Product model

One content-addressed pool holds every distinct attachment file of the whole Shadow Storage exactly once: per-chat local
copies (ordinary and secret chats) AND the general deleted-message archive (stage 2 generations, stage 4 preparation
snapshots, secret-chat pool records). Records reference a pool file by SHA-256. Re-saving the same file (sticker, GIF,
re-sent photo, the same media in the copy AND the archive) costs no download, no copy and no disk.

Backward compatible: a record or generation written before step L has no reference; its own files stay valid and are read
exactly as before. No migration. NEW saves use the pool. Readers handle both kinds.

## 2. Storage layout

Root: `<mediaBox.basePath>-shadow-pool` (sibling of `-shadow` and `-shadow-copy`; neither archive inventory nor eviction walk it).

- `blobs/<first two hex chars of hash>/<hash>`: the file. `hash` = 64 lowercase hex chars of SHA-256 of the STAGED SOURCE
  bytes (the media box file as it is on disk; if the media box encrypts files that is the stored form). The blob is a copy
  in the same stored form as before (`MediaBox.finishShadowResource`, no encryption requirement). Written via temp file +
  rename, then fsync of file and directory.
- `manifests/<ownerKey>`: JSON `{"entries":[{"name":String,"hash":String,"length":Int64}]}` of one ARCHIVE generation.
  `ownerKey` = `"<peerInt64>_<namespace>_<id>.gen-<generation>"` = the last path component of the generation directory
  `<basePath>-shadow/<ownerKey>`. Absent for legacy generations and for generations with no pooled file.
- Hard links: a per-chat attachment still has its `att-<descriptorIndex>` path under
  `<basePath>-shadow-copy/<peer>/<ns>_<id>/`, now a HARD LINK to the blob (no extra bytes; a copy only if linking fails). An
  archive generation directory entry `<base64 resource name>` is likewise a hard link to the blob. So every existing reader of
  the old paths (viewer, delete flows, `isDurableSnapshot`, restore, size accounting by directory) keeps working unchanged,
  and `shadowResourceContentSize(path:)` of the link equals the blob's.

## 3. Index (Postbox item cache collection -3; NEVER -1)

Only Int32/Int64/String and arrays of flat structs are encoded (the CodableEntry encoder traps on `Int` and dictionaries).

| Key | Value | Meaning |
|---|---|---|
| `shadow.copy.v1.pool.b.<3 hex>` | `{entries:[{hash:String,count:Int64,length:Int64}]}` | refcounts of hashes whose first three chars are the key suffix; removed when empty |
| `shadow.copy.v1.pool.stats` | `{files:Int64,bytes:Int64}` | referenced blobs (count>0) and the sum of their lengths = REAL pool disk usage, each file once |
| `shadow.copy.v1.pool.peer.<peerInt64>` | `{files:Int64,bytes:Int64}` | the peer's saved attachments that are pooled (logical bytes, subset of its ledger); removed when zero |

Per-attachment reference in the copy record (`SoftgramChatLocalCopyAttachmentRecord`): new optional fields `poolHash: String?`
and `poolLength: Int64?` (== `savedBytes`). nil = legacy file.

## 4. Reference protocol (all in `SoftgramMediaPool`, enum, internal)

```swift
enum Placement { case placed(hash: String, length: Int64, isNew: Bool); case lowSpace; case failed }
static func place(mediaBox: MediaBox, stagedPath: String, hasSpace: (Int64) -> Bool) -> Placement
static func linkBlob(mediaBox: MediaBox, hash: String, to path: String) -> Bool
static func addRef(transaction: Transaction, hash: String, length: Int64)
@discardableResult static func releaseRef(transaction: Transaction, hash: String) -> Bool      // true when the count reached 0
static func refCount(transaction: Transaction, hash: String) -> Int64
static func stats(transaction: Transaction) -> SoftgramMediaPoolStats                          // files, bytes
static func peerStats(transaction: Transaction, peerId: PeerId) -> SoftgramMediaPoolPeerStats
static func collect(transaction: Transaction, mediaBox: MediaBox, hashes: [String])           // unlink blobs with count 0 and not held
static func collect(postbox: Postbox, hashes: [String])
static func finishHolds(postbox: Postbox, hashes: [String])                                    // end holds, then collect
static func blobPath(mediaBox: MediaBox, hash: String) -> String
static func hashFile(path: String) -> String?
static func isValidHash(_ hash: String) -> Bool                                               // 64 lowercase hex
static func newBytes(mediaBox: MediaBox, resources: [TelegramMediaResource], expectedSizes: [MediaResourceId: Int64]) -> Int64
@discardableResult static func reconcile(transaction: Transaction, mediaBox: MediaBox) -> SoftgramMediaPoolReconcileReport
static func scheduleReconcile(postbox: Postbox, delay: Double = 30.0)                          // once per process and basePath
```

- `place`: hashes the staged file (a hard link to a complete media box file) FIRST. If the blob already exists with the same
  length: `.placed(isNew:false)`, `hasSpace` is NOT called. Otherwise `hasSpace(length)` decides (false -> `.lowSpace`, nothing
  written), then the blob is written (`.placed(isNew:true)`). Failure to hash/write -> `.failed` (callers fall back to the
  legacy private file). On `.placed` the hash is HELD in memory (a counter) until `finishHolds`/`endHolds`.
- A hold stops `collect` and `reconcile` from unlinking a blob that was written but is not yet referenced.
- **add-ref-before-publish**: the reference is added in the very transaction that publishes the referencing record
  (per-chat: the transaction that marks the attachment `saved`; archive: the transaction that renames the generation
  directory; manifest file written durably BEFORE the rename).
- **remove-ref-after-delete**: files (links, directory) are deleted first, then references dropped; a blob is unlinked only by
  `collect` in a LATER transaction, only when its count is still 0 and it is not held. A crash can leave an orphan blob or a
  too-high count (both repaired by reconcile) but never a reference without a file produced by this code.
- Counts are per reference: two attachments of the same message with the same content are 2 references.
- `releaseRef` on an absent entry returns true and changes nothing; on count 1 it removes the entry and subtracts
  `files -= 1, bytes -= length` from the stats.

### Per-chat copy (`SoftgramChatLocalCopyMedia`, `SoftgramChatLocalCopyStore`)

- Save path (capture / backfill / retry / secret chats, all through `SoftgramChatLocalCopyMedia.schedule`): stage hard link
  on the media box data queue -> `place` (free-space check only for NEW bytes: `free >= length + reserve`) -> `linkBlob` to
  `att-N` -> in the binding transaction: `poolHash/poolLength/savedBytes` set, `addRef`, `adjustPeer(+1 file, +length)`, ledger
  `adjust(kind:bytes:length)` (logical, as before). Over the size limit: the link is removed, no reference is added, the blob
  is collected after the commit. Record gone or superseded: nothing referenced; blob collected.
- `SoftgramChatLocalCopyMedia.resolvedPath(mediaBox:id:attachment:)`: pool file if `poolHash` is valid and the file exists,
  else the legacy `attachmentPath`. The viewer uses it.
- Removal (new): `SoftgramChatLocalCopyStore.removeMessage(transaction:mediaBox:id:) -> [String]` removes record, index entry
  (and its bucket/chunk when empty), message count (-1, floor 0), revisions key, the message directory (links and legacy
  files), ledger bytes (text and each saved attachment kind by `savedBytes`), drops one reference per pooled attachment
  and `adjustPeer`. Returns the hashes that reached zero; the caller passes them to `SoftgramMediaPool.collect(postbox:hashes:)`
  after commit. `removeAllMessages(transaction:mediaBox:peerId:)` does it for the peer's whole copy (also removes the peer
  directory). Unknown id -> `[]`, nothing changes. The policy, catalog and backfill state are untouched.
  The agent that owns the delete flows must call these for "delete local copy"/chat copy removal.
- Existing readers (`SoftgramDeleteForCompanion.missingFiles`, `SoftgramDeleteChatForCompanion` summary) still look at the legacy
  `att-N` path: it exists (hard link), has the stored length, so they see pooled attachments as present.

### Archive (`SoftgramShadowMedia.scheduleCapture`, `SoftgramDeletionPreparation`)

- Each resource staged for a generation goes through `place` (no space check in capture; preparation keeps its 16 MiB rule,
  now for NEW bytes only) and is hard-linked into the generation directory under its usual name. `SoftgramShadowMediaReference`,
  `mediaStorageGeneration`, restore, `isDurableSnapshot`, `size`, `verifiedSize` and inventory are unchanged (they see regular files).
- Publication transaction: write manifest, `rename` the directory, `addRefs(entries)`. If the manifest cannot be written or the
  rename fails: no reference, manifest removed.
- Removal: `SoftgramShadowMedia.remove` still unlinks the directory only. `SoftgramArchiveCleanup.finish` (the journal tail) then,
  in the same transaction that updates the journal, calls `releaseGenerations(transaction:mediaBox:references:)` for the
  COMPLETED references: per generation the manifest file is deleted FIRST, then each entry's reference dropped (idempotent:
  a second call finds no manifest); zero-count hashes are collected after commit. Legacy generations have no manifest: no-op.
- Stage-4 preparation: holds blobs until `releaseOwnership`, which ends the holds and collects unreferenced ones (failed or
  cancelled operations leave no blob).

## 5. Reconcile (startup / on demand)

`reconcile(transaction:mediaBox:)` runs in ONE transaction (nothing can interleave). It
1. recounts references from: every per-chat record's `saved` attachments with a valid `poolHash` (peers from
   `peerIdsWithCopy`), and every manifest in `manifests/` whose generation directory exists (a manifest without its directory
   is deleted; `*.shadowtmp` older than an hour are deleted);
2. rewrites all 4096 bucket keys, the stats key and the per-peer keys to exactly that recount (stats count only referenced
   blobs that exist as files; a referenced but missing blob keeps its count and is reported in `missingBlobs`);
3. deletes blobs in `blobs/` that nobody references and nobody holds (and `.shadowtmp` older than an hour). It never touches
   media box files or anything outside `-shadow-pool`.
`SoftgramMediaPoolReconcileReport { orphanBlobsRemoved, orphanManifestsRemoved, countsCorrected, referencedBlobs, missingBlobs }`.
Idempotent: a second run reports `countsCorrected == 0`, nothing removed. `scheduleReconcile` runs it once per process 30 s
after the first pool use (capture, archive capture, archive maintenance start); test seam
`resetReconcileScheduleForTesting()`.

## 6. Accounting

- Chat size = ledger (logical, every attachment at its full length even when shared). Size limits compare to the ledger. Unchanged.
- `SoftgramChatLocalCopyOverview` (only file changed outside the media files): input gets `pooledBytes: Int64 = 0`
  (= `peerStats.bytes`); `build(_:poolBytes: Int64 = 0)`; new field `logicalBytes` (sum of row totals, the old meaning).
  `totalBytes = Σ over rows (row.totalBytes − min(row.totalBytes, row.pooledBytes)) + poolBytes` saturating: real disk usage,
  each pooled file once (the pool bytes include files that only the archive references). Rows, `textBytes`, `attachments`
  (per-kind sums) stay logical. With `pooledBytes == 0` and `poolBytes == 0` the result equals the old one
  (`totalBytes == logicalBytes == Σ rows`). The live accessor passes `SoftgramMediaPool.stats(...).bytes` and observes the
  stats key and every peer's pool key.
- New bytes only: `place`'s `hasSpace` is called only for content not yet in the pool; `newBytes(...)` returns what saving the
  given resources would ADD (a complete media box file whose hash is pooled costs 0; duplicates among the arguments count
  once; incomplete resources count `expectedSizes[id] ?? resource.size`). The delete-for-companion flows (owned by another
  agent) should call it for their space estimate; the stage-4 preparation already uses `place` semantics.

## 7. Fixtures with fake media files

- Make a `MediaBox` from a temp Postbox fixture (`SoftgramChatLocalCopySupport` / `StateSyncFixture`). A "complete resource" is a
  file at the media box's complete path for a `TelegramMediaResource` id (see how the capture contract tests bind resources, or
  `mediaBox.storeResourceData(id, data: Data)` then wait for completion). Two messages whose media use DIFFERENT resource ids
  but the SAME bytes must produce one blob; same resource id twice also one blob.
- Per-chat: enable a policy, capture two messages with such media, wait until no attachment is `pending`. Expect: both records
  `saved`, `poolHash` equal (64 hex, == SHA-256 of the file bytes when the media box has no encryption), `poolLength == size`,
  `refCount == 2`, `stats == (files:1, bytes:size)`, `peerStats.bytes == size * messagesOfThatPeer`, ledger logical `size*2`,
  exactly one file in `blobs/`, `att-0` of both messages have the same inode (`stat.st_ino`) and `st_nlink == 3`.
- Removal: `removeMessage` of one -> refcount 1, blob stays, returns `[]`; of the second -> returns `[hash]`; run `collect` ->
  blob gone, stats zero, peer key absent, ledger back to text-only.
- Free space: `SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = { _ in small }` -> a NEW content is `skippedLowSpace`, but a
  content already in the pool is still `saved` (costs nothing).
- Legacy compatibility: write a record by hand with `poolHash == nil` and a file at `attachmentPath`; viewer/`missingFiles`/removal
  behave as before; reconcile ignores it (stats unaffected).
- Crash recovery: (a) put a file named with a valid hash in `blobs/xx/` without a reference -> `reconcile` removes it, unless
  `beginHold`-equivalent (a `place` not yet finished) holds it; (b) `addRef` a hash twice but have one record -> reconcile sets 1;
  (c) a manifest file with no generation directory -> removed; (d) a manifest with the directory present and entries ->
  counts restored; (e) bucket/stat keys deleted by hand -> rebuilt. Call `reconcile` inside `postbox.transaction`.
- Archive: capture a deleted message with a media file twice for two messages (same bytes): two generation directories, one
  blob, two manifests, refcount 2; `SoftgramArchiveCleanup.finish(postbox:references:)` for one -> count 1, manifest deleted;
  for the other -> blob collected. Calling `finish` again changes nothing.

## 8. Not verified / limits

- Never compiled or run. Hashing is of the stored/staged form: with media box encryption on, identical plaintext in two files
  with different ciphertext is NOT deduplicated.
- Pooled bytes of the archive are in the overview total only through the pool stats; the old archive inventory still reports
  its generation directories logically (shared files counted per generation).
- Reconcile recount cost grows with the copy size (one pass over all records inside one transaction) and runs 30 s after first use.
- No background migration of old files; the delete flows still need to call `removeMessage`/`removeAllMessages` for copy removal.
- If a hard link cannot be made the attachment/resource falls back to a copy (not deduplicated on disk, still referenced).
- Pooled files are shared inodes: a reader must never write into a link; nothing in the code does.
