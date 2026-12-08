import Foundation
import Postbox
import SwiftSignalKit

/// Durable server-side deletion outcome. Pending is also used while retrying a transient failure.
public struct ShadowDeletionStatus: Codable, Equatable {
    public enum State: String, Codable {
        case pending
        case confirmed
        case failed
    }
    public let operationId: String
    public let peerId: PeerId
    public let messageIds: [MessageId]
    public let completedCount: Int
    public let state: State
    public let retainedMessages: [SoftgramArchivedMessage]?

    private enum CodingKeys: String, CodingKey {
        case operationId, peerId, messageIds, completedCount, state, retainedMessages
    }

    init(operationId: String, peerId: PeerId, messageIds: [MessageId], completedCount: Int, state: State, retainedMessages: [SoftgramArchivedMessage]? = nil) {
        self.operationId = operationId
        self.peerId = peerId
        self.messageIds = messageIds
        self.completedCount = completedCount
        self.state = state
        self.retainedMessages = retainedMessages
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.operationId = try container.decode(String.self, forKey: .operationId)
        self.peerId = try container.decode(PeerId.self, forKey: .peerId)
        self.messageIds = try container.decode([MessageId].self, forKey: .messageIds)
        let count = try container.decode(Int64.self, forKey: .completedCount)
        guard let completedCount = Int(exactly: count) else {
            throw DecodingError.dataCorruptedError(forKey: .completedCount, in: container, debugDescription: "Invalid deletion progress")
        }
        self.completedCount = completedCount
        let state = try container.decode(String.self, forKey: .state)
        guard let decodedState = State(rawValue: state) else {
            throw DecodingError.dataCorruptedError(forKey: .state, in: container, debugDescription: "Unknown deletion state")
        }
        self.state = decodedState
        self.retainedMessages = try container.decodeIfPresent([SoftgramArchivedMessage].self, forKey: .retainedMessages)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.operationId, forKey: .operationId)
        try container.encode(self.peerId, forKey: .peerId)
        try container.encode(self.messageIds, forKey: .messageIds)
        // Postbox supports fixed-width integers and keyed strings, not Int or a raw enum's
        // single-value container. Keep invalid progress representable for conservative validation.
        try container.encode(Int64(self.completedCount), forKey: .completedCount)
        try container.encode(self.state.rawValue, forKey: .state)
        try container.encodeIfPresent(self.retainedMessages, forKey: .retainedMessages)
    }
}

public extension ShadowDeletionStatus {
    /// Progress for display, clamped so a damaged record cannot trap or claim more than it has.
    var confirmedMessageCount: Int {
        return max(0, min(self.completedCount, self.messageIds.count))
    }
}

/// Display-only attribute added to history entries; it is never stored in a message. It is built
/// from the persisted status, never from a signal's completion.
public final class ShadowDeletionDisplayAttribute: MessageAttribute {
    public let failed: Bool
    public let completed: Int
    public let total: Int
    public init(failed: Bool, completed: Int = 0, total: Int = 0) {
        self.failed = failed
        self.completed = completed
        self.total = total
    }
    public convenience init(status: ShadowDeletionStatus) {
        self.init(failed: status.state == .failed, completed: status.confirmedMessageCount, total: status.messageIds.count)
    }
    public required init(decoder: PostboxDecoder) {
        self.failed = decoder.decodeInt32ForKey("f", orElse: 0) != 0
        self.completed = Int(decoder.decodeInt32ForKey("c", orElse: 0))
        self.total = Int(decoder.decodeInt32ForKey("t", orElse: 0))
    }
    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeInt32(self.failed ? 1 : 0, forKey: "f")
        encoder.encodeInt32(Int32(clamping: self.completed), forKey: "c")
        encoder.encodeInt32(Int32(clamping: self.total), forKey: "t")
    }
    /// Multi-message operations show how many Telegram has confirmed; a single one needs no count.
    public var statusText: String {
        let base = self.failed ? "Deletion failed" : "Deletion pending"
        return self.total > 1 ? base + " (\(self.completed) of \(self.total) confirmed)" : base
    }
}

private struct ShadowDeletionPeerIndex: Codable {
    var revision: Int64
    var ids: [String]
}

