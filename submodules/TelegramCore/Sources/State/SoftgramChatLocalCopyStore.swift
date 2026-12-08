import Foundation
import Postbox
import SwiftSignalKit

// Step C1: the continuous per-peer local copy (storage, ordered reading, space status). Capture lives in
// SoftgramChatLocalCopyCapture.swift, attachment bytes in SoftgramChatLocalCopyMedia.swift.
//
// Everything is in item-cache collection -3 (NEVER -1: archive inventory counts every unknown entry of -1) under
// versioned keys; attachment bytes live in `<mediaBox.basePath>-shadow-copy/`, a directory the old archive inventory,
// cleanup and eviction never walk. Together that makes the copy pinned: no existing cleanup/eviction code can see it,
// and the old global archive limit neither counts nor evicts it. Only a future user-initiated cleanup removes it.
//
// Keys (peer = PeerId.toInt64()):
//   shadow.copy.v1.msg.<peer>.<namespace>.<id>      one record per captured message
//   shadow.copy.v1.idx.<peer>.<namespace>.<bucket>  index chunk (bucket = id >> 10): ordered reading
//   shadow.copy.v1.buckets.<peer>                    list of existing chunks
//   shadow.copy.v1.meta.<peer>                       message count + revision (bumped by every record write)
//   shadow.copy.v1.status.<peer>                     space-attention status (absent = no attention needed)

public struct SoftgramChatLocalCopyAttachment: Equatable {
    public enum Status: String, Equatable {
        /// Bytes are stored durably.
        case saved
        /// A copy is in flight.
        case pending
        /// The resource was not complete in the cache (or changed length); never fabricated. Retry later.
        case unavailable
        /// The kind toggle was off at capture time (a user choice, not an incompleteness).
        case skippedKindDisabled
        case skippedSizeLimit
        case skippedLowSpace
    }

    public let kind: SoftgramChatLocalCopyAttachmentKind
    public let status: Status
    /// Bytes stored (0 unless saved).
    public let byteSize: Int64
    /// Index into the message's `media` list.
    public let mediaIndex: Int32
}

public struct SoftgramChatLocalCopyMessage: Equatable {
    public let id: MessageId
    public let timestamp: Int32
    public let text: String
    public let isIncoming: Bool
    public let authorId: PeerId?
    public let threadId: Int64?
    public let attachments: [SoftgramChatLocalCopyAttachment]
    /// Bytes charged to the ledger's text bucket for this message.
    public let textBytes: Int64
    /// True when an attachment is pending, unavailable, or skipped by size limit or low space.
    public let hasIncompleteAttachments: Bool
    /// Text, entities, author, forward and reply metadata in the existing archive encoding.
    public let archivedMessage: SoftgramArchivedMessage
}

public struct SoftgramChatLocalCopySpaceStatus: Equatable {
    public enum Reason: String, Equatable {
        case lowDeviceSpace
        case sizeLimitReached
    }

    public let needsSpaceAttention: Bool
    public let reason: Reason?

    public init(reason: Reason?) {
        self.needsSpaceAttention = reason != nil
        self.reason = reason
    }

    public static var none: SoftgramChatLocalCopySpaceStatus { return SoftgramChatLocalCopySpaceStatus(reason: nil) }
}

struct SoftgramChatLocalCopyAttachmentRecord: Codable, Equatable {
    var descriptorIndex: Int32
    var mediaIndex: Int32
    var kind: String
    var state: String
    var savedBytes: Int64
    var expectedSize: Int64?
    /// Step L: SHA-256 (64 lowercase hex) of the content when the bytes live in the shared pool; nil for legacy
    /// per-message files (`att-<descriptorIndex>` only). `poolLength` is the pool file's length (== savedBytes).
    var poolHash: String? = nil
    var poolLength: Int64? = nil
}

struct SoftgramChatLocalCopyRecord: Codable, Equatable {
    var message: SoftgramArchivedMessage
    var attachments: [SoftgramChatLocalCopyAttachmentRecord]
    var textBytes: Int64
    var editDate: Int32?
    var isPinned: Bool
    var pendingAttemptId: String?
}

