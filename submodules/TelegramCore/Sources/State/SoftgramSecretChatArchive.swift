import Foundation
import CryptoKit
import Postbox
import SwiftSignalKit

/// A secret session has its own PeerId. Keep the complete MessageId, including the
/// namespace: incoming and outgoing messages can share the same numeric id.
/// This storage primitive is not yet wired to message expiration or the UI. Before
/// using it, the caller must have an explicit opt-in and arrange encrypted media
/// capture before the original resources are purged.
enum SoftgramSecretChatArchive {
    private struct Catalog: Codable {
        var peerIds: [Int64]
    }
    static let catalogKey = ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.secret.catalog.v1"))

    static func catalog(transaction: Transaction, key: SymmetricKey) -> [PeerId]? {
        guard let entry = transaction.retrieveItemCacheEntry(id: catalogKey) else { return [] }
        guard let plaintext = SoftgramSecretVaultCipher.open(entry.data, key: key, peerId: 0),
              let value = CodableEntry(data: plaintext).get(Catalog.self) else { return nil }
        return value.peerIds.map { PeerId($0) }
    }
    // Separate key from the legacy plaintext archive. Never silently reinterpret or
    // overwrite a record that failed authentication or decoding.
    static func vaultKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("shadow.secret.v1.\(peerId.toInt64())"))
    }

    static func read(transaction: Transaction, peerId: PeerId, key: SymmetricKey) -> [SoftgramArchivedMessage]? {
        guard let entry = transaction.retrieveItemCacheEntry(id: vaultKey(peerId)) else { return [] }
        guard let data = SoftgramSecretVaultCipher.open(entry.data, key: key, peerId: peerId.toInt64()) else { return nil }
        let decoder = PostboxDecoder(buffer: MemoryBuffer(data: data))
        guard let records = decoder.decodeArray([SoftgramArchivedMessage].self, forKey: "_"),
              records.allSatisfy({ $0.id.peerId == peerId }) else { return nil }
        return records
    }

    static func write(transaction: Transaction, peerId: PeerId, records: [SoftgramArchivedMessage], key: SymmetricKey) -> Bool {
        guard peerId.namespace == Namespaces.Peer.SecretChat,
              records.allSatisfy({ $0.id.peerId == peerId }),
              let oldPeers = catalog(transaction: transaction, key: key) else { return false }
        var peerIds = Set(oldPeers.map { $0.toInt64() })
        if records.isEmpty { peerIds.remove(peerId.toInt64()) } else { peerIds.insert(peerId.toInt64()) }
        guard let encodedCatalog = CodableEntry(Catalog(peerIds: peerIds.sorted())),
              let sealedCatalog = SoftgramSecretVaultCipher.seal(encodedCatalog.data, key: key, peerId: 0) else { return false }
        if records.isEmpty {
            transaction.removeItemCacheEntry(id: vaultKey(peerId))
            transaction.putItemCacheEntry(id: catalogKey, entry: CodableEntry(data: sealedCatalog))
            return true
        }
        let data = SoftgramMessageArchive.encodeRecords(records).data
        guard let sealed = SoftgramSecretVaultCipher.seal(data, key: key, peerId: peerId.toInt64()) else { return false }
        transaction.putItemCacheEntry(id: vaultKey(peerId), entry: CodableEntry(data: sealed))
        transaction.putItemCacheEntry(id: catalogKey, entry: CodableEntry(data: sealedCatalog))
        return true
    }

    /// Enumerates messages currently present in one session, including disappearing
    /// messages. The returned media must be staged before allowing a destructive purge.
    @discardableResult
    static func scanAvailable(transaction: Transaction, peerId: PeerId, enabled: Bool, key: SymmetricKey) -> [Message] {
        guard enabled, peerId.namespace == Namespaces.Peer.SecretChat else { return [] }
        var messages: [Message] = []
        transaction.withAllMessages(peerId: peerId) { message in
            messages.append(message)
            return true
        }
        return store(transaction: transaction, messages: messages, enabled: true, key: key)
    }

    @discardableResult
    static func store(transaction: Transaction, messages: [Message], enabled: Bool, key: SymmetricKey) -> [Message] {
        guard enabled else { return [] }
        var grouped: [PeerId: [Message]] = [:]
        for message in messages {
            let id = message.id
            guard id.peerId.namespace == Namespaces.Peer.SecretChat,
                  id.namespace == Namespaces.Message.SecretIncoming || id.namespace == Namespaces.Message.Local,
                  transaction.getPeer(id.peerId) is TelegramSecretChat,
                  !SoftgramMessageArchive.isSuppressed(id, transaction: transaction),
                  !message.text.isEmpty || message.media.contains(where: { $0 is TelegramMediaImage || $0 is TelegramMediaFile }) else {
                continue
            }
            grouped[id.peerId, default: []].append(message)
        }
        var needsMediaCapture: [Message] = []
        for (peerId, messages) in grouped {
            guard var stored = read(transaction: transaction, peerId: peerId, key: key) else { continue }
            var known = Set(stored.map { $0.id })
            var groupMediaCapture: [Message] = []
            for message in messages where known.insert(message.id).inserted {
                stored.append(SoftgramArchivedMessage(message: message, isMediaIncomplete: !message.media.isEmpty))
                if !message.media.isEmpty { groupMediaCapture.append(message) }
            }
            stored.sort { $0.id < $1.id }
            guard write(transaction: transaction, peerId: peerId, records: stored, key: key) else { continue }
            needsMediaCapture.append(contentsOf: groupMediaCapture)
        }
        return needsMediaCapture
    }

    /// Delete only the selected session and full message identity, then remember the
    /// deletion so scanning still-live history cannot recreate the user's copy.
    static func remove(transaction: Transaction, id: MessageId, key: SymmetricKey) -> SoftgramArchivedMessage? {
        guard id.peerId.namespace == Namespaces.Peer.SecretChat,
              var records = read(transaction: transaction, peerId: id.peerId, key: key),
              let record = records.first(where: { $0.id == id }) else { return nil }
        records.removeAll { $0.id == id }
        guard write(transaction: transaction, peerId: id.peerId, records: records, key: key) else { return nil }
        SoftgramMessageArchive.suppress(id, transaction: transaction)
        return record
    }

    /// Called before a secret message expires. File-reader acquisition is queued before
    /// MediaBox's purge; publication later checks the encrypted record and attempt ID.
    static func prepareExpiration(transaction: Transaction, message: Message, key: SymmetricKey, postbox: Postbox) {
        guard message.id.peerId.namespace == Namespaces.Peer.SecretChat else { return }
        let _ = store(transaction: transaction, messages: [message], enabled: true, key: key)
        guard !message.media.isEmpty,
              var records = read(transaction: transaction, peerId: message.id.peerId, key: key),
              let index = records.firstIndex(where: { $0.id == message.id }),
              records[index].mediaRecords.isEmpty, records[index].mediaCaptureId == nil else { return }
        let attemptId = UUID().uuidString
        records[index] = records[index].withMediaRecords([], incomplete: true, mediaCaptureId: attemptId)
        guard write(transaction: transaction, peerId: message.id.peerId, records: records, key: key) else { return }
        SoftgramSecretMediaCoordinator.schedule(message: message, attemptId: attemptId, key: key, postbox: postbox)
    }

}