enum ShadowDeletionTracking {
    static func key(_ id: String) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.delete." + id))
    }

    static func peerKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.delete.peer.\(peerId.toInt64())"))
    }

    static func read(transaction: Transaction, id: String) -> ShadowDeletionStatus? {
        return transaction.retrieveItemCacheEntry(id: key(id))?.get(ShadowDeletionStatus.self)
    }

    static func statuses(transaction: Transaction, peerId: PeerId) -> [ShadowDeletionStatus] {
        let ids = transaction.retrieveItemCacheEntry(id: peerKey(peerId))?.get(ShadowDeletionPeerIndex.self)?.ids ?? []
        return ids.compactMap { read(transaction: transaction, id: $0) }
    }

    static func isPending(transaction: Transaction, id: MessageId) -> Bool {
        return statuses(transaction: transaction, peerId: id.peerId).contains { status in
            // Treat a damaged progress record conservatively; never trap or expose its
            // messages as no longer pending before the executor rejects the record.
            status.state == .pending && remainingMessages(status).contains(id)
        }
    }

    static func remainingMessages(_ status: ShadowDeletionStatus) -> ArraySlice<MessageId> {
        guard status.completedCount >= 0, status.completedCount < status.messageIds.count else {
            return status.messageIds[...]
        }
        return status.messageIds.dropFirst(status.completedCount)
    }

    /// The persisted status is the authority for the copy that was prepared. Do not send
    /// an operation whose payload or progress no longer describes that same copy.
    static func canExecute(status: ShadowDeletionStatus, peerId: PeerId, operation: CloudChatRemoveMessagesOperation) -> Bool {
        guard status.state == .pending,
              operation.shadowOperationId == status.operationId,
              status.peerId == peerId,
              operation.type == .forEveryone,
              operation.threadId == nil,
              !status.messageIds.isEmpty,
              status.messageIds == operation.messageIds,
              Set(status.messageIds).count == status.messageIds.count,
              status.messageIds.allSatisfy({ $0.peerId == peerId && $0.namespace == Namespaces.Message.Cloud }),
              status.completedCount >= 0,
              status.completedCount < status.messageIds.count else {
            return false
        }
        return peerId.namespace == Namespaces.Peer.CloudUser || peerId.namespace == Namespaces.Peer.CloudGroup || peerId.namespace == Namespaces.Peer.CloudChannel
    }

    static func put(transaction: Transaction, status: ShadowDeletionStatus) {
        if let entry = CodableEntry(status) {
            transaction.putItemCacheEntry(id: key(status.operationId), entry: entry)
            SoftgramArchiveIndex.notifyChange(transaction: transaction)
            let peerKey = peerKey(status.peerId)
            var index = transaction.retrieveItemCacheEntry(id: peerKey)?.get(ShadowDeletionPeerIndex.self) ?? ShadowDeletionPeerIndex(revision: 0, ids: [])
            index.ids.removeAll { $0 == status.operationId }
            if status.state != .confirmed {
                index.ids.append(status.operationId)
            }
            index.revision &+= 1
            if let indexEntry = CodableEntry(index) {
                transaction.putItemCacheEntry(id: peerKey, entry: indexEntry)
            }
        }
    }

    static func update(transaction: Transaction, id: String, completedCount: Int? = nil, state: ShadowDeletionStatus.State) {
        guard let old = read(transaction: transaction, id: id), old.state == .pending else { return }
        put(transaction: transaction, status: ShadowDeletionStatus(operationId: old.operationId, peerId: old.peerId, messageIds: old.messageIds, completedCount: completedCount ?? old.completedCount, state: state, retainedMessages: old.retainedMessages))
    }

    /// Revalidate the exact retained copy before every outgoing batch. Older persisted
    /// operations may lack the copy in their status; only plain text archives qualify.
    static func retainedCopiesAreValid(transaction: Transaction, mediaBox: MediaBox, status: ShadowDeletionStatus, batch: [MessageId]) -> Bool {
        let key = SoftgramMessageArchive.deletedKey(status.peerId)
        guard let entry = transaction.retrieveItemCacheEntry(id: key),
              let archives = SoftgramArchiveInventory.decodeRecords(SoftgramArchivedMessage.self, from: entry),
              Set(archives.map { $0.id }).count == archives.count else { return false }
        let byId = Dictionary(uniqueKeysWithValues: archives.map { ($0.id, $0) })
        let expected: [MessageId: SoftgramArchivedMessage]?
        if let retained = status.retainedMessages {
            guard retained.map({ $0.id }) == status.messageIds else { return false }
            expected = Dictionary(uniqueKeysWithValues: retained.map { ($0.id, $0) })
        } else {
            expected = nil
        }
        for id in batch {
            guard let saved = byId[id], saved.id.peerId == status.peerId,
                  !saved.isMediaIncomplete, saved.mediaCaptureId == nil, !saved.mediaRemoved else { return false }
            if let expected {
                guard expected[id] == saved else { return false }
                // A queued deletion can outlive an edit or a policy change. If the
                // message is still present, its current content must be the copy we
                // retained; a missing row can already have been deleted remotely.
                if let live = transaction.getMessage(id) {
                    guard SoftgramMessageArchive.allowsMessage(live, transaction: transaction, incomingOnly: false, allowEmptyText: !live.media.isEmpty),
                          !SoftgramMessageArchive.isSuppressed(id, transaction: transaction),
                          SoftgramArchivedMessage(message: live).withMediaRecords(saved.mediaRecords, incomplete: false, mediaStorageGeneration: saved.mediaStorageGeneration) == saved else { return false }
                }
            } else {
                guard saved.mediaStorageGeneration == nil, saved.mediaRecords.isEmpty,
                      saved.mediaDescriptors?.isEmpty ?? true,
                      !(saved.metadata?.hasAssociatedMedia ?? false),
                      !(saved.metadata?.isMediaIncomplete ?? false) else { return false }
                if let live = transaction.getMessage(id) {
                    guard SoftgramMessageArchive.allowsMessage(live, transaction: transaction, incomingOnly: false, allowEmptyText: !live.media.isEmpty),
                          !SoftgramMessageArchive.isSuppressed(id, transaction: transaction),
                          saved.text == live.text, saved.timestamp == live.timestamp,
                          saved.threadId == live.threadId,
                          saved.isIncoming == live.flags.contains(.Incoming) else { return false }
                    if saved.metadata != nil {
                        guard SoftgramArchivedMessage(message: live).withMediaRecords(saved.mediaRecords, incomplete: false, mediaStorageGeneration: saved.mediaStorageGeneration) == saved else { return false }
                    } else {
                        guard live.media.isEmpty, !softgramMessageNeedsMediaCapture(live),
                              softgramArchiveEditAttributes(live.attributes).isEmpty else { return false }
                    }
                }
            }
            guard SoftgramShadowMedia.isDurableSnapshot(saved, mediaBox: mediaBox) else { return false }
        }
        return true
    }

    /// Apply only the batch whose RPC actually succeeded. The same transaction records its
    /// progress, so a restart never observes an acknowledged batch still present locally.
    static func acknowledge(transaction: Transaction, mediaBox: MediaBox, id: String, batch: [MessageId], completedCount: Int) -> Bool {
        guard let old = read(transaction: transaction, id: id), old.state == .pending,
              old.completedCount >= 0, old.completedCount <= old.messageIds.count,
              completedCount >= old.completedCount, completedCount <= old.messageIds.count,
              Array(old.messageIds[old.completedCount ..< completedCount]) == batch else { return false }
        _internal_deleteMessages(transaction: transaction, mediaBox: mediaBox, ids: batch, deleteMedia: false)
        update(transaction: transaction, id: id, completedCount: completedCount, state: completedCount == old.messageIds.count ? .confirmed : .pending)
        return true
    }
}

