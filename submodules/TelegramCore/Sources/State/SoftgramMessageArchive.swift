import Foundation
import Postbox
import SwiftSignalKit

/// Text and placement for a received message whose server copy was deleted. The id is that of the original cloud
/// message. These records are never put into the message history table.
public struct SoftgramArchivedMessage: Codable, Equatable {
    public let id: MessageId
    public let stableId: UInt32
    public let timestamp: Int32
    public let threadId: Int64?
    public let authorId: PeerId?
    public let text: String
    public let isIncoming: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case stableId
        case timestamp
        case threadId
        case authorId
        case text
        case isIncoming
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(MessageId.self, forKey: .id)
        let storedStableId = try container.decode(Int64.self, forKey: .stableId)
        guard let stableId = UInt32(exactly: storedStableId) else {
            throw DecodingError.dataCorruptedError(forKey: .stableId, in: container, debugDescription: "Invalid archived message stable ID")
        }
        self.stableId = stableId
        self.timestamp = try container.decode(Int32.self, forKey: .timestamp)
        self.threadId = try container.decodeIfPresent(Int64.self, forKey: .threadId)
        self.authorId = try container.decodeIfPresent(PeerId.self, forKey: .authorId)
        self.text = try container.decode(String.self, forKey: .text)
        self.isIncoming = try container.decode(Bool.self, forKey: .isIncoming)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.id, forKey: .id)
        // Postbox supports Int64 directly. UInt32 falls back to its unsupported single-value container.
        try container.encode(Int64(self.stableId), forKey: .stableId)
        try container.encode(self.timestamp, forKey: .timestamp)
        try container.encodeIfPresent(self.threadId, forKey: .threadId)
        try container.encodeIfPresent(self.authorId, forKey: .authorId)
        try container.encode(self.text, forKey: .text)
        try container.encode(self.isIncoming, forKey: .isIncoming)
    }

    init(message: Message) {
        self.id = message.id
        self.stableId = message.stableId
        self.timestamp = message.timestamp
        self.threadId = message.threadId
        self.authorId = message.author?.id
        self.text = message.text
        self.isIncoming = message.flags.contains(.Incoming)
    }
}

/// A locally observed earlier text or caption. The timestamp is when that version was sent or edited.
public struct SoftgramMessageRevision: Codable, Equatable {
    public let text: String
    public let timestamp: Int32
}

enum SoftgramMessageArchive {
    // Core and the application use nonnegative collection ids. This collection is owned by the account's Postbox
    // and item-cache entries persist on disk without eviction. The first key byte separates archives and revisions.
    private static let collectionId: ItemCacheCollectionId = -1

    static func deletedKey(_ peerId: PeerId) -> ItemCacheEntryId {
        let key = ValueBoxKey(length: 1 + 8)
        key.setInt8(0, value: 0)
        key.setInt64(1, value: peerId.toInt64())
        return ItemCacheEntryId(collectionId: self.collectionId, key: key)
    }

    static func revisionsKey(_ id: MessageId) -> ItemCacheEntryId {
        let key = ValueBoxKey(length: 1 + 8 + 4 + 4)
        key.setInt8(0, value: 1)
        key.setInt64(1, value: id.peerId.toInt64())
        key.setInt32(9, value: id.namespace)
        key.setInt32(13, value: id.id)
        return ItemCacheEntryId(collectionId: self.collectionId, key: key)
    }

    static func readRecords<T: Decodable>(_ type: T.Type, from entry: CodableEntry?) -> [T] {
        guard let entry else {
            return []
        }
        let decoder = PostboxDecoder(buffer: MemoryBuffer(data: entry.data))
        return decoder.decodeArray([T].self, forKey: "_") ?? []
    }

    static func encodeRecords<T: Encodable>(_ records: [T]) -> CodableEntry {
        let encoder = PostboxEncoder()
        // Keep the existing root object-array format so previously saved records remain readable.
        encoder.encodeArray(records, forKey: "_")
        return CodableEntry(data: encoder.makeData())
    }

    static func observe<T: Decodable & Equatable>(_ postbox: Postbox, peerId: PeerId, key: ItemCacheEntryId, type: T.Type) -> Signal<[T], NoError> {
        let viewKey = PostboxViewKey.cachedItem(key)
        let peerKey = PostboxViewKey.basicPeer(peerId)
        let dataKey = PostboxViewKey.cachedPeerData(peerId: peerId)
        return postbox.combinedView(keys: [viewKey, peerKey, dataKey])
        |> map { view -> [T] in
            let peer = (view.views[peerKey] as? BasicPeerView)?.peer
            let cachedData = (view.views[dataKey] as? CachedPeerDataView)?.cachedPeerData
            guard let peer, self.allowsPeer(peer, cachedData: cachedData) else {
                return []
            }
            return self.readRecords(type, from: (view.views[viewKey] as? CachedItemView)?.value)
        }
        |> distinctUntilChanged
    }