public extension TelegramEngine.Messages {
    /// Enumerates saved encrypted sessions; message contents and the catalog itself
    /// remain encrypted. The displayed bytes exclude orphaned or unfinished files.
    func softgramSecretStorageStats() -> Signal<[SoftgramShadowStoragePeerStats], NoError> {
        let accountId = self.account.id.int64
        let postbox = self.account.postbox
        return postbox.combinedView(keys: [.cachedItem(SoftgramSecretChatArchive.catalogKey)])
        |> mapToSignal { _ in
            guard let key = SoftgramSecretVaultKeychain.key(accountId: accountId, create: false) else { return .single([]) }
            return postbox.transaction { transaction -> [SoftgramShadowStoragePeerStats] in
                guard let peers = SoftgramSecretChatArchive.catalog(transaction: transaction, key: key) else { return [] }
                return peers.compactMap { peerId in
                    guard let records = SoftgramSecretChatArchive.read(transaction: transaction, peerId: peerId, key: key) else { return nil }
                    let secret = transaction.getPeer(peerId) as? TelegramSecretChat
                    let title = secret.flatMap { transaction.getPeer($0.regularPeerId)?.debugDisplayTitle } ?? "Secret Chat"
                    var size = Int64(transaction.retrieveItemCacheEntry(id: SoftgramSecretChatArchive.vaultKey(peerId))?.data.count ?? 0)
                    for record in records {
                        if let generation = record.mediaStorageGeneration {
                            let extra = SoftgramSecretMediaCapture.size(messageId: record.id, generation: generation, mediaBox: postbox.mediaBox)
                            let (sum, overflow) = size.addingReportingOverflow(extra)
                            size = overflow ? Int64.max : sum
                        }
                    }
                    return SoftgramShadowStoragePeerStats(peerId: peerId, title: title, bytes: size, messageCount: records.count)
                }.sorted { $0.bytes > $1.bytes }
            }
        }
        |> distinctUntilChanged
    }