func _internal_observeShadowDeletions(postbox: Postbox, peerId: PeerId) -> Signal<[ShadowDeletionStatus], NoError> {
    let key = PostboxViewKey.cachedItem(ShadowDeletionTracking.peerKey(peerId))
    return postbox.combinedView(keys: [key])
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> [ShadowDeletionStatus] in
            return ShadowDeletionTracking.statuses(transaction: transaction, peerId: peerId)
        }
    }
    |> distinctUntilChanged
}

/// Commit only a fully prepared selection. Copies and queue ownership become visible in
/// the same Postbox transaction; no local message is deleted before a server answer.
func softgramCommitPreparedShadowDeletion(transaction: Transaction, postbox: Postbox, peerId: PeerId, expected: [SoftgramArchivedMessage], prepared: [SoftgramArchivedMessage], freeBytes: Int64, operationId: String) -> String? {
    let ids = expected.map { $0.id }
    let selected = Set(ids)
    let reserve: Int64 = 16 * 1024 * 1024
    guard UUID(uuidString: operationId) != nil, freeBytes > reserve,
          !ids.isEmpty, selected.count == ids.count, prepared.count == expected.count,
          ids.allSatisfy({ $0.peerId == peerId && $0.namespace == Namespaces.Message.Cloud }),
          peerId.namespace == Namespaces.Peer.CloudUser || peerId.namespace == Namespaces.Peer.CloudGroup || peerId.namespace == Namespaces.Peer.CloudChannel,
          let peer = transaction.getPeer(peerId),
          peerId.namespace != Namespaces.Peer.CloudChannel || apiInputChannel(peer) != nil,
          transaction.retrieveItemCacheEntry(id: ShadowDeletionTracking.key(operationId)) == nil,
          !ShadowDeletionTracking.statuses(transaction: transaction, peerId: peerId).contains(where: { $0.state == .pending && !selected.isDisjoint(with: ShadowDeletionTracking.remainingMessages($0)) }),
          let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: postbox.mediaBox) else { return nil }
    let existing = inventory.deleted[peerId] ?? []
    guard existing.allSatisfy({ !selected.contains($0.id) }) else { return nil }
    for (original, saved) in zip(expected, prepared) {
        guard let live = transaction.getMessage(original.id),
              SoftgramMessageArchive.allowsMessage(live, transaction: transaction, incomingOnly: false, allowEmptyText: !live.media.isEmpty),
              !SoftgramMessageArchive.isSuppressed(original.id, transaction: transaction),
              SoftgramArchivedMessage(message: live) == original,
              !saved.isMediaIncomplete, saved.mediaCaptureId == nil, !saved.mediaRemoved,
              original.withMediaRecords(saved.mediaRecords, incomplete: false, mediaStorageGeneration: saved.mediaStorageGeneration) == saved,
              SoftgramShadowMedia.isDurableSnapshot(saved, mediaBox: postbox.mediaBox) else { return nil }
    }
    let updated = (existing + prepared).sorted { $0.id < $1.id }
    let data = SoftgramMessageArchive.encodeRecords(updated)
    let status = ShadowDeletionStatus(operationId: operationId, peerId: peerId, messageIds: ids, completedCount: 0, state: .pending, retainedMessages: prepared)
    guard let statusEntry = CodableEntry(status) else { return nil }
    // Account for both new archive payload and the persisted duplicate status; also
    // leave room for transaction/journal growth and conservative index overhead.
    let (metadataBytes, overflow) = Int64(data.data.count).addingReportingOverflow(Int64(statusEntry.data.count))
    guard !overflow, metadataBytes < freeBytes - reserve else { return nil }
    // Step F1: the old global Shadow Storage limit no longer exists; only the device's free space is checked.
    transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId), entry: data)
    SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peerId, messages: updated)
    ShadowDeletionTracking.put(transaction: transaction, status: status)
    transaction.operationLogAddEntry(peerId: peerId, tag: OperationLogTags.CloudChatRemoveMessages, tagLocalIndex: .automatic, tagMergedIndex: .automatic, contents: CloudChatRemoveMessagesOperation(messageIds: ids, threadId: nil, type: .forEveryone, shadowOperationId: operationId))
    return operationId
}

