import Foundation
import Postbox
import SwiftSignalKit

/// The inventory and mutations share one transaction with media publication. Only exact,
/// immutable generations returned here may be unlinked after commit.
func softgramRemoveInventoryRecords(transaction: Transaction, inventory: SoftgramArchiveInventory, selected: Set<MessageId>, mediaOnly: Bool = false, automatic: Bool = false) -> [SoftgramShadowMediaReference] {
    let allowed = Set(inventory.candidates.filter { !$0.pinned && selected.contains($0.id) }.map { $0.id })
    guard !allowed.isEmpty else { return [] }
    let cleanup = allowed.flatMap { inventory.references[$0] ?? [] }
    guard SoftgramArchiveCleanup.register(transaction: transaction, references: cleanup) else { return [] }
    var removed: [SoftgramShadowMediaReference] = []
    for peerId in Set(allowed.map { $0.peerId }) {
        let original = inventory.deleted[peerId] ?? []
        let remaining = original.compactMap { record -> SoftgramArchivedMessage? in
            guard allowed.contains(record.id) else { return record }
            return mediaOnly ? record.withoutSavedMedia() : nil
        }
        if remaining.isEmpty {
            transaction.removeItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId))
        } else {
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId), entry: SoftgramMessageArchive.encodeRecords(remaining))
        }
        SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peerId, messages: remaining)
        for id in allowed where id.peerId == peerId {
            let revisions = inventory.revisions[id] ?? []
            let key = SoftgramMessageArchive.revisionsKey(id)
            if mediaOnly {
                let updated = revisions.map { revision -> SoftgramMessageRevision in
                    guard let snapshot = revision.snapshot else { return revision }
                    return revision.withSnapshot(snapshot.withoutSavedMedia())
                }
                if !updated.isEmpty {
                    transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(updated))
                }
                SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: id, timestamp: revisions.first?.timestamp ?? 0, revisions: updated)
            } else {
                transaction.removeItemCacheEntry(id: key)
                SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: id, timestamp: 0, revisions: [])
                // Full manual cleanup keeps its previous per-message suppression policy.
                // Eviction of edit-only data permits future edits to be saved. Neither path
                // decodes opaque stored media/attributes merely to delete its local copies.
                if !automatic || original.contains(where: { $0.id == id }) {
                    SoftgramMessageArchive.suppress(id, transaction: transaction)
                }
            }
            removed.append(contentsOf: inventory.references[id] ?? [])
        }
    }
    return removed
}

/// Retained bytes (unknown files, control records, other archive types) consume space but
/// are never eviction candidates. A limit may remain exceeded when only protected data remains.
func softgramEnforceArchiveLimit(transaction: Transaction, mediaBox: MediaBox, limit: Int64?) -> [SoftgramShadowMediaReference] {
    // An interrupted or still-running preparation owns staged files this scan cannot attribute
    // to saved copies. Wait until recovery or its owner has resolved them.
    guard let pending = SoftgramArchiveCleanup.pending(transaction: transaction), pending.isEmpty,
          SoftgramDeletionJournal.read(transaction: transaction)?.isEmpty ?? false,
          let limit, limit >= 0,
          let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: mediaBox) else { return [] }
    // Staging files can grow while this scan runs. Wait for publication rather than evicting
    // unrelated saved copies based on a transient, duplicated staging size.
    let snapshots = inventory.deleted.values.flatMap { $0 } + inventory.revisions.values.flatMap { $0.compactMap { $0.snapshot } }
    guard !snapshots.contains(where: { $0.mediaCaptureId != nil }) else { return [] }
    let available = max(0, limit - inventory.retainedBytes)
    guard let plan = softgramOldestFirstEviction(inventory.candidates, limit: available) else { return [] }
    return softgramRemoveInventoryRecords(transaction: transaction, inventory: inventory, selected: Set(plan.selected), automatic: true)
}

private final class SoftgramArchiveMaintenanceContext {
    private let postbox: Postbox
    private let queue = Queue(name: "SoftgramArchiveMaintenance")
    private let events = MetaDisposable()
    private let operation = MetaDisposable()
    private var running = false
    private var dirty = false
    private var disposed = false

    init(postbox: Postbox) {
        self.postbox = postbox
    }

    func start() {
        SoftgramMediaPool.scheduleReconcile(postbox: self.postbox)
        self.events.set((combineLatest(self.postbox.combinedView(keys: [.cachedItem(SoftgramArchiveIndex.peersKey)]), ShadowStorageSettings.changes)
        |> deliverOn(self.queue)).start(next: { [weak self] _ in
            guard let self else { return }
            self.dirty = true
            self.runIfNeeded()
        }))
    }

    private func runIfNeeded() {
        assert(self.queue.isCurrent())
        guard !self.disposed, !self.running, self.dirty else { return }
        self.running = true
        self.dirty = false
        let postbox = self.postbox
        self.operation.set((postbox.transaction { transaction -> [SoftgramShadowMediaReference] in
            // Crash recovery is separate from the cleanup journal and ordinary orphan accounting.
            let _ = SoftgramDeletionJournal.recover(transaction: transaction, mediaBox: postbox.mediaBox)
            guard let pending = SoftgramArchiveCleanup.pending(transaction: transaction) else { return [] }
            if !pending.isEmpty { return pending }
            // Step F1 (docs/shadow-storage-local-copies-design.md): there is NO global Shadow Storage limit any more.
            // Saved copies are only ever removed by the user's hand; this maintenance pass finishes crash recovery and
            // journaled cleanups only and never evicts. `softgramEnforceArchiveLimit` stays as an explicit tool.
            return []
        }
        |> mapToSignal { removed -> Signal<Bool, NoError> in
            return SoftgramArchiveCleanup.finish(postbox: postbox, references: removed)
            |> mapToSignal { _ in
                return postbox.transaction { transaction -> Bool in
                    guard !removed.isEmpty, let pending = SoftgramArchiveCleanup.pending(transaction: transaction) else { return false }
                    return pending.isEmpty
                }
            }
        }
        |> deliverOn(self.queue)).start(next: { progressed in
            self.dirty = self.dirty || progressed
        }, completed: {
            self.operation.set(nil)
            self.running = false
            // Queue.async can run inline; dispatch explicitly to avoid recursive completion.
            self.queue.after(0.01) { self.runIfNeeded() }
        }))
    }

    func dispose() {
        self.events.dispose()
        // Finish a committed unlink batch even when its account subscription disappears.
        self.queue.async {
            self.disposed = true
        }
    }
}

func managedSoftgramArchiveStorage(postbox: Postbox) -> Signal<Void, NoError> {
    return Signal { _ in
        let context = SoftgramArchiveMaintenanceContext(postbox: postbox)
        context.start()
        return ActionDisposable { context.dispose() }
    }
}
