import Foundation
import Postbox

// Transactional directory for the existing text archive. Sizes are encoded payload sizes, not
// filesystem allocation, and exclude media. Legacy entries are indexed lazily as they are read or
// modified; until a migration can enumerate every peer this directory is not a complete inventory.
struct SoftgramArchiveIndexEntry: Codable, Equatable {
    let messageId: MessageId
    let timestamp: Int32
    let deletedBytes: Int64
    let revisionBytes: Int64
}

private struct SoftgramArchiveIndexPeers: Codable {
    var peerIds: [Int64]
    var generation: Int64?
}

enum SoftgramArchiveIndex {
    static let peersKey = ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.index.peers.v1"))

    private static func peerKey(_ peerId: PeerId) -> ItemCacheEntryId {
        let key = ValueBoxKey(length: 1 + 8)
        key.setInt8(0, value: 2)
        key.setInt64(1, value: peerId.toInt64())
        return ItemCacheEntryId(collectionId: -1, key: key)
    }

    static func peerIds(transaction: Transaction) -> [PeerId] {
        return (transaction.retrieveItemCacheEntry(id: peersKey)?.get(SoftgramArchiveIndexPeers.self)?.peerIds ?? []).map { PeerId($0) }
    }

    static func entries(transaction: Transaction, peerId: PeerId) -> [SoftgramArchiveIndexEntry] {
        return SoftgramMessageArchive.readRecords(SoftgramArchiveIndexEntry.self, from: transaction.retrieveItemCacheEntry(id: peerKey(peerId)))
    }

    /// Returns nil rather than undercounting if an index entry or the accumulated size is invalid.
    /// This covers indexed records and completed media only; legacy records outside the index and
    /// orphaned files are not included. It must not be used as proof of physical free space.
    static func totalBytes(transaction: Transaction, mediaBox: MediaBox) -> Int64? {
        var total: Int64 = 0
        for peerId in peerIds(transaction: transaction) {
            let archived = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
            var records: [MessageId: SoftgramArchivedMessage] = [:]
            for record in archived {
                guard records.updateValue(record, forKey: record.id) == nil else { return nil }
            }
            for entry in entries(transaction: transaction, peerId: peerId) {
                let record = records[entry.messageId]
                guard entry.deletedBytes == 0 || record != nil,
                      let mediaBytes = SoftgramShadowMedia.verifiedSize(messageId: entry.messageId, generation: record?.mediaStorageGeneration, mediaBox: mediaBox, requireDirectory: !(record?.mediaRecords.isEmpty ?? true)) else { return nil }
                for size in [entry.deletedBytes, entry.revisionBytes, mediaBytes] {
                    guard size >= 0 else { return nil }
                    let (sum, overflow) = total.addingReportingOverflow(size)
                    guard !overflow else { return nil }
                    total = sum
                }
            }
        }
        return total
    }

    static func notifyChange(transaction: Transaction) {
        let current = transaction.retrieveItemCacheEntry(id: peersKey)?.get(SoftgramArchiveIndexPeers.self)
        if let entry = CodableEntry(SoftgramArchiveIndexPeers(peerIds: current?.peerIds ?? [], generation: (current?.generation ?? 0) &+ 1)) {
            transaction.putItemCacheEntry(id: peersKey, entry: entry)
        }
    }

    private static func save(transaction: Transaction, peerId: PeerId, entries: [SoftgramArchiveIndexEntry]) {
        let key = peerKey(peerId)
        var peers = Set(peerIds(transaction: transaction).map { $0.toInt64() })
        if entries.isEmpty {
            transaction.removeItemCacheEntry(id: key)
            peers.remove(peerId.toInt64())
        } else {
            transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(entries.sorted { $0.messageId < $1.messageId }))
            peers.insert(peerId.toInt64())
        }
        if peers.isEmpty {
            transaction.removeItemCacheEntry(id: peersKey)
        } else if let value = CodableEntry(SoftgramArchiveIndexPeers(peerIds: peers.sorted(), generation: (transaction.retrieveItemCacheEntry(id: peersKey)?.get(SoftgramArchiveIndexPeers.self)?.generation ?? 0) &+ 1)) {
            transaction.putItemCacheEntry(id: peersKey, entry: value)
        }
    }

    static func updateDeleted(transaction: Transaction, peerId: PeerId, messages: [SoftgramArchivedMessage]) {
        var entries = Dictionary(entries(transaction: transaction, peerId: peerId).map { ($0.messageId, $0) }, uniquingKeysWith: { _, last in last })
        let currentIds = Set(messages.map { $0.id })
        for (id, previous) in entries where previous.deletedBytes > 0 && !currentIds.contains(id) {
            if previous.revisionBytes == 0 {
                entries.removeValue(forKey: id)
            } else {
                entries[id] = SoftgramArchiveIndexEntry(messageId: id, timestamp: previous.timestamp, deletedBytes: 0, revisionBytes: previous.revisionBytes)
            }
        }
        for message in messages {
            let size = Int64(SoftgramMessageArchive.encodeRecords([message]).data.count)
            entries[message.id] = SoftgramArchiveIndexEntry(messageId: message.id, timestamp: message.timestamp, deletedBytes: size, revisionBytes: entries[message.id]?.revisionBytes ?? 0)
        }
        save(transaction: transaction, peerId: peerId, entries: Array(entries.values))
    }

    static func updateRevisions(transaction: Transaction, id: MessageId, timestamp: Int32, revisions: [SoftgramMessageRevision]) {
        var entries = Dictionary(entries(transaction: transaction, peerId: id.peerId).map { ($0.messageId, $0) }, uniquingKeysWith: { _, last in last })
        let previous = entries[id]
        let size = revisions.isEmpty ? 0 : Int64(SoftgramMessageArchive.encodeRecords(revisions).data.count)
        if size == 0 && (previous?.deletedBytes ?? 0) == 0 {
            entries.removeValue(forKey: id)
        } else {
            entries[id] = SoftgramArchiveIndexEntry(messageId: id, timestamp: previous?.timestamp ?? timestamp, deletedBytes: previous?.deletedBytes ?? 0, revisionBytes: size)
        }
        save(transaction: transaction, peerId: id.peerId, entries: Array(entries.values))
    }
}