    /// Capture messages still available in secret sessions currently in the chat list.
    /// Unavailable attachments remain marked incomplete and are not fetched here.
    func softgramScanSecretChats() -> Signal<Int, NoError> {
        guard ShadowStorageSettings.isEnabled(.secretChats),
              let key = SoftgramSecretVaultKeychain.key(accountId: self.account.id.int64, create: true) else { return .single(0) }
        let postbox = self.account.postbox
        return postbox.transaction { transaction -> Int in
            let peers = transaction.chatListGetAllPeerIds().filter { $0.namespace == Namespaces.Peer.SecretChat }
            var count = 0
            for peerId in peers {
                var messages: [Message] = []
                transaction.withAllMessages(peerId: peerId) { message in
                    messages.append(message)
                    return true
                }
                let _ = SoftgramSecretChatArchive.store(transaction: transaction, messages: messages, enabled: true, key: key)
                for message in messages where !message.media.isEmpty {
                    SoftgramSecretChatArchive.prepareExpiration(transaction: transaction, message: message, key: key, postbox: postbox)
                }
                count += messages.count
            }
            return count
        }
    }

    /// Load a saved photo into memory without restoring plaintext to MediaBox. Large
    /// photos fail closed; streaming playback for other media is not implemented.
    func softgramSavedSecretPhoto(message: SoftgramArchivedMessage) -> Signal<Data?, NoError> {
        guard message.id.peerId.namespace == Namespaces.Peer.SecretChat,
              let generation = message.mediaStorageGeneration,
              let key = SoftgramSecretVaultKeychain.key(accountId: self.account.id.int64, create: false),
              let image = message.mediaRecords.compactMap({ $0.decode() as? TelegramMediaImage }).first,
              let resource = image.representations.max(by: { lhs, rhs in
                  Int64(lhs.dimensions.width) * Int64(lhs.dimensions.height) < Int64(rhs.dimensions.width) * Int64(rhs.dimensions.height)
              })?.resource else { return .single(nil) }
        let mediaBox = self.account.postbox.mediaBox
        return Signal { subscriber in
            Queue.concurrentDefaultQueue().async {
                var bytes = Data()
                let success = SoftgramSecretMediaCapture.read(messageId: message.id, resourceId: resource.id, generation: generation, mediaBox: mediaBox, key: key) { chunk in
                    guard bytes.count <= 32 * 1024 * 1024 - chunk.count else { return false }
                    bytes.append(chunk)
                    return true
                }
                subscriber.putNext(success ? bytes : nil)
                subscriber.putCompletion()
            }
            return EmptyDisposable
        }
    }

    /// Reads a single saved secret session using the original full message identifiers.
    func softgramSavedSecretMessages(peerId: PeerId) -> Signal<[SoftgramArchivedMessage], NoError> {
        guard peerId.namespace == Namespaces.Peer.SecretChat else { return .single([]) }
        guard let key = SoftgramSecretVaultKeychain.key(accountId: self.account.id.int64, create: false) else { return .single([]) }
        let vaultKey = SoftgramSecretChatArchive.vaultKey(peerId)
        return self.account.postbox.combinedView(keys: [.cachedItem(vaultKey)])
        |> map { view in
            guard let entry = (view.views[.cachedItem(vaultKey)] as? CachedItemView)?.value,
                  let plaintext = SoftgramSecretVaultCipher.open(entry.data, key: key, peerId: peerId.toInt64()) else { return [] }
            let records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: CodableEntry(data: plaintext))
            return records.filter { $0.id.peerId == peerId }
                .sorted { $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp }
        }
        |> distinctUntilChanged
    }

    /// Remove one saved copy by its original identifier, without deleting a live message.
    func softgramRemoveSavedSecretMessage(id: MessageId) -> Signal<Void, NoError> {
        guard let key = SoftgramSecretVaultKeychain.key(accountId: self.account.id.int64, create: false) else { return .complete() }
        let mediaBox = self.account.postbox.mediaBox
        return self.account.postbox.transaction { transaction in
            SoftgramSecretChatArchive.remove(transaction: transaction, id: id, key: key)
        }
        |> map { record -> Void in
            if let generation = record?.mediaStorageGeneration {
                SoftgramSecretMediaCapture.remove(messageId: id, generation: generation, mediaBox: mediaBox)
            }
        }
    }
}

public extension SoftgramShadowStoragePeerStats {
    var isSecretChat: Bool { return self.peerId.namespace == Namespaces.Peer.SecretChat }
}