/// The legacy entry point only prepares text-only snapshots and delegates to the same guard.
func _internal_enqueueShadowDeletion(account: Account, peerId: PeerId, messageIds: [MessageId]) -> Signal<String?, NoError> {
    guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: account.postbox.mediaBox.basePath),
          let freeBytes = (attributes[.systemFreeSize] as? NSNumber)?.int64Value else { return .single(nil) }
    return account.postbox.transaction { transaction -> String? in
        var snapshots: [SoftgramArchivedMessage] = []
        for id in messageIds {
            guard let message = transaction.getMessage(id), message.media.isEmpty,
                  !softgramMessageNeedsMediaCapture(message) else { return nil }
            snapshots.append(SoftgramArchivedMessage(message: message))
        }
        return softgramCommitPreparedShadowDeletion(transaction: transaction, postbox: account.postbox, peerId: peerId, expected: snapshots, prepared: snapshots, freeBytes: freeBytes, operationId: UUID().uuidString)
    }
}

func _internal_observeShadowDeletion(postbox: Postbox, operationId: String) -> Signal<ShadowDeletionStatus?, NoError> {
    let key = PostboxViewKey.cachedItem(ShadowDeletionTracking.key(operationId))
    return postbox.combinedView(keys: [key])
    |> map { view -> ShadowDeletionStatus? in
        return (view.views[key] as? CachedItemView)?.value?.get(ShadowDeletionStatus.self)
    }
    |> distinctUntilChanged
}
