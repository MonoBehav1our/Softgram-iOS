import Foundation
import Postbox
import SwiftSignalKit

/// A separate generation of a conversation saved before deleting or leaving it. These records
/// never enter the live message history, so a later conversation with the same peer cannot merge
/// with a saved generation. The caller must establish completeness and durability of media before
/// any destructive operation; this store alone is not proof that a conversation is complete.
public struct SoftgramDeletedChatSnapshot: Codable, Equatable {
    public let id: String
    public let peerId: PeerId
    public let createdAt: Int32
    public let messages: [SoftgramArchivedMessage]
    // Optional for snapshots written before the full-fidelity text codec existed. The legacy
    // text rows are still used by the viewer; this field alone is not proof of complete history.
    let fullFidelityMessages: [SoftgramSnapshotMessage]?
}

private struct SoftgramDeletedChatCatalogEntry: Codable, Equatable {
    let id: String
    let peerId: PeerId
    let createdAt: Int32
}

enum SoftgramDeletedChatSnapshots {
    static let catalogKey = ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.deleted-chat.catalog.v1"))

    private static func snapshotKey(_ id: String) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.deleted-chat.snapshot.v1." + id))
    }

    private static func hasKnownThreadHoles(transaction: Transaction, peerId: PeerId, messages: [SoftgramSnapshotMessage]) -> Bool {
        for threadId in Set(messages.compactMap(\.threadId)) {
            if !transaction.getThreadIndexHoles(peerId: peerId, threadId: threadId, namespace: Namespaces.Message.Cloud).isEmpty {
                return true
            }
        }
        return false
    }

    static func snapshots(transaction: Transaction, peerId: PeerId? = nil) -> [SoftgramDeletedChatSnapshot] {
        let catalog = SoftgramMessageArchive.readRecords(SoftgramDeletedChatCatalogEntry.self, from: transaction.retrieveItemCacheEntry(id: catalogKey))
        return catalog.compactMap { entry in
            guard peerId == nil || entry.peerId == peerId,
                  let snapshot = transaction.retrieveItemCacheEntry(id: snapshotKey(entry.id))?.get(SoftgramDeletedChatSnapshot.self),
                  snapshot.id == entry.id, snapshot.peerId == entry.peerId else { return nil }
            return snapshot
        }
    }

    /// Saves the supplied snapshot and its catalog entry in the same Postbox transaction.
    /// Rejects duplicates and cross-peer data so two chat generations cannot be mixed.
    @discardableResult
    static func save(transaction: Transaction, peerId: PeerId, createdAt: Int32, messages: [SoftgramArchivedMessage], fullFidelityMessages: [SoftgramSnapshotMessage]? = nil) -> String? {
        guard peerId.namespace != Namespaces.Peer.SecretChat,
              messages.allSatisfy({ $0.id.peerId == peerId }), Set(messages.map(\.id)).count == messages.count else { return nil }
        if let fullFidelityMessages {
            guard Set(fullFidelityMessages.map(\.id)) == Set(messages.map(\.id)),
                  fullFidelityMessages.count == messages.count,
                  fullFidelityMessages.allSatisfy({ $0.restore() != nil }) else { return nil }
        }
        let id = UUID().uuidString
        let snapshot = SoftgramDeletedChatSnapshot(id: id, peerId: peerId, createdAt: createdAt, messages: messages.sorted { $0.id < $1.id }, fullFidelityMessages: fullFidelityMessages?.sorted { $0.id < $1.id })
        guard let entry = CodableEntry(snapshot), entry.get(SoftgramDeletedChatSnapshot.self) == snapshot else { return nil }
        var catalog = SoftgramMessageArchive.readRecords(SoftgramDeletedChatCatalogEntry.self, from: transaction.retrieveItemCacheEntry(id: catalogKey))
        catalog.append(SoftgramDeletedChatCatalogEntry(id: id, peerId: peerId, createdAt: createdAt))
        transaction.putItemCacheEntry(id: snapshotKey(id), entry: entry)
        transaction.putItemCacheEntry(id: catalogKey, entry: SoftgramMessageArchive.encodeRecords(catalog))
        return id
    }

    /// Atomically captures a supplied set of current text messages or writes nothing. This does
    /// not certify history coverage and must not itself trigger deletion or mark a chat complete.
    static func saveCurrentTextMessages(transaction: Transaction, peerId: PeerId, createdAt: Int32, ids: [MessageId]) -> String? {
        guard peerId.namespace != Namespaces.Peer.SecretChat,
              ids.allSatisfy({ $0.peerId == peerId }), Set(ids).count == ids.count else { return nil }
        var records: [SoftgramArchivedMessage] = []
        var full: [SoftgramSnapshotMessage] = []
        for id in ids {
            guard let message = transaction.getMessage(id), let captured = SoftgramSnapshotMessage.capture(message) else { return nil }
            records.append(SoftgramArchivedMessage(message: message))
            full.append(captured)
        }
        return save(transaction: transaction, peerId: peerId, createdAt: createdAt, messages: records, fullFidelityMessages: full)
    }

    /// Captures the locally present cloud history only when its main hole set is empty and every
    /// message is supported by the narrow text codec. This is intentionally not exposed as proof
    /// of server history coverage and is never allowed to trigger a remote delete by itself.
    static func saveLocalCloudTextHistory(transaction: Transaction, peerId: PeerId, createdAt: Int32) -> String? {
        guard peerId.namespace != Namespaces.Peer.SecretChat,
              transaction.getHoles(peerId: peerId, namespace: Namespaces.Message.Cloud).isEmpty else { return nil }
        var records: [SoftgramArchivedMessage] = []
        var full: [SoftgramSnapshotMessage] = []
        var valid = true
        transaction.withAllMessages(peerId: peerId, namespace: Namespaces.Message.Cloud) { message in
            guard let captured = SoftgramSnapshotMessage.capture(message) else {
                valid = false
                return false
            }
            records.append(SoftgramArchivedMessage(message: message))
            full.append(captured)
            return true
        }
        guard valid, !hasKnownThreadHoles(transaction: transaction, peerId: peerId, messages: full) else { return nil }
        return save(transaction: transaction, peerId: peerId, createdAt: createdAt, messages: records, fullFidelityMessages: full)
    }

    /// Detect changes to the captured messages immediately before further processing. This only
    /// checks the supplied records; a caller must independently verify complete history coverage
    /// and whether new messages appeared, including messages in other namespaces or threads.
    static func capturedTextStillMatches(transaction: Transaction, snapshot: SoftgramDeletedChatSnapshot) -> Bool {
        guard let captured = snapshot.fullFidelityMessages,
              captured.count == snapshot.messages.count,
              Set(captured.map(\.id)).count == captured.count,
              Set(captured.map(\.id)) == Set(snapshot.messages.map(\.id)) else { return false }
        for expected in captured {
            guard expected.id.peerId == snapshot.peerId,
                  let current = transaction.getMessage(expected.id),
                  SoftgramSnapshotMessage.capture(current) == expected else { return false }
        }
        return true
    }

    /// Also detects locally added cloud messages and holes in main history and known threads.
    /// This is a necessary check only: Telegram history anchors, unknown threads and unseen
    /// server updates require separate verification before treating history as complete.
    static func capturedLocalCloudHistoryStillMatches(transaction: Transaction, snapshot: SoftgramDeletedChatSnapshot) -> Bool {
        guard capturedTextStillMatches(transaction: transaction, snapshot: snapshot),
              transaction.getHoles(peerId: snapshot.peerId, namespace: Namespaces.Message.Cloud).isEmpty,
              let captured = snapshot.fullFidelityMessages,
              !hasKnownThreadHoles(transaction: transaction, peerId: snapshot.peerId, messages: captured),
              captured.allSatisfy({ $0.id.namespace == Namespaces.Message.Cloud }) else { return false }
        var current = Set<MessageId>()
        transaction.withAllMessages(peerId: snapshot.peerId, namespace: Namespaces.Message.Cloud) { message in
            current.insert(message.id)
            return true
        }
        return current == Set(captured.map(\.id))
    }

    /// Removes only the named saved generation; a resumed live chat is untouched.
    static func remove(transaction: Transaction, id: String) {
        var catalog = SoftgramMessageArchive.readRecords(SoftgramDeletedChatCatalogEntry.self, from: transaction.retrieveItemCacheEntry(id: catalogKey))
        guard catalog.contains(where: { $0.id == id }) else { return }
        catalog.removeAll { $0.id == id }
        transaction.removeItemCacheEntry(id: snapshotKey(id))
        if catalog.isEmpty {
            transaction.removeItemCacheEntry(id: catalogKey)
        } else {
            transaction.putItemCacheEntry(id: catalogKey, entry: SoftgramMessageArchive.encodeRecords(catalog))
        }
    }
}

public extension TelegramEngine.Messages {
    /// Observes saved generations separately from the live chat. Their completeness is not guaranteed.
    func softgramDeletedChatSnapshots() -> Signal<[SoftgramDeletedChatSnapshot], NoError> {
        let postbox = self.account.postbox
        return postbox.combinedView(keys: [.cachedItem(SoftgramDeletedChatSnapshots.catalogKey)])
        |> mapToSignal { _ in
            return postbox.transaction { transaction in
                return SoftgramDeletedChatSnapshots.snapshots(transaction: transaction)
            }
        }
        |> distinctUntilChanged
    }

    func softgramRemoveDeletedChatSnapshot(id: String) -> Signal<Void, NoError> {
        return self.account.postbox.transaction { transaction in
            SoftgramDeletedChatSnapshots.remove(transaction: transaction, id: id)
        }
    }
}
