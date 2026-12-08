import Foundation
import CryptoKit
import Postbox

/// Remembers which removed edit versions were already copied into the archive. The content
/// fingerprint deliberately excludes revision and media-capture identity, which can change
/// after an asynchronous capture finishes.
enum SoftgramRevisionSuppression {
    private struct Record: Codable {
        let signatures: [String]
    }

    private struct FingerprintInput: Codable {
        let text: String
        let timestamp: Int32
        let attributes: [Data]
        let media: [Data]
    }

    private static func entryId(_ id: MessageId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.revision.suppressed.\(id.peerId.toInt64()).\(id.namespace).\(id.id)"))
    }

    private static func signature(_ revision: SoftgramMessageRevision) -> String? {
        let snapshot = revision.snapshot
        let input = FingerprintInput(
            text: revision.text,
            timestamp: revision.timestamp,
            attributes: softgramArchiveEditAttributes(snapshot?.metadata?.attributes ?? []),
            media: softgramArchiveMediaContent((snapshot?.mediaDescriptors ?? snapshot?.mediaRecords ?? []).compactMap { $0.decode() })
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(input) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func contains(transaction: Transaction, id: MessageId, revision: SoftgramMessageRevision) -> Bool {
        guard let signature = signature(revision) else { return false }
        let record = transaction.retrieveItemCacheEntry(id: entryId(id))?.get(Record.self)
        return record?.signatures.contains(signature) ?? false
    }

    static func add(transaction: Transaction, id: MessageId, revisions: [SoftgramMessageRevision]) {
        let key = entryId(id)
        var signatures = Set(transaction.retrieveItemCacheEntry(id: key)?.get(Record.self)?.signatures ?? [])
        for revision in revisions {
            if let value = signature(revision) { signatures.insert(value) }
        }
        guard let record = CodableEntry(Record(signatures: signatures.sorted())) else { return }
        transaction.putItemCacheEntry(id: key, entry: record)
    }
}