private struct SoftgramChatLocalCopyIndexEntry: Codable, Equatable {
    var namespace: Int32
    var id: Int32
    var timestamp: Int32
}

private struct SoftgramChatLocalCopyIndexChunk: Codable {
    var entries: [SoftgramChatLocalCopyIndexEntry]
}

private struct SoftgramChatLocalCopyBuckets: Codable {
    var values: [Int64]
}

private struct SoftgramChatLocalCopyMeta: Codable {
    var count: Int64
    var revision: Int64
}

private struct SoftgramChatLocalCopyStatusRecord: Codable {
    var reason: String
}

extension SoftgramChatLocalCopyStore {
    static func messageKey(_ id: MessageId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.msg.\(id.peerId.toInt64()).\(id.namespace).\(id.id)"))
    }

    private static func indexKey(peerId: PeerId, namespace: Int32, bucket: Int32) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.idx.\(peerId.toInt64()).\(namespace).\(bucket)"))
    }

    private static func bucketsKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.buckets.\(peerId.toInt64())"))
    }

    static func metaKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.meta.\(peerId.toInt64())"))
    }

    static func statusKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.status.\(peerId.toInt64())"))
    }

    /// The policy when the peer's copy is enabled; one key lookup, nil for every peer without a copy.
    static func enabledPolicy(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyPolicy? {
        guard let entry = transaction.retrieveItemCacheEntry(id: policyKey(peerId)),
              let policy = entry.get(SoftgramChatLocalCopyPolicy.self), policy.enabled else {
            return nil
        }
        return policy
    }

    static func readRecord(transaction: Transaction, id: MessageId) -> SoftgramChatLocalCopyRecord? {
        return SoftgramMessageArchive.readRecords(SoftgramChatLocalCopyRecord.self, from: transaction.retrieveItemCacheEntry(id: messageKey(id))).first
    }

    static func writeRecord(transaction: Transaction, record: SoftgramChatLocalCopyRecord, isNew: Bool) {
        let id = record.message.id
        transaction.putItemCacheEntry(id: messageKey(id), entry: SoftgramMessageArchive.encodeRecords([record]))
        if isNew {
            self.addToIndex(transaction: transaction, id: id, timestamp: record.message.timestamp)
        }
        var meta = transaction.retrieveItemCacheEntry(id: metaKey(id.peerId))?.get(SoftgramChatLocalCopyMeta.self) ?? SoftgramChatLocalCopyMeta(count: 0, revision: 0)
        if isNew { meta.count += 1 }
        meta.revision &+= 1
        if let entry = CodableEntry(meta) {
            transaction.putItemCacheEntry(id: metaKey(id.peerId), entry: entry)
        }
    }

    private static func removeFromIndex(transaction: Transaction, id: MessageId) {
        let bucket = id.id >> 10
        let key = indexKey(peerId: id.peerId, namespace: id.namespace, bucket: bucket)
        guard var chunk = transaction.retrieveItemCacheEntry(id: key)?.get(SoftgramChatLocalCopyIndexChunk.self) else { return }
        chunk.entries.removeAll { $0.namespace == id.namespace && $0.id == id.id }
        if chunk.entries.isEmpty {
            transaction.removeItemCacheEntry(id: key)
            var buckets = transaction.retrieveItemCacheEntry(id: bucketsKey(id.peerId))?.get(SoftgramChatLocalCopyBuckets.self)?.values ?? []
            let value = (Int64(id.namespace) << 32) | Int64(UInt32(bitPattern: bucket))
            buckets.removeAll { $0 == value }
            if buckets.isEmpty {
                transaction.removeItemCacheEntry(id: bucketsKey(id.peerId))
            } else if let entry = CodableEntry(SoftgramChatLocalCopyBuckets(values: buckets)) {
                transaction.putItemCacheEntry(id: bucketsKey(id.peerId), entry: entry)
            }
        } else if let entry = CodableEntry(chunk) {
            transaction.putItemCacheEntry(id: key, entry: entry)
        }
    }

    /// Step L: removes one message from the copy (record, index entry, count, ledger bytes, edit revisions, its files)
    /// and drops its pool references. Returns the pool hashes whose count reached zero: the caller runs
    /// `SoftgramMediaPool.collect(postbox:hashes:)` AFTER this transaction commits. No-op (empty) for an unknown id.
    @discardableResult
    static func removeMessage(transaction: Transaction, mediaBox: MediaBox, id: MessageId) -> [String] {
        guard let record = readRecord(transaction: transaction, id: id) else { return [] }
        // Files first (links and legacy copies), then the references (remove-ref-after-delete).
        try? FileManager.default.removeItem(atPath: SoftgramChatLocalCopyMedia.messageDirectory(mediaBox: mediaBox, id: id))
        var zeroed: [String] = []
        var pooledFiles: Int64 = 0
        var pooledBytes: Int64 = 0
        var kindBytes: [(SoftgramChatLocalCopyAttachmentKind, Int64)] = []
        for attachment in record.attachments where attachment.state == SoftgramChatLocalCopyAttachment.Status.saved.rawValue {
            if let kind = SoftgramChatLocalCopyAttachmentKind(rawValue: attachment.kind) {
                kindBytes.append((kind, attachment.savedBytes))
            }
            if let hash = attachment.poolHash {
                pooledFiles += 1
                pooledBytes += attachment.poolLength ?? attachment.savedBytes
                if SoftgramMediaPool.releaseRef(transaction: transaction, hash: hash) { zeroed.append(hash) }
            }
        }
        if pooledFiles != 0 {
            SoftgramMediaPool.adjustPeer(transaction: transaction, peerId: id.peerId, files: -pooledFiles, bytes: -pooledBytes)
        }
        adjustLedger(transaction: transaction, peerId: id.peerId) { ledger in
            ledger.adjust(textBytes: -record.textBytes)
            for (kind, bytes) in kindBytes { ledger.adjust(kind: kind, bytes: -bytes) }
        }
        transaction.removeItemCacheEntry(id: messageKey(id))
        removeFromIndex(transaction: transaction, id: id)
        SoftgramChatLocalCopyRevisions.removeAll(transaction: transaction, id: id)
        var meta = transaction.retrieveItemCacheEntry(id: metaKey(id.peerId))?.get(SoftgramChatLocalCopyMeta.self) ?? SoftgramChatLocalCopyMeta(count: 0, revision: 0)
        meta.count = max(0, meta.count - 1)
        meta.revision &+= 1
        if let entry = CodableEntry(meta) {
            transaction.putItemCacheEntry(id: metaKey(id.peerId), entry: entry)
        }
        return zeroed
    }

    /// Removes every message of the peer's copy (pool references dropped, ledger emptied). Same return contract.
    @discardableResult
    static func removeAllMessages(transaction: Transaction, mediaBox: MediaBox, peerId: PeerId) -> [String] {
        var zeroed: [String] = []
        for id in messageIds(transaction: transaction, peerId: peerId) {
            zeroed += removeMessage(transaction: transaction, mediaBox: mediaBox, id: id)
        }
        try? FileManager.default.removeItem(atPath: SoftgramChatLocalCopyMedia.root(mediaBox: mediaBox) + "/\(peerId.toInt64())")
        return zeroed
    }

    private static func addToIndex(transaction: Transaction, id: MessageId, timestamp: Int32) {
        let bucket = id.id >> 10
        let key = indexKey(peerId: id.peerId, namespace: id.namespace, bucket: bucket)
        var chunk = transaction.retrieveItemCacheEntry(id: key)?.get(SoftgramChatLocalCopyIndexChunk.self)
        let wasNew = chunk == nil
        var entries = chunk?.entries ?? []
        if !entries.contains(where: { $0.namespace == id.namespace && $0.id == id.id }) {
            entries.append(SoftgramChatLocalCopyIndexEntry(namespace: id.namespace, id: id.id, timestamp: timestamp))
        }
        chunk = SoftgramChatLocalCopyIndexChunk(entries: entries)
        if let chunk, let entry = CodableEntry(chunk) {
            transaction.putItemCacheEntry(id: key, entry: entry)
        }
        if wasNew {
            var buckets = transaction.retrieveItemCacheEntry(id: bucketsKey(id.peerId))?.get(SoftgramChatLocalCopyBuckets.self)?.values ?? []
            buckets.append((Int64(id.namespace) << 32) | Int64(UInt32(bitPattern: bucket)))
            if let entry = CodableEntry(SoftgramChatLocalCopyBuckets(values: buckets)) {
                transaction.putItemCacheEntry(id: bucketsKey(id.peerId), entry: entry)
            }
        }
    }

    /// Number of copied messages of the peer.
    public static func messageCount(transaction: Transaction, peerId: PeerId) -> Int {
        return Int(transaction.retrieveItemCacheEntry(id: metaKey(peerId))?.get(SoftgramChatLocalCopyMeta.self)?.count ?? 0)
    }

    /// Ids of the peer's copied messages, oldest first: ordered by (timestamp, namespace, id).
    public static func messageIds(transaction: Transaction, peerId: PeerId) -> [MessageId] {
        let buckets = transaction.retrieveItemCacheEntry(id: bucketsKey(peerId))?.get(SoftgramChatLocalCopyBuckets.self)?.values ?? []
        var all: [SoftgramChatLocalCopyIndexEntry] = []
        for value in buckets {
            let namespace = Int32(truncatingIfNeeded: value >> 32)
            let bucket = Int32(bitPattern: UInt32(truncatingIfNeeded: value))
            if let chunk = transaction.retrieveItemCacheEntry(id: indexKey(peerId: peerId, namespace: namespace, bucket: bucket))?.get(SoftgramChatLocalCopyIndexChunk.self) {
                all.append(contentsOf: chunk.entries)
            }
        }
        all.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            if lhs.namespace != rhs.namespace { return lhs.namespace < rhs.namespace }
            return lhs.id < rhs.id
        }
        return all.map { MessageId(peerId: peerId, namespace: $0.namespace, id: $0.id) }
    }

    static func publicMessage(_ record: SoftgramChatLocalCopyRecord) -> SoftgramChatLocalCopyMessage {
        let attachments = record.attachments.compactMap { value -> SoftgramChatLocalCopyAttachment? in
            guard let kind = SoftgramChatLocalCopyAttachmentKind(rawValue: value.kind),
                  let status = SoftgramChatLocalCopyAttachment.Status(rawValue: value.state) else { return nil }
            return SoftgramChatLocalCopyAttachment(kind: kind, status: status, byteSize: value.savedBytes, mediaIndex: value.mediaIndex)
        }
        let incomplete = attachments.contains { $0.status == .pending || $0.status == .unavailable || $0.status == .skippedSizeLimit || $0.status == .skippedLowSpace }
        let message = record.message
        return SoftgramChatLocalCopyMessage(id: message.id, timestamp: message.timestamp, text: message.text, isIncoming: message.isIncoming, authorId: message.authorId, threadId: message.threadId, attachments: attachments, textBytes: record.textBytes, hasIncompleteAttachments: incomplete, archivedMessage: message)
    }

    public static func message(transaction: Transaction, id: MessageId) -> SoftgramChatLocalCopyMessage? {
        return readRecord(transaction: transaction, id: id).map(publicMessage)
    }

    /// Copied messages oldest first; `offset`/`limit` window the ordered list.
    public static func messages(transaction: Transaction, peerId: PeerId, offset: Int = 0, limit: Int? = nil) -> [SoftgramChatLocalCopyMessage] {
        let ids = messageIds(transaction: transaction, peerId: peerId)
        let start = min(max(0, offset), ids.count)
        let end = limit.map { min(ids.count, start + max(0, $0)) } ?? ids.count
        return ids[start ..< end].compactMap { message(transaction: transaction, id: $0) }
    }

    public static func spaceStatus(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopySpaceStatus {
        guard let record = transaction.retrieveItemCacheEntry(id: statusKey(peerId))?.get(SoftgramChatLocalCopyStatusRecord.self),
              let reason = SoftgramChatLocalCopySpaceStatus.Reason(rawValue: record.reason) else {
            return .none
        }
        return SoftgramChatLocalCopySpaceStatus(reason: reason)
    }

    static func setSpaceStatus(transaction: Transaction, peerId: PeerId, reason: SoftgramChatLocalCopySpaceStatus.Reason?) {
        if let reason {
            guard spaceStatus(transaction: transaction, peerId: peerId).reason != reason, let entry = CodableEntry(SoftgramChatLocalCopyStatusRecord(reason: reason.rawValue)) else { return }
            transaction.putItemCacheEntry(id: statusKey(peerId), entry: entry)
        } else if transaction.retrieveItemCacheEntry(id: statusKey(peerId)) != nil {
            transaction.removeItemCacheEntry(id: statusKey(peerId))
        }
    }
}