    static func allowsContent(attributes: [MessageAttribute], media: [Media]) -> Bool {
        guard !attributes.contains(where: {
            $0 is AutoremoveTimeoutMessageAttribute
                || $0 is AutoclearTimeoutMessageAttribute
                || $0 is EphemeralMessageAttribute
                || $0 is EphemeralReplacementMessageAttribute
                || $0 is EphemeralOutgoingMessageAttribute
                || $0 is RestrictedContentMessageAttribute
                || $0 is AdMessageAttribute
        }) else {
            return false
        }
        // Keep ordinary text, link text, and ordinary file/photo captions. No underlying media is copied.
        return media.allSatisfy { $0 is TelegramMediaWebpage || $0 is TelegramMediaImage || $0 is TelegramMediaFile }
    }

    fileprivate static func allowsPeer(_ peer: Peer, cachedData: CachedPeerData?) -> Bool {
        guard !peer.isCopyProtectionEnabled else {
            return false
        }
        if let user = peer as? TelegramUser {
            if let data = cachedData as? CachedUserData,
               data.flags.contains(.copyProtectionEnabled) || data.flags.contains(.myCopyProtectionEnabled) {
                return false
            }
            return user.restrictionInfo == nil
        } else if let channel = peer as? TelegramChannel {
            return channel.restrictionInfo == nil
        } else {
            return peer is TelegramGroup
        }
    }

    static func allowsMessage(_ message: Message, transaction: Transaction) -> Bool {
        guard message.id.namespace == Namespaces.Message.Cloud,
              message.flags.contains(.Incoming),
              !message.flags.contains(.CopyProtected),
              !message.text.isEmpty,
              self.allowsContent(attributes: message.attributes, media: message.media),
              let peer = transaction.getPeer(message.id.peerId) else {
            return false
        }
        return self.allowsPeer(peer, cachedData: transaction.getPeerCachedData(peerId: message.id.peerId))
    }

    static func editTimestamp(_ attributes: [MessageAttribute]) -> Int32? {
        return attributes.lazy.compactMap { ($0 as? EditedMessageAttribute)?.date }.first
    }
}

private struct SoftgramNotifiedMessage: Codable {
    let peerId: Int64
    let messageId: Int32
    let threadId: Int64?
    let authorId: Int64?
    let timestamp: Int32
    let text: String
}

private struct SoftgramNotifiedMessages: Codable {
    var entries: [SoftgramNotifiedMessage]
}

private func softgramNotifiedMessagesKey() -> ItemCacheEntryId {
    return ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("notified"))
}

public func _internal_softgramRememberNotifiedMessage(transaction: Transaction, id: MessageId, threadId: Int64?, text: String) {
    guard id.namespace == Namespaces.Message.Cloud,
          id.peerId.namespace == Namespaces.Peer.CloudUser || id.peerId.namespace == Namespaces.Peer.CloudGroup || id.peerId.namespace == Namespaces.Peer.CloudChannel,
          !text.isEmpty else {
        return
    }
    let now = Int32(clamping: Int64(Date().timeIntervalSince1970))
    let key = softgramNotifiedMessagesKey()
    var stored = transaction.retrieveItemCacheEntry(id: key)?.get(SoftgramNotifiedMessages.self) ?? SoftgramNotifiedMessages(entries: [])
    stored.entries.removeAll { $0.timestamp < now - 2 * 24 * 60 * 60 || ($0.peerId == id.peerId.toInt64() && $0.messageId == id.id) }
    stored.entries.append(SoftgramNotifiedMessage(peerId: id.peerId.toInt64(), messageId: id.id, threadId: threadId, authorId: id.peerId.namespace == Namespaces.Peer.CloudUser ? id.peerId.toInt64() : nil, timestamp: now, text: String(text.prefix(4096))))
    if stored.entries.count > 200 {
        stored.entries.removeFirst(stored.entries.count - 200)
    }
    if let entry = CodableEntry(stored) {
        transaction.putItemCacheEntry(id: key, entry: entry)
    }
}

