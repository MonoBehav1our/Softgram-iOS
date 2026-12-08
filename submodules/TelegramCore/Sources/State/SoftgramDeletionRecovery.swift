import Foundation
import Postbox

/// Durable ownership of one interrupted-prepare candidate. Staging and generation directories
/// carry the operation ID, so only paths this entry names can ever be removed by recovery;
/// unrelated staged or unindexed files stay under the ordinary (retained-bytes) accounting.
struct SoftgramDeletionJournalEntry: Codable, Equatable {
    let operationId: String
    let peerId: PeerId
    let messageIds: [MessageId]
}

/// Operations of this process that are still preparing or publishing. Recovery must not
/// treat their staged files as abandoned.
enum SoftgramDeletionActiveOperations {
    private static let lock = NSLock()
    private static var ids = Set<String>()

    static func begin(_ id: String) {
        self.lock.lock()
        self.ids.insert(id)
        self.lock.unlock()
    }

    static func finish(_ id: String) {
        self.lock.lock()
        self.ids.remove(id)
        self.lock.unlock()
    }

    static func contains(_ id: String) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.ids.contains(id)
    }
}

enum SoftgramDeletionJournal {
    static let key = ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.prepare.v1"))

    /// Nil means the journal is damaged: callers fail closed and delete nothing.
    static func read(transaction: Transaction) -> [SoftgramDeletionJournalEntry]? {
        guard let entry = transaction.retrieveItemCacheEntry(id: self.key) else { return [] }
        return SoftgramArchiveInventory.decodeRecords(SoftgramDeletionJournalEntry.self, from: entry)
    }

    /// Records ownership before any file is created. Overlapping selections are rejected so one
    /// message never has two preparations whose files could be confused.
    static func begin(transaction: Transaction, entry: SoftgramDeletionJournalEntry) -> Bool {
        guard var current = self.read(transaction: transaction),
              !current.contains(where: { $0.operationId == entry.operationId || !Set($0.messageIds).isDisjoint(with: entry.messageIds) }) else { return false }
        current.append(entry)
        transaction.putItemCacheEntry(id: self.key, entry: SoftgramMessageArchive.encodeRecords(current))
        return true
    }

    static func end(transaction: Transaction, operationId: String) {
        guard let current = self.read(transaction: transaction) else { return }
        let remaining = current.filter { $0.operationId != operationId }
        guard remaining.count != current.count else { return }
        if remaining.isEmpty {
            transaction.removeItemCacheEntry(id: self.key)
        } else {
            transaction.putItemCacheEntry(id: self.key, entry: SoftgramMessageArchive.encodeRecords(remaining))
        }
    }

    /// Messages whose copies are being prepared or recovered. Cleanup and eviction skip them.
    static func pinnedMessages(transaction: Transaction) -> Set<MessageId> {
        return Set((self.read(transaction: transaction) ?? []).flatMap { $0.messageIds })
    }

    static func stagingPath(mediaBox: MediaBox, operationId: String) -> String {
        return mediaBox.basePath + "-shadow/.stage-delete-" + operationId
    }

    static func generationPaths(mediaBox: MediaBox, entry: SoftgramDeletionJournalEntry) -> [String] {
        return entry.messageIds.map { id in
            mediaBox.basePath + "-shadow/\(id.peerId.toInt64())_\(id.namespace)_\(id.id).gen-" + entry.operationId
        }
    }

    private static func exists(_ path: String) -> Bool {
        // A dangling symlink is still an entry that must be journaled until it is unlinked.
        return (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    /// Resolves entries left by a process that stopped while preparing or publishing. An
    /// operation that reached its commit keeps its published copies (the pending status owns
    /// them); only its leftover staging is removed. An uncommitted one never became visible, so
    /// the exact directories it named are removed. Returns whether anything is still unresolved
    /// (an in-flight operation, a failed unlink or a damaged journal), which blocks eviction.
    static func recover(transaction: Transaction, mediaBox: MediaBox) -> Bool {
        guard let entries = self.read(transaction: transaction) else { return true }
        var unresolved = false
        for entry in entries {
            if SoftgramDeletionActiveOperations.contains(entry.operationId) {
                unresolved = true
                continue
            }
            let committed = ShadowDeletionTracking.read(transaction: transaction, id: entry.operationId) != nil
            let referenced: Bool
            if let archive = transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(entry.peerId)) {
                guard let records = SoftgramArchiveInventory.decodeRecords(SoftgramArchivedMessage.self, from: archive) else {
                    unresolved = true
                    continue
                }
                referenced = records.contains { $0.mediaStorageGeneration == entry.operationId }
            } else {
                referenced = false
            }
            var paths = [self.stagingPath(mediaBox: mediaBox, operationId: entry.operationId)]
            if !committed && !referenced {
                paths += self.generationPaths(mediaBox: mediaBox, entry: entry)
            }
            for path in paths where self.exists(path) {
                try? FileManager.default.removeItem(atPath: path)
            }
            if paths.contains(where: { self.exists($0) }) {
                unresolved = true
            } else {
                self.end(transaction: transaction, operationId: entry.operationId)
            }
        }
        return unresolved
    }
}