enum SoftgramChatLocalCopyStatusStore {
    /// Clears a status whose condition no longer holds after a policy change. Never sets one and never deletes data.
    static func reconcile(transaction: Transaction, peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) {
        let current = SoftgramChatLocalCopyStore.spaceStatus(transaction: transaction, peerId: peerId)
        guard let reason = current.reason else { return }
        if !policy.enabled {
            SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: nil)
            return
        }
        switch reason {
        case .sizeLimitReached:
            var reached = false
            if case let .bytes(limit) = policy.limit {
                reached = SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId).totalBytes >= limit
            }
            if !reached {
                SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: nil)
            }
        case .lowDeviceSpace:
            if let free = SoftgramChatLocalCopySpaceProbe.freeBytes(path: nil), free >= SoftgramChatLocalCopySpaceProbe.reserveBytes {
                SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: nil)
            }
        }
    }
}

/// Free-space probe on the MediaBox volume (`systemFreeSize`, as the deletion preparation does). The override is a
/// test seam.
enum SoftgramChatLocalCopySpaceProbe {
    private static let lock = NSLock()
    private static var overrideValue: ((String?) -> Int64?)?
    private static var reserve: Int64 = 64 * 1024 * 1024
    private static var fallbackPath: String = NSHomeDirectory()

