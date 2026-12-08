import Foundation
import Postbox
import SwiftSignalKit

// Step I: edit history of messages in a per-chat local copy. See docs/contracts/step-i-pool-and-secret-saving.md.
//
// The copy record keeps the CURRENT version of a message. When a later capture of an already copied message carries a
// newer edit date (`SoftgramChatLocalCopyCapture.refreshEdited`), the version it replaces is first appended here, so
// the viewer can show every earlier version. Not gated by the global "Save edit history" switch: the copy is a full
// mirror. Key (collection -3, never read by archive inventory): `shadow.copy.v1.rev.<peer>.<namespace>.<id>`.

/// One earlier version of a message in a local copy.
public struct SoftgramChatLocalCopyRevision: Equatable {
    /// When this version was sent (the first version) or edited into existence.
    public let date: Int32
    public let text: String
    public let entities: [MessageTextEntity]

    public init(date: Int32, text: String, entities: [MessageTextEntity]) {
        self.date = date
        self.text = text
        self.entities = entities
    }
}

struct SoftgramChatLocalCopyRevisionRecord: Codable, Equatable {
    var date: Int32
    var message: SoftgramArchivedMessage
}

enum SoftgramChatLocalCopyRevisions {
    static func key(_ id: MessageId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: SoftgramChatLocalCopyStore.collectionId, key: ValueBoxKey("shadow.copy.v1.rev.\(id.peerId.toInt64()).\(id.namespace).\(id.id)"))
    }

    static func read(transaction: Transaction, id: MessageId) -> [SoftgramChatLocalCopyRevisionRecord] {
        return SoftgramMessageArchive.readRecords(SoftgramChatLocalCopyRevisionRecord.self, from: transaction.retrieveItemCacheEntry(id: key(id)))
    }

    /// Appends the version `previous` (what the record held before an edit) dated `date`. Idempotent per date.
    static func append(transaction: Transaction, previous: SoftgramArchivedMessage, date: Int32) {
        var records = self.read(transaction: transaction, id: previous.id)
        guard !records.contains(where: { $0.date == date }) else { return }
        records.append(SoftgramChatLocalCopyRevisionRecord(date: date, message: previous))
        transaction.putItemCacheEntry(id: key(previous.id), entry: SoftgramMessageArchive.encodeRecords(records))
    }

    static func removeAll(transaction: Transaction, id: MessageId) {
        if transaction.retrieveItemCacheEntry(id: key(id)) != nil {
            transaction.removeItemCacheEntry(id: key(id))
        }
    }

    /// Newest first.
    static func revisions(transaction: Transaction, id: MessageId) -> [SoftgramChatLocalCopyRevision] {
        return self.read(transaction: transaction, id: id).sorted { $0.date > $1.date }.map { record in
            let entities = record.message.restoredMessage().attributes.compactMap { $0 as? TextEntitiesMessageAttribute }.flatMap { $0.entities }
            return SoftgramChatLocalCopyRevision(date: record.date, text: record.message.text, entities: entities)
        }
    }
}

func _internal_chatLocalCopyMessageRevisions(postbox: Postbox, peerId: PeerId, namespace: MessageId.Namespace, id: MessageId.Id) -> Signal<[SoftgramChatLocalCopyRevision], NoError> {
    let messageId = MessageId(peerId: peerId, namespace: namespace, id: id)
    return postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyRevisions.key(messageId))])
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> [SoftgramChatLocalCopyRevision] in
            return SoftgramChatLocalCopyRevisions.revisions(transaction: transaction, id: messageId)
        }
    }
    |> distinctUntilChanged
}

public extension TelegramEngine.Messages {
    /// Earlier versions of a message in the peer's local copy, newest first (the current version is the copy record
    /// itself and is not included). Empty when the message was never edited after it was copied. Emits again when a new
    /// version is stored.
    func chatLocalCopyMessageRevisions(peerId: PeerId, namespace: MessageId.Namespace, id: MessageId.Id) -> Signal<[SoftgramChatLocalCopyRevision], NoError> {
        return _internal_chatLocalCopyMessageRevisions(postbox: self.account.postbox, peerId: peerId, namespace: namespace, id: id)
    }
}
