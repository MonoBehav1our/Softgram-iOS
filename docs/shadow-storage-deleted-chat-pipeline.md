# Deleted-chat snapshots: implementation notes

The snapshot store and viewer are groundwork. No chat deletion path invokes them, and a saved
`SoftgramDeletedChatSnapshot` is not evidence that the whole chat or its attachments were retained.
Never start a server deletion or leave based on this store alone.

A complete preserve-before-delete path needs all of the following:

1. Capture the user's exact deletion or leave choice, freeze its peer and intended remote action,
   and support cancellation before any destructive operation is enqueued.
2. Load all server history, including holes and relevant thread spaces. The existing fill machinery
   is `fetchMessageHistoryHole` on the old path and `AccountStateManager.fillSparseHole` on the
   Lean path. `Transaction.getHoles` reads the main history's `.everywhere` holes; thread and tag
   holes have separate spaces. `MessageHistoryAnchor` only proves the portion below its id. A
   coordinator must detect a missing anchor, no-progress fills, racing messages and terminal
   errors; empty holes alone are not a complete-history certificate.
3. Preserve full message contents and metadata. `SoftgramArchivedMessage` currently stores text,
   selected placement metadata and image/file payloads, not all message attributes, forward data,
   service messages or arbitrary media. Its `isMediaIncomplete` is conservative. Until a richer
   format is available, a result using that type must be labelled incomplete.
4. Fetch each required media resource using `fetchedMediaResource` with a message-backed
   `MediaResourceReference`, then verify and durably copy it outside the cache. Resources may have
   no declared size; unsupported, unavailable or changed resources must prevent the operation
   from being called complete. Bind media copies to the snapshot generation so clearing a separate
   archive or another generation cannot remove their only copy.
5. Check filesystem free capacity on the MediaBox volume and the configured storage budget before
   writing and during preparation. `FileManager.attributesOfFileSystem` and `.systemFreeSize` are
   used by the current deletion prototype. Ordinary archive inventory now includes legacy records,
   every edit-media generation and retained orphan files; oldest-first eviction affects ordinary unpinned
   copies only. Whole-chat generations still need their own complete durable ownership and eviction policy.
   Failed copies, low disk space, cancellation and app termination must leave the live chat intact.
6. In a Postbox transaction, verify that the chat, history generation and prepared copies still
   correspond to the originally selected operation before publishing the durable snapshot and
   queuing the remote request. Network responses, partial batches and restart recovery need their
   own durable operation identity and acknowledgement; local signal completion is not acceptance.
   See `shadow-storage-deletion-confirmation.md`.
7. Keep each saved generation independently viewable and removable. A resumed conversation stays
   live and separate, with the agreed boundary before old history. Removing one generation must
   suppress recapture of that same saved content without affecting a new generation or live chat.

Tests need to cover incomplete or changing history, a hole that makes no progress, unavailable media,
unknown size, full disk, cancellation/restart at each stage, concurrent edits or deletions, two
consecutive snapshots of the same peer, partial RPC failure, and both sync paths. Visual checks and
signed-device tests remain necessary for UI and real server behaviour.