    static var freeSpaceOverride: ((String?) -> Int64?)? {
        get { lock.lock(); defer { lock.unlock() }; return overrideValue }
        set { lock.lock(); overrideValue = newValue; lock.unlock() }
    }

    /// Free bytes that must remain after a copy.
    static var reserveBytes: Int64 {
        get { lock.lock(); defer { lock.unlock() }; return reserve }
        set { lock.lock(); reserve = max(0, newValue); lock.unlock() }
    }

    static func freeBytes(path: String?) -> Int64? {
        if let override = freeSpaceOverride {
            return override(path)
        }
        let target = path.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? NSHomeDirectory()
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: target),
              let size = (attributes[.systemFreeSize] as? NSNumber)?.int64Value, size >= 0 else { return nil }
        return size
    }
}

func _internal_chatLocalCopyMessages(postbox: Postbox, peerId: PeerId, offset: Int, limit: Int?) -> Signal<[SoftgramChatLocalCopyMessage], NoError> {
    return postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyStore.metaKey(peerId))])
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> [SoftgramChatLocalCopyMessage] in
            return SoftgramChatLocalCopyStore.messages(transaction: transaction, peerId: peerId, offset: offset, limit: limit)
        }
    }
    |> distinctUntilChanged
}

func _internal_chatLocalCopyMessageCount(postbox: Postbox, peerId: PeerId) -> Signal<Int, NoError> {
    return postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyStore.metaKey(peerId))])
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> Int in
            return SoftgramChatLocalCopyStore.messageCount(transaction: transaction, peerId: peerId)
        }
    }
    |> distinctUntilChanged
}

func _internal_chatLocalCopySpaceStatus(postbox: Postbox, peerId: PeerId) -> Signal<SoftgramChatLocalCopySpaceStatus, NoError> {
    return postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyStore.statusKey(peerId))])
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> SoftgramChatLocalCopySpaceStatus in
            return SoftgramChatLocalCopyStore.spaceStatus(transaction: transaction, peerId: peerId)
        }
    }
    |> distinctUntilChanged
}

func _internal_retryChatLocalCopyAttachments(postbox: Postbox, peerId: PeerId) -> Signal<Never, NoError> {
    return postbox.transaction { transaction -> Void in
        SoftgramChatLocalCopyCapture.retryAttachments(transaction: transaction, postbox: postbox, peerId: peerId)
    }
    |> ignoreValues
}
