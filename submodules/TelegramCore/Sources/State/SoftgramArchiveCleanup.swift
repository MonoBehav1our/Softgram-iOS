import Foundation
import Postbox
import SwiftSignalKit

// Local copies (docs/shadow-storage-local-copies-design.md): the continuous per-peer copy lives in item-cache collection -3
// and in `<basePath>-shadow-copy`, which this file never reads, counts, evicts or removes. Those records are pinned by
// construction; the old global archive limit neither counts nor evicts them. Keep it that way.
/// Durable ownership of files between metadata removal and unlink. On restart the main
/// app retries this journal before considering another eviction batch.
enum SoftgramArchiveCleanup {
    static let key = ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.cleanup.v1"))

    static func pending(transaction: Transaction) -> [SoftgramShadowMediaReference]? {
        guard let entry = transaction.retrieveItemCacheEntry(id: key) else { return [] }
        return SoftgramArchiveInventory.decodeRecords(SoftgramShadowMediaReference.self, from: entry)
    }

    static func register(transaction: Transaction, references: [SoftgramShadowMediaReference]) -> Bool {
        guard var current = pending(transaction: transaction) else { return false }
        guard !references.isEmpty else { return true }
        for reference in references where !reference.generations.isEmpty && !current.contains(reference) { current.append(reference) }
        transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(current))
        return true
    }

    static func finish(postbox: Postbox, references: [SoftgramShadowMediaReference]) -> Signal<Void, NoError> {
        return Signal<Void, NoError>.single(())
        |> deliverOn(SoftgramShadowMedia.restoreQueue)
        |> map { _ -> [SoftgramShadowMediaReference] in
            var completed: [SoftgramShadowMediaReference] = []
            for reference in references {
                SoftgramShadowMedia.remove(reference: reference, mediaBox: postbox.mediaBox)
                if SoftgramShadowMedia.isRemoved(reference: reference, mediaBox: postbox.mediaBox) { completed.append(reference) }
            }
            return completed
        }
        |> mapToSignal { completed -> Signal<[String], NoError> in
            return postbox.transaction { transaction -> [String] in
                guard let pending = pending(transaction: transaction) else { return [] }
                let remaining = pending.filter { !completed.contains($0) }
                if remaining.isEmpty {
                    transaction.removeItemCacheEntry(id: key)
                } else {
                    transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(remaining))
                }
                // Step L: the generation directories are gone; drop their pool references (manifest deleted first).
                return SoftgramMediaPool.releaseGenerations(transaction: transaction, mediaBox: postbox.mediaBox, references: completed)
            }
        }
        |> map { zeroed -> Void in
            // The unlink of unreferenced blobs happens after the transaction above committed.
            SoftgramMediaPool.collect(postbox: postbox, hashes: zeroed)
        }
        |> map { _ in SoftgramArchiveStorageUpdates.publish() }
    }
}

enum SoftgramArchiveStorageUpdates {
    private static let revision = Atomic<Int>(value: 0)
    private static let promise = ValuePromise<Int>(0, ignoreRepeated: true)
    static var changes: Signal<Int, NoError> { return promise.get() }
    static func publish() { promise.set(revision.modify { $0 &+ 1 }) }
}