private func softgramRestoreNotifiedMessages(transaction: Transaction, matches: (SoftgramNotifiedMessage) -> Bool) -> [MessageId] {
    let key = softgramNotifiedMessagesKey()
    var stored = transaction.retrieveItemCacheEntry(id: key)?.get(SoftgramNotifiedMessages.self) ?? SoftgramNotifiedMessages(entries: [])
    let entries = stored.entries.filter(matches)
    var restored: [MessageId] = []
    var messages: [StoreMessage] = []
    for entry in entries {
        let id = MessageId(peerId: PeerId(entry.peerId), namespace: Namespaces.Message.Cloud, id: entry.messageId)
        guard transaction.getMessage(id) == nil,
              let peer = transaction.getPeer(id.peerId),
              SoftgramMessageArchive.allowsPeer(peer, cachedData: transaction.getPeerCachedData(peerId: id.peerId)) else {
            continue
        }
        messages.append(StoreMessage(id: .Id(id), customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: entry.threadId, timestamp: entry.timestamp, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: entry.authorId.map { PeerId($0) }, text: entry.text, attributes: [], media: []))
        restored.append(id)
    }
    if !messages.isEmpty {
        let _ = transaction.addMessages(messages, location: .Random)
    }
    stored.entries.removeAll(where: matches)
    if let entry = CodableEntry(stored) {
        transaction.putItemCacheEntry(id: key, entry: entry)
    }
    return restored
}

func softgramRestoreNotifiedMessages(transaction: Transaction, ids: [MessageId]) {
    let ids = Set(ids)
    let _ = softgramRestoreNotifiedMessages(transaction: transaction) { entry in
        ids.contains(MessageId(peerId: PeerId(entry.peerId), namespace: Namespaces.Message.Cloud, id: entry.messageId))
    }
}

func softgramRestoreNotifiedMessages(transaction: Transaction, globalIds: [Int32]) {
    let ids = Set(globalIds)
    let _ = softgramRestoreNotifiedMessages(transaction: transaction) { entry in
        let namespace = PeerId(entry.peerId).namespace
        return (namespace == Namespaces.Peer.CloudUser || namespace == Namespaces.Peer.CloudGroup) && ids.contains(entry.messageId)
    }
}

public func _internal_softgramArchiveNotifiedDeletions(transaction: Transaction, ids: [MessageId]) {
    softgramRestoreNotifiedMessages(transaction: transaction, ids: ids)
    softgramArchiveReceivedDeletions(transaction: transaction, ids: ids)
}

func softgramArchiveReceivedDeletions<IDs: Sequence>(transaction: Transaction, ids: IDs) where IDs.Element == MessageId {
    var byPeer: [PeerId: [SoftgramArchivedMessage]] = [:]
    for id in Set(ids) {
        if let message = transaction.getMessage(id), SoftgramMessageArchive.allowsMessage(message, transaction: transaction) {
            byPeer[id.peerId, default: []].append(SoftgramArchivedMessage(message: message))
        }
    }
    for (peerId, messages) in byPeer {
        let key = SoftgramMessageArchive.deletedKey(peerId)
        let stored = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
        var byId = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        for message in messages {
            byId[message.id] = message
        }
        let updated = byId.values.sorted { $0.id < $1.id }
        if updated != stored {
            transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(updated))
        }
    }
}

func softgramArchivePreviousVersion(transaction: Transaction, previous: Message, replacement: StoreMessage, allowsSameEditTimestamp: Bool = false) {
    guard previous.text != replacement.text,
          let newTimestamp = SoftgramMessageArchive.editTimestamp(replacement.attributes),
          replacement.flags.contains(.Incoming),
          !replacement.flags.contains(.CopyProtected),
          SoftgramMessageArchive.allowsContent(attributes: replacement.attributes, media: replacement.media),
          SoftgramMessageArchive.allowsMessage(previous, transaction: transaction) else {
        return
    }

    let previousTimestamp = SoftgramMessageArchive.editTimestamp(previous.attributes) ?? previous.timestamp
    guard newTimestamp > previousTimestamp || (allowsSameEditTimestamp && newTimestamp == previousTimestamp) else {
        return
    }
    let key = SoftgramMessageArchive.revisionsKey(previous.id)
    var revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: key))
    let revision = SoftgramMessageRevision(text: previous.text, timestamp: previousTimestamp)
    guard revisions.last != revision else {
        return
    }
    revisions.append(revision)
    transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(revisions))
}

public extension TelegramEngine.Messages {
    func softgramArchivedMessages(peerId: PeerId) -> Signal<[SoftgramArchivedMessage], NoError> {
        return SoftgramMessageArchive.observe(self.account.postbox, peerId: peerId, key: SoftgramMessageArchive.deletedKey(peerId), type: SoftgramArchivedMessage.self)
    }

    func softgramMessageRevisions(id: MessageId) -> Signal<[SoftgramMessageRevision], NoError> {
        return SoftgramMessageArchive.observe(self.account.postbox, peerId: id.peerId, key: SoftgramMessageArchive.revisionsKey(id), type: SoftgramMessageRevision.self)
    }
}
