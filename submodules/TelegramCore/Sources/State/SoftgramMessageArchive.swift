import Foundation
import Postbox
import SwiftSignalKit

/// Text and placement for a message whose server copy was deleted. The id is that of the original cloud
/// message. These records are never put into the message history table.
public struct SoftgramArchivedMessage: Codable, Equatable {
    public let id: MessageId
    public let stableId: UInt32
    public let timestamp: Int32
    public let threadId: Int64?
    public let authorId: PeerId?
    public let text: String
    public let isIncoming: Bool
    public let isNotificationPreview: Bool
    public let isMediaIncomplete: Bool
    let mediaRecords: [SoftgramArchivedMedia]
    let mediaDescriptors: [SoftgramArchivedMedia]?
    let metadata: SoftgramArchiveMessageMetadata?
    let mediaCaptureId: String?
    let mediaStorageGeneration: String?
    let mediaRemoved: Bool

    public var media: [Media] {
        guard !self.mediaRemoved else { return [] }
        return (self.mediaDescriptors ?? self.mediaRecords).compactMap { $0.decode() }.map { SoftgramShadowMedia.isolatedMedia($0, messageId: self.id, generation: self.mediaStorageGeneration) }
    }

    /// The id this record gets in the synthetic `SoftgramArchived` namespace. Equal to the original id, except for the own
    /// outgoing messages of a secret chat (namespace `Local`), whose numeric ids can equal those of incoming ones: those
    /// get bit 30 set (secret-chat local ids never get near 2^30).
    var displayId: Int32 {
        if self.id.peerId.namespace == Namespaces.Peer.SecretChat && self.id.namespace == Namespaces.Message.Local {
            return self.id.id | 0x4000_0000
        }
        return self.id.id
    }

    public var hasSavedMedia: Bool { return !self.mediaRemoved && self.mediaRecords.contains { $0.decode().flatMap(softgramArchivePrimaryResource) != nil } }
    public var hasMediaAttachment: Bool { return !self.mediaRemoved && (self.mediaDescriptors ?? self.mediaRecords).contains { $0.decode().flatMap(softgramArchivePrimaryResource) != nil } }

    private enum CodingKeys: String, CodingKey {
        case id
        case stableId
        case timestamp
        case threadId
        case authorId
        case text
        case isIncoming
        case isNotificationPreview
        case mediaRecords
        case mediaDescriptors
        case metadata
        case isMediaIncomplete
        case mediaCaptureId
        case mediaStorageGeneration
        case mediaRemoved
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
        self.isNotificationPreview = try container.decodeIfPresent(Bool.self, forKey: .isNotificationPreview) ?? false
        self.mediaRecords = try container.decodeIfPresent([SoftgramArchivedMedia].self, forKey: .mediaRecords) ?? []
        self.mediaDescriptors = try container.decodeIfPresent([SoftgramArchivedMedia].self, forKey: .mediaDescriptors)
        self.metadata = try container.decodeIfPresent(SoftgramArchiveMessageMetadata.self, forKey: .metadata)
        self.isMediaIncomplete = try container.decodeIfPresent(Bool.self, forKey: .isMediaIncomplete) ?? false
        self.mediaCaptureId = try container.decodeIfPresent(String.self, forKey: .mediaCaptureId)
        self.mediaStorageGeneration = try container.decodeIfPresent(String.self, forKey: .mediaStorageGeneration)
        self.mediaRemoved = try container.decodeIfPresent(Bool.self, forKey: .mediaRemoved) ?? false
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
        try container.encode(self.isNotificationPreview, forKey: .isNotificationPreview)
        try container.encode(self.mediaRecords, forKey: .mediaRecords)
        try container.encodeIfPresent(self.mediaDescriptors, forKey: .mediaDescriptors)
        try container.encodeIfPresent(self.metadata, forKey: .metadata)
        try container.encode(self.isMediaIncomplete, forKey: .isMediaIncomplete)
        try container.encodeIfPresent(self.mediaCaptureId, forKey: .mediaCaptureId)
        try container.encodeIfPresent(self.mediaStorageGeneration, forKey: .mediaStorageGeneration)
        if self.mediaRemoved { try container.encode(true, forKey: .mediaRemoved) }
    }

    init(id: MessageId, stableId: UInt32, timestamp: Int32, threadId: Int64?, authorId: PeerId?, text: String, isIncoming: Bool, isNotificationPreview: Bool) {
        self.id = id
        self.stableId = stableId
        self.timestamp = timestamp
        self.threadId = threadId
        self.authorId = authorId
        self.text = text
        self.isIncoming = isIncoming
        self.isNotificationPreview = isNotificationPreview
        self.mediaRecords = []
        self.mediaDescriptors = nil
        self.metadata = nil
        self.isMediaIncomplete = false
        self.mediaCaptureId = nil
        self.mediaStorageGeneration = nil
        self.mediaRemoved = false
    }

    init(message: Message, mediaRecords: [SoftgramArchivedMedia] = [], isMediaIncomplete: Bool = false, mediaCaptureId: String? = nil, authorIdFallback: PeerId? = nil) {
        self.id = message.id
        self.stableId = message.stableId
        self.timestamp = message.timestamp
        self.threadId = message.threadId
        self.authorId = message.author?.id ?? authorIdFallback
        self.text = message.text
        self.isIncoming = message.flags.contains(.Incoming)
        self.isNotificationPreview = false
        self.mediaRecords = mediaRecords
        self.mediaDescriptors = message.media.compactMap(SoftgramArchivedMedia.init)
        let metadata = SoftgramArchiveMessageMetadata(message: message)
        self.metadata = metadata
        self.isMediaIncomplete = isMediaIncomplete || metadata.isMediaIncomplete
        self.mediaCaptureId = mediaCaptureId
        self.mediaStorageGeneration = nil
        self.mediaRemoved = false
    }

    func withMediaRecords(_ records: [SoftgramArchivedMedia], incomplete: Bool, mediaCaptureId: String? = nil, mediaStorageGeneration: String? = nil) -> SoftgramArchivedMessage {
        return SoftgramArchivedMessage(id: self.id, stableId: self.stableId, timestamp: self.timestamp, threadId: self.threadId, authorId: self.authorId, text: self.text, isIncoming: self.isIncoming, isNotificationPreview: self.isNotificationPreview, mediaRecords: records, isMediaIncomplete: incomplete, mediaCaptureId: mediaCaptureId, mediaStorageGeneration: mediaStorageGeneration, mediaDescriptors: self.mediaDescriptors, metadata: self.metadata, mediaRemoved: self.mediaRemoved)
    }

    /// This (freshly encoded) message with the media save state of `previous` kept: saved records, descriptors, capture id and generation.
    func refreshingText(from previous: SoftgramArchivedMessage) -> SoftgramArchivedMessage {
        return SoftgramArchivedMessage(id: self.id, stableId: self.stableId, timestamp: self.timestamp, threadId: self.threadId, authorId: self.authorId ?? previous.authorId, text: self.text, isIncoming: self.isIncoming, isNotificationPreview: self.isNotificationPreview, mediaRecords: previous.mediaRecords, isMediaIncomplete: previous.isMediaIncomplete, mediaCaptureId: previous.mediaCaptureId, mediaStorageGeneration: previous.mediaStorageGeneration, mediaDescriptors: previous.mediaDescriptors, metadata: self.metadata, mediaRemoved: previous.mediaRemoved)
    }

    func withoutSavedMedia() -> SoftgramArchivedMessage {
        return SoftgramArchivedMessage(id: self.id, stableId: self.stableId, timestamp: self.timestamp, threadId: self.threadId, authorId: self.authorId, text: self.text, isIncoming: self.isIncoming, isNotificationPreview: self.isNotificationPreview, mediaRecords: [], isMediaIncomplete: true, mediaCaptureId: nil, mediaStorageGeneration: self.mediaStorageGeneration, mediaDescriptors: nil, metadata: self.metadata?.withoutAssociatedMedia(), mediaRemoved: true)
    }

    private init(id: MessageId, stableId: UInt32, timestamp: Int32, threadId: Int64?, authorId: PeerId?, text: String, isIncoming: Bool, isNotificationPreview: Bool, mediaRecords: [SoftgramArchivedMedia], isMediaIncomplete: Bool, mediaCaptureId: String?, mediaStorageGeneration: String?, mediaDescriptors: [SoftgramArchivedMedia]?, metadata: SoftgramArchiveMessageMetadata?, mediaRemoved: Bool) {
        self.id = id
        self.stableId = stableId
        self.timestamp = timestamp
        self.threadId = threadId
        self.authorId = authorId
        self.text = text
        self.isIncoming = isIncoming
        self.isNotificationPreview = isNotificationPreview
        self.mediaRecords = mediaRecords
        self.isMediaIncomplete = isMediaIncomplete
        self.mediaCaptureId = mediaCaptureId
        self.mediaStorageGeneration = mediaStorageGeneration
        self.mediaDescriptors = mediaDescriptors
        self.metadata = metadata
        self.mediaRemoved = mediaRemoved
    }

    /// A read-only message for the local archive. Never insert it into live Postbox history.
    public func restoredMessage(peers fallbackPeers: [PeerId: Peer] = [:], textPrefix: String = "", savedMediaOnly: Bool = false) -> Message {
        var peers = SimpleDictionary<PeerId, Peer>()
        for (id, peer) in fallbackPeers { peers[id] = peer }
        if let metadata = self.metadata {
            for (id, peer) in metadata.peers { peers[id] = peer }
        }
        let author = self.metadata?.author ?? self.authorId.flatMap { peers[$0] }
        if let author { peers[author.id] = author }
        let attributes: [MessageAttribute] = (self.metadata?.attributes ?? []).compactMap { attribute in
            if self.mediaRemoved && attribute is RichTextMessageAttribute { return nil }
            if let entities = attribute as? TextEntitiesMessageAttribute {
                let offset = textPrefix.utf16.count
                let kept = entities.entities.filter { entity in
                    if self.mediaRemoved, case .CustomEmoji = entity.type { return false }
                    return true
                }
                return TextEntitiesMessageAttribute(entities: kept.map {
                    MessageTextEntity(range: ($0.range.lowerBound + offset) ..< ($0.range.upperBound + offset), type: $0.type)
                })
            }
            return attribute
        }
        return Message(stableId: self.stableId, stableVersion: 0,
            id: MessageId(peerId: self.id.peerId, namespace: Namespaces.Message.SoftgramArchived, id: self.displayId),
            globallyUniqueId: nil, groupingKey: self.metadata?.groupingKey,
            groupInfo: self.metadata?.groupStableId.flatMap(UInt32.init(exactly:)).map(MessageGroupInfo.init(stableId:)),
            threadId: self.threadId, timestamp: self.timestamp, flags: self.isIncoming ? [.Incoming] : [],
            tags: [], globalTags: [], localTags: [], customTags: [], forwardInfo: self.metadata?.forwardInfo,
            author: author, text: textPrefix + self.text, attributes: attributes,
            media: self.mediaRemoved ? [] : (savedMediaOnly ? self.mediaRecords.compactMap { $0.decode() }.map { SoftgramShadowMedia.isolatedMedia($0, messageId: self.id, generation: self.mediaStorageGeneration) } : self.media),
            peers: peers,
            associatedMessages: self.metadata?.associatedMessages ?? SimpleDictionary<MessageId, Message>(),
            associatedMessageIds: attributes.flatMap { $0.associatedMessageIds },
            associatedMedia: (self.mediaRemoved ? [:] : (self.metadata?.associatedMedia ?? [:])).mapValues { SoftgramShadowMedia.isolatedMedia($0, messageId: self.id, generation: self.mediaStorageGeneration) }, associatedThreadInfo: nil, associatedStories: [:])
    }
}

/// A locally observed earlier text or caption. The timestamp is when that version was sent or edited.
public struct SoftgramMessageRevision: Codable, Equatable {
    public let text: String
    public let timestamp: Int32
    public let snapshot: SoftgramArchivedMessage?
    public let revisionId: String?

    init(text: String, timestamp: Int32, snapshot: SoftgramArchivedMessage? = nil, revisionId: String? = nil) {
        self.text = text
        self.timestamp = timestamp
        self.snapshot = snapshot
        self.revisionId = revisionId
    }

    func withSnapshot(_ snapshot: SoftgramArchivedMessage) -> SoftgramMessageRevision {
        return SoftgramMessageRevision(text: self.text, timestamp: self.timestamp, snapshot: snapshot, revisionId: self.revisionId)
    }
}

enum SoftgramMessageArchive {
    private struct SuppressionMarker: Codable {
        let value: Bool
    }
    // Core and the application use nonnegative collection ids. This collection is owned by the account's Postbox
    // and item-cache entries persist on disk without eviction. The first key byte separates archives and revisions.
    private static let collectionId: ItemCacheCollectionId = -1

    private static func suppressedKey(_ id: MessageId) -> ItemCacheEntryId {
        let key = ValueBoxKey(length: 1 + 8 + 4 + 4)
        key.setInt8(0, value: 125)
        key.setInt64(1, value: id.peerId.toInt64())
        key.setInt32(9, value: id.namespace)
        key.setInt32(13, value: id.id)
        return ItemCacheEntryId(collectionId: self.collectionId, key: key)
    }

    static func isSuppressed(_ id: MessageId, transaction: Transaction) -> Bool {
        return transaction.retrieveItemCacheEntry(id: suppressedKey(id)) != nil
    }

    static func suppress(_ id: MessageId, transaction: Transaction) {
        if let entry = CodableEntry(SuppressionMarker(value: true)) {
            transaction.putItemCacheEntry(id: suppressedKey(id), entry: entry)
        }
    }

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

    /// `isSecretChat` (step I): a secret chat's self-destructing messages are exactly what the pool must keep (text and
    /// metadata always; the media only when the file is still in the cache), so the timer attributes do not exclude them.
    static func allowsContent(attributes: [MessageAttribute], media: [Media], isSecretChat: Bool = false) -> Bool {
        guard isSecretChat ? !attributes.contains(where: { $0 is RestrictedContentMessageAttribute || $0 is AdMessageAttribute }) : !attributes.contains(where: {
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
        if isSecretChat {
            return !media.contains(where: { $0 is TelegramMediaAction })
        }
        return media.allSatisfy { $0 is TelegramMediaWebpage || $0 is TelegramMediaImage || $0 is TelegramMediaFile }
    }

    fileprivate static func allowsPeer(_ peer: Peer, cachedData: CachedPeerData?) -> Bool {
        guard !peer.isCopyProtectionEnabled else {
            return false
        }
        if peer is TelegramSecretChat {
            // Step I: secret chats are part of the general pool of deleted messages (no vault, no separate switch).
            return true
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

    static func allowsMessage(_ message: Message, transaction: Transaction, incomingOnly: Bool = true, allowEmptyText: Bool = false) -> Bool {
        let isSecret = self.isSecretMessageId(message.id)
        guard message.id.namespace == Namespaces.Message.Cloud || isSecret,
              (!incomingOnly || message.flags.contains(.Incoming)),
              !message.flags.contains(.CopyProtected),
              (!message.text.isEmpty || allowEmptyText),
              self.allowsContent(attributes: message.attributes, media: message.media, isSecretChat: isSecret),
              let peer = transaction.getPeer(message.id.peerId) else {
            return false
        }
        return self.allowsPeer(peer, cachedData: transaction.getPeerCachedData(peerId: message.id.peerId))
    }

    /// A message of a secret chat (decrypted incoming or own outgoing namespace).
    static func isSecretMessageId(_ id: MessageId) -> Bool {
        return id.peerId.namespace == Namespaces.Peer.SecretChat
            && (id.namespace == Namespaces.Message.SecretIncoming || id.namespace == Namespaces.Message.Local)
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
    // Kept until the peer is available so a deletion received before its peer is not lost.
    var deleted: Bool?
}

private struct SoftgramNotifiedMessages: Codable {
    var entries: [SoftgramNotifiedMessage]
}

private func softgramNotifiedMessagesKey() -> ItemCacheEntryId {
    return ItemCacheEntryId(collectionId: -1, key: ValueBoxKey("notified"))
}

public func _internal_softgramRememberNotifiedMessage(transaction: Transaction, id: MessageId, threadId: Int64?, text: String) {
    guard ShadowStorageSettings.isEnabled(.deletedMessages),
          id.namespace == Namespaces.Message.Cloud,
          id.peerId.namespace == Namespaces.Peer.CloudUser || id.peerId.namespace == Namespaces.Peer.CloudGroup || id.peerId.namespace == Namespaces.Peer.CloudChannel,
          !text.isEmpty else {
        return
    }
    let now = Int32(clamping: Int64(Date().timeIntervalSince1970))
    let key = softgramNotifiedMessagesKey()
    var stored = transaction.retrieveItemCacheEntry(id: key)?.get(SoftgramNotifiedMessages.self) ?? SoftgramNotifiedMessages(entries: [])
    guard !stored.entries.contains(where: { $0.deleted == true && $0.peerId == id.peerId.toInt64() && $0.messageId == id.id }) else { return }
    stored.entries.removeAll { ($0.deleted != true && $0.timestamp < now - 2 * 24 * 60 * 60) || ($0.peerId == id.peerId.toInt64() && $0.messageId == id.id && $0.deleted != true) }
    stored.entries.append(SoftgramNotifiedMessage(peerId: id.peerId.toInt64(), messageId: id.id, threadId: threadId, authorId: id.peerId.namespace == Namespaces.Peer.CloudUser ? id.peerId.toInt64() : nil, timestamp: now, text: String(text.prefix(4096)), deleted: nil))
    let activeIndices = stored.entries.indices.filter { stored.entries[$0].deleted != true }
    if activeIndices.count > 200 {
        let remove = Set(activeIndices.prefix(activeIndices.count - 200))
        stored.entries = stored.entries.enumerated().compactMap { remove.contains($0.offset) ? nil : $0.element }
    }
    if let entry = CodableEntry(stored) {
        transaction.putItemCacheEntry(id: key, entry: entry)
    }
}

private func softgramRestoreNotifiedMessages(transaction: Transaction, matches: (SoftgramNotifiedMessage) -> Bool) -> [MessageId] {
    guard ShadowStorageSettings.isEnabled(.deletedMessages) else { return [] }
    let key = softgramNotifiedMessagesKey()
    var stored = transaction.retrieveItemCacheEntry(id: key)?.get(SoftgramNotifiedMessages.self) ?? SoftgramNotifiedMessages(entries: [])
    var restored: [MessageId] = []
    var messages: [StoreMessage] = []
    var remaining: [SoftgramNotifiedMessage] = []
    for var entry in stored.entries {
        guard matches(entry) else {
            remaining.append(entry)
            continue
        }
        let id = MessageId(peerId: PeerId(entry.peerId), namespace: Namespaces.Message.Cloud, id: entry.messageId)
        if SoftgramMessageArchive.isSuppressed(id, transaction: transaction) {
            continue
        }
        if transaction.getMessage(id) != nil {
            continue
        }
        guard let peer = transaction.getPeer(id.peerId) else {
            entry.deleted = true
            remaining.append(entry)
            continue
        }
        guard SoftgramMessageArchive.allowsPeer(peer, cachedData: transaction.getPeerCachedData(peerId: id.peerId)) else { continue }
        messages.append(StoreMessage(id: .Id(id), customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: entry.threadId, timestamp: entry.timestamp, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: entry.authorId.map { PeerId($0) }, text: entry.text, attributes: [], media: []))
        restored.append(id)
    }
    if !messages.isEmpty {
        let _ = transaction.addMessages(messages, location: .Random)
    }
    // Preserve the fact that a push may contain only a shortened preview rather than message text.
    for id in restored {
        guard let message = transaction.getMessage(id) else { continue }
        let key = SoftgramMessageArchive.deletedKey(id.peerId)
        var records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
        let snapshot = SoftgramArchivedMessage(id: id, stableId: message.stableId, timestamp: message.timestamp, threadId: message.threadId, authorId: message.author?.id, text: message.text, isIncoming: true, isNotificationPreview: true)
        if !records.contains(where: { $0.id == id && !$0.isNotificationPreview }) {
            records.removeAll { $0.id == id }
            records.append(snapshot)
            records.sort { $0.id < $1.id }
            transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(records))
            SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: id.peerId, messages: records)
        }
    }
    stored.entries = remaining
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

public func _internal_softgramArchiveNotifiedDeletions(transaction: Transaction, ids: [MessageId], postbox: Postbox? = nil) {
    // Archive only real messages. Restoring a missing push preview below already records
    // its incomplete provenance and must not be re-archived as a full message.
    softgramArchiveReceivedDeletions(transaction: transaction, ids: ids, postbox: postbox)
    softgramRestoreNotifiedMessages(transaction: transaction, ids: ids)
}

func softgramRestorePendingNotifiedMessages(transaction: Transaction, peerId: PeerId, postbox: Postbox? = nil) {
    guard transaction.getPeer(peerId) != nil else { return }
    let stored = transaction.retrieveItemCacheEntry(id: softgramNotifiedMessagesKey())?.get(SoftgramNotifiedMessages.self) ?? SoftgramNotifiedMessages(entries: [])
    let pendingIds = stored.entries.filter { $0.deleted == true && $0.peerId == peerId.toInt64() }.map {
        MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: $0.messageId)
    }
    if !pendingIds.isEmpty {
        softgramArchiveReceivedDeletions(transaction: transaction, ids: pendingIds, postbox: postbox)
    }
    let restored = softgramRestoreNotifiedMessages(transaction: transaction) { $0.deleted == true && $0.peerId == peerId.toInt64() }
    if !pendingIds.isEmpty {
        // Existing full messages are handled by normal synchronization; only remove the temporary
        // messages created above to allocate stable IDs for notification previews.
        transaction.deleteMessages(restored, forEachMedia: nil)
    }
}

func softgramMessageNeedsMediaCapture(_ message: Message) -> Bool {
    if !message.media.isEmpty { return true }
    let referenced = Set(message.attributes.flatMap { $0.associatedMediaIds })
    return !referenced.isEmpty
}

/// `force` (step I, "Delete for companion"): an explicit user action saves regardless of the global "Save deleted
/// messages" switch, which governs only the passive routes (remote deletions, timers).
func softgramArchiveReceivedDeletions<IDs: Sequence>(transaction: Transaction, ids: IDs, postbox: Postbox? = nil, force: Bool = false) where IDs.Element == MessageId {
    guard force || ShadowStorageSettings.isEnabled(.deletedMessages) else { return }
    var byPeer: [PeerId: [(message: Message, archive: SoftgramArchivedMessage)]] = [:]
    var pendingMedia: [(message: Message, attemptId: String)] = []
    for id in Set(ids) {
        if !SoftgramMessageArchive.isSuppressed(id, transaction: transaction), let message = transaction.getMessage(id), SoftgramMessageArchive.allowsMessage(message, transaction: transaction, incomingOnly: false, allowEmptyText: !message.media.isEmpty) {
            let needsCapture = softgramMessageNeedsMediaCapture(message)
            let attemptId = postbox != nil && needsCapture ? UUID().uuidString : nil
            byPeer[id.peerId, default: []].append((message, SoftgramArchivedMessage(message: message, isMediaIncomplete: needsCapture, mediaCaptureId: attemptId)))
        }
    }
    for (peerId, messages) in byPeer {
        let key = SoftgramMessageArchive.deletedKey(peerId)
        let stored = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
        var byId = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        for (original, message) in messages {
            if let previous = byId[message.id], previous.mediaRemoved || !previous.mediaRecords.isEmpty || previous.mediaStorageGeneration != nil || previous.mediaCaptureId != nil {
                continue
            }
            byId[message.id] = message
            if let attemptId = message.mediaCaptureId { pendingMedia.append((original, attemptId)) }
        }
        let updated = byId.values.sorted { $0.id < $1.id }
        if updated != stored {
            transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(updated))
        }
        SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peerId, messages: updated)
    }
    if let postbox {
        for item in pendingMedia { SoftgramShadowMedia.scheduleCapture(message: item.message, postbox: postbox, attemptId: item.attemptId) }
    }
}

/// Compare authored content, excluding transport state and the edit timestamp itself.
func softgramArchiveEditAttributes(_ attributes: [MessageAttribute]) -> [Data] {
    return attributes.filter { $0 is TextEntitiesMessageAttribute || $0 is RichTextMessageAttribute || $0 is MediaSpoilerMessageAttribute }.map {
        let encoder = PostboxEncoder()
        encoder.encodeRootObject($0)
        return encoder.makeData()
    }
}

func softgramArchivePreviousVersion(transaction: Transaction, previous: Message, replacement: StoreMessage, allowsSameEditTimestamp: Bool = false, postbox: Postbox? = nil) {
    let mediaChanged = softgramArchiveMediaContent(previous.media) != softgramArchiveMediaContent(replacement.media)
    let contentChanged = previous.text != replacement.text || mediaChanged
        || softgramArchiveEditAttributes(previous.attributes) != softgramArchiveEditAttributes(replacement.attributes)
    guard ShadowStorageSettings.isEnabled(.editHistory),
          !SoftgramMessageArchive.isSuppressed(previous.id, transaction: transaction),
          contentChanged,
          let newTimestamp = SoftgramMessageArchive.editTimestamp(replacement.attributes),
          previous.flags.contains(.Incoming) == replacement.flags.contains(.Incoming),
          !replacement.flags.contains(.CopyProtected),
          SoftgramMessageArchive.allowsContent(attributes: replacement.attributes, media: replacement.media),
          SoftgramMessageArchive.allowsMessage(previous, transaction: transaction, incomingOnly: false, allowEmptyText: !previous.media.isEmpty) else {
        return
    }
    let previousEditTimestamp = SoftgramMessageArchive.editTimestamp(previous.attributes)
    let previousTimestamp = previousEditTimestamp ?? previous.timestamp
    guard newTimestamp > previousTimestamp || (newTimestamp == previousTimestamp && (previousEditTimestamp == nil || allowsSameEditTimestamp)) else {
        return
    }
    let key = SoftgramMessageArchive.revisionsKey(previous.id)
    var revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: key))
    let revisionId = UUID().uuidString
    let needsCapture = softgramMessageNeedsMediaCapture(previous)
    let attemptId = postbox != nil && needsCapture ? UUID().uuidString : nil
    let snapshot = SoftgramArchivedMessage(message: previous, isMediaIncomplete: needsCapture, mediaCaptureId: attemptId)
    if let last = revisions.last, last.text == previous.text, last.timestamp == previousTimestamp,
       (last.snapshot?.metadata == snapshot.metadata && last.snapshot?.mediaDescriptors == snapshot.mediaDescriptors
        || last.snapshot == nil && previous.media.isEmpty && softgramArchiveEditAttributes(previous.attributes).isEmpty) {
        return
    }
    let revision = SoftgramMessageRevision(text: previous.text, timestamp: previousTimestamp, snapshot: snapshot, revisionId: revisionId)
    guard !SoftgramRevisionSuppression.contains(transaction: transaction, id: previous.id, revision: revision) else { return }
    revisions.append(revision)
    transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(revisions))
    SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: previous.id, timestamp: previous.timestamp, revisions: revisions)
    if let postbox, let attemptId {
        SoftgramShadowMedia.scheduleCapture(message: previous, postbox: postbox, attemptId: attemptId, target: .revision(revisionId))
    }
}

struct SoftgramShadowMediaReference: Codable, Equatable {
    let messageId: MessageId
    let generation: String?
    var revisionGenerations: [String] = []
    // Optional for compatibility with journals written before exact legacy ownership.
    var generationIsOwned: Bool? = nil
    var includesLegacy: Bool? = nil

    var generations: [String?] {
        var result: [String?] = self.generationIsOwned == false ? [] : [self.generation]
        result.append(contentsOf: self.revisionGenerations.map { Optional($0) })
        if self.includesLegacy == true { result.append(nil) }
        var seen = Set<String?>()
        return result.filter { seen.insert($0).inserted }
    }
}

/// Removes only locally saved edit versions. Distinct future edits can still be retained.
@discardableResult
func _internal_softgramRemoveMessageRevisions(transaction: Transaction, id: MessageId) -> [SoftgramShadowMediaReference] {
    guard !ShadowDeletionTracking.isPending(transaction: transaction, id: id) else { return [] }
    let key = SoftgramMessageArchive.revisionsKey(id)
    let revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: key))
    let deleted = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(id.peerId))).first { $0.id == id }
    let references = Set(revisions.compactMap { $0.snapshot?.mediaStorageGeneration }).sorted().filter {
        deleted?.mediaStorageGeneration != $0
    }.map {
        SoftgramShadowMediaReference(messageId: id, generation: $0)
    } + (deleted == nil || deleted?.mediaStorageGeneration != nil ?
        (revisions.contains(where: { $0.snapshot?.mediaStorageGeneration == nil && (!($0.snapshot?.mediaRecords.isEmpty ?? true) || ($0.snapshot?.metadata?.hasAssociatedMedia ?? false)) }) ? [SoftgramShadowMediaReference(messageId: id, generation: nil)] : []) : [])
    guard SoftgramArchiveCleanup.register(transaction: transaction, references: references) else { return [] }
    SoftgramRevisionSuppression.add(transaction: transaction, id: id, revisions: revisions)
    transaction.removeItemCacheEntry(id: key)
    SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: id, timestamp: 0, revisions: [])
    return references
}

@discardableResult
func _internal_softgramRemoveArchivedMessage(transaction: Transaction, id: MessageId, stableId: UInt32) -> SoftgramShadowMediaReference? {
    guard id.namespace == Namespaces.Message.SoftgramArchived else { return nil }
    let key = SoftgramMessageArchive.deletedKey(id.peerId)
    let stored = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
    let matches = stored.filter { $0.displayId == id.id && $0.stableId == stableId }
    guard matches.count == 1, let originalId = matches.first?.id else { return nil }
    guard !ShadowDeletionTracking.isPending(transaction: transaction, id: originalId) else { return nil }
    let revisionKey = SoftgramMessageArchive.revisionsKey(originalId)
    let revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: revisionKey))
    let generations = Set(revisions.compactMap { $0.snapshot?.mediaStorageGeneration }).sorted()
    let deleted = matches[0]
    let deletedOwnsMedia = deleted.mediaStorageGeneration != nil || !deleted.mediaRecords.isEmpty || (deleted.metadata?.hasAssociatedMedia ?? false)
    let hasLegacyRevision = revisions.contains { revision in
        guard let snapshot = revision.snapshot, snapshot.mediaStorageGeneration == nil else { return false }
        return !snapshot.mediaRecords.isEmpty || (snapshot.metadata?.hasAssociatedMedia ?? false)
    }
    let reference = SoftgramShadowMediaReference(messageId: originalId, generation: deleted.mediaStorageGeneration, revisionGenerations: generations, generationIsOwned: deletedOwnsMedia, includesLegacy: hasLegacyRevision)
    guard SoftgramArchiveCleanup.register(transaction: transaction, references: [reference]) else { return nil }
    let remaining = stored.filter { $0.id != originalId }
    if remaining.isEmpty {
        transaction.removeItemCacheEntry(id: key)
    } else {
        transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(remaining))
    }
    transaction.removeItemCacheEntry(id: revisionKey)
    SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: id.peerId, messages: remaining)
    SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: originalId, timestamp: 0, revisions: [])
    SoftgramMessageArchive.suppress(originalId, transaction: transaction)
    return reference
}

public extension TelegramEngine.Messages {
    /// Delete one synthetic archived message locally. Never sends a Telegram deletion request.
    func softgramRemoveArchivedMessage(id: MessageId, stableId: UInt32) -> Signal<Void, NoError> {
        return self.account.postbox.transaction { transaction -> SoftgramShadowMediaReference? in
            return _internal_softgramRemoveArchivedMessage(transaction: transaction, id: id, stableId: stableId)
        }
        |> mapToSignal { removed in
            SoftgramArchiveCleanup.finish(postbox: self.account.postbox, references: removed.map { [$0] } ?? [])
        }
    }

    func softgramArchivedMessages(peerId: PeerId) -> Signal<[SoftgramArchivedMessage], NoError> {
        let postbox = self.account.postbox
        // A deletion push can arrive before its peer. Retry when that peer or its cached data arrives,
        // without briefly placing the recovered notification in the visible message history.
        return postbox.combinedView(keys: [.basicPeer(peerId), .cachedPeerData(peerId: peerId)])
        |> mapToSignal { _ -> Signal<[SoftgramArchivedMessage], NoError> in
            return postbox.transaction { transaction -> Void in
                softgramRestorePendingNotifiedMessages(transaction: transaction, peerId: peerId, postbox: postbox)
                let key = SoftgramMessageArchive.deletedKey(peerId)
                let existing = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
                SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peerId, messages: existing)
            }
            |> mapToSignal { _ in
                return combineLatest(
                    SoftgramMessageArchive.observe(postbox, peerId: peerId, key: SoftgramMessageArchive.deletedKey(peerId), type: SoftgramArchivedMessage.self),
                    postbox.mediaBox.didRemoveResources
                )
                |> deliverOn(SoftgramShadowMedia.restoreQueue)
                |> map { messages, _ -> [SoftgramArchivedMessage] in
                    for message in messages where message.mediaStorageGeneration != nil || !message.mediaRecords.isEmpty {
                        SoftgramShadowMedia.restore(message: message, mediaBox: postbox.mediaBox)
                    }
                    return messages
                }
            }
        }
    }

    /// Validate that a saved version still exists, then restore only its own media on a worker queue.
    func softgramPrepareArchivedMessage(snapshot: SoftgramArchivedMessage) -> Signal<Message?, NoError> {
        let postbox = self.account.postbox
        return postbox.transaction { transaction -> SoftgramArchivedMessage? in
            guard !SoftgramMessageArchive.isSuppressed(snapshot.id, transaction: transaction) else { return nil }
            let deleted = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(snapshot.id.peerId)))
            if deleted.contains(snapshot) { return snapshot }
            let revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(snapshot.id)))
            return revisions.contains(where: { $0.snapshot == snapshot }) ? snapshot : nil
        }
        |> deliverOn(SoftgramShadowMedia.restoreQueue)
        |> map { stored in stored.flatMap { SoftgramShadowMedia.preparedMessage(message: $0, mediaBox: postbox.mediaBox) } }
    }

    func softgramPrepareArchivedMessage(id: MessageId, stableId: UInt32) -> Signal<Message?, NoError> {
        guard id.namespace == Namespaces.Message.SoftgramArchived else { return .single(nil) }
        let postbox = self.account.postbox
        return postbox.transaction { transaction -> SoftgramArchivedMessage? in
            let records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(id.peerId)))
            return records.first { $0.displayId == id.id && $0.stableId == stableId }
        }
        |> deliverOn(SoftgramShadowMedia.restoreQueue)
        |> map { stored in stored.flatMap { SoftgramShadowMedia.preparedMessage(message: $0, mediaBox: postbox.mediaBox) } }
    }

    /// Delete saved versions and their isolated files without deleting the live message.
    func softgramRemoveMessageRevisions(id: MessageId) -> Signal<Void, NoError> {
        return self.account.postbox.transaction { transaction in
            return _internal_softgramRemoveMessageRevisions(transaction: transaction, id: id)
        }
        |> mapToSignal { removed in
            SoftgramArchiveCleanup.finish(postbox: self.account.postbox, references: removed)
        }
    }

    func softgramMessageRevisions(id: MessageId) -> Signal<[SoftgramMessageRevision], NoError> {
        let postbox = self.account.postbox
        return combineLatest(
            SoftgramMessageArchive.observe(postbox, peerId: id.peerId, key: SoftgramMessageArchive.revisionsKey(id), type: SoftgramMessageRevision.self),
            postbox.mediaBox.didRemoveResources
        )
        |> deliverOn(SoftgramShadowMedia.restoreQueue)
        |> map { revisions, _ in
            for revision in revisions {
                if let snapshot = revision.snapshot { SoftgramShadowMedia.restore(message: snapshot, mediaBox: postbox.mediaBox, includeAttachments: false) }
            }
            return revisions
        }
    }
}

/// Logical archive payload and file lengths, including legacy ordinary records.
public struct SoftgramShadowStoragePeerStats: Equatable {
    public let peerId: PeerId
    public let title: String
    public let bytes: Int64
    public let messageCount: Int
}

public struct SoftgramShadowStorageStats: Equatable {
    public let peers: [SoftgramShadowStoragePeerStats]
    public let totalBytes: Int64
    public let retainedBytes: Int64
    public let inventoryComplete: Bool
}

public extension TelegramEngine.Messages {
    /// Includes all ordinary archive rows, every media generation and retained/unassigned files.
    func softgramShadowStorageStats() -> Signal<SoftgramShadowStorageStats, NoError> {
        let postbox = self.account.postbox
        return combineLatest(postbox.combinedView(keys: [.cachedItem(SoftgramArchiveIndex.peersKey)]), SoftgramArchiveStorageUpdates.changes)
        |> mapToSignal { _ in
            return postbox.transaction { transaction -> SoftgramShadowStorageStats in
                guard let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: postbox.mediaBox) else {
                    return SoftgramShadowStorageStats(peers: [], totalBytes: 0, retainedBytes: 0, inventoryComplete: false)
                }
                var peers: [SoftgramShadowStoragePeerStats] = []
                var retainedBytes = inventory.retainedBytes
                for (peerId, bytes) in inventory.peerBytes {
                    if peerId.namespace == Namespaces.Peer.SecretChat {
                        retainedBytes += bytes // A subset of the already overflow-checked total.
                        continue
                    }
                    let title = transaction.getPeer(peerId)?.debugDisplayTitle ?? "Unknown Chat"
                    let count = inventory.candidates.filter { $0.id.peerId == peerId }.count
                    peers.append(SoftgramShadowStoragePeerStats(peerId: peerId, title: title, bytes: bytes, messageCount: count))
                }
                peers.sort { first, second in
                    if first.bytes == second.bytes { return first.peerId.toInt64() < second.peerId.toInt64() }
                    return first.bytes > second.bytes
                }
                return SoftgramShadowStorageStats(peers: peers, totalBytes: inventory.totalBytes, retainedBytes: retainedBytes, inventoryComplete: true)
            }
        }
        |> distinctUntilChanged
    }

    /// Removes ordinary saved copies only. Never sends a server deletion request.
    /// Unknown files, other archive types and pending captures/deletions are retained.
    func softgramClearShadowStorage(peerId: PeerId?, before: Int32?, mediaOnly: Bool = false) -> Signal<Void, NoError> {
        let mediaBox = self.account.postbox.mediaBox
        return self.account.postbox.transaction { transaction -> [SoftgramShadowMediaReference] in
            guard let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: mediaBox) else { return [] }
            if !mediaOnly { softgramClearNotifiedArchive(transaction: transaction, peerId: peerId, before: before) }
            let selected = Set(inventory.candidates.filter {
                !$0.pinned && (peerId == nil || $0.id.peerId == peerId) && (before == nil || $0.timestamp < before!)
            }.map { $0.id })
            return softgramRemoveInventoryRecords(transaction: transaction, inventory: inventory, selected: selected, mediaOnly: mediaOnly)
        }
        |> mapToSignal { removed in
            SoftgramArchiveCleanup.finish(postbox: self.account.postbox, references: removed)
        }
    }

}

@discardableResult
func softgramClearIndexedTextArchive(transaction: Transaction, peerId: PeerId?, before: Int32?) -> [SoftgramShadowMediaReference] {
    var removedIds: [SoftgramShadowMediaReference] = []
    softgramClearNotifiedArchive(transaction: transaction, peerId: peerId, before: before)
    let peerIds = peerId.map { [$0] } ?? SoftgramArchiveIndex.peerIds(transaction: transaction)
    for id in peerIds {
        let entries = SoftgramArchiveIndex.entries(transaction: transaction, peerId: id)
        // A server-side deletion may already be in flight. Its only retained copy must not be
        // cleared until Telegram has confirmed the deletion or reported a failure.
        let selected = entries.filter { (before == nil || $0.timestamp < before!) && !ShadowDeletionTracking.isPending(transaction: transaction, id: $0.messageId) }
        guard !selected.isEmpty else { continue }
        let selectedIds = Set(selected.map { $0.messageId })
        let key = SoftgramMessageArchive.deletedKey(id)
        let allRecords = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
        let records = allRecords.filter { !selectedIds.contains($0.id) }
        if records.isEmpty {
            transaction.removeItemCacheEntry(id: key)
        } else {
            transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(records))
        }
        SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: id, messages: records)
        for entry in selected {
            let generation = allRecords.first(where: { $0.id == entry.messageId })?.mediaStorageGeneration
            let revisionKey = SoftgramMessageArchive.revisionsKey(entry.messageId)
            let revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: revisionKey))
            let revisionGenerations = Set(revisions.compactMap { $0.snapshot?.mediaStorageGeneration }).sorted()
            removedIds.append(SoftgramShadowMediaReference(messageId: entry.messageId, generation: generation, revisionGenerations: revisionGenerations))
            SoftgramMessageArchive.suppress(entry.messageId, transaction: transaction)
            transaction.removeItemCacheEntry(id: revisionKey)
            SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: entry.messageId, timestamp: entry.timestamp, revisions: [])
        }
    }
    return removedIds
}

func softgramClearNotifiedArchive(transaction: Transaction, peerId: PeerId?, before: Int32?) {
    let notifiedKey = softgramNotifiedMessagesKey()
    if var notified = transaction.retrieveItemCacheEntry(id: notifiedKey)?.get(SoftgramNotifiedMessages.self) {
        notified.entries.removeAll { entry in
            let id = MessageId(peerId: PeerId(entry.peerId), namespace: Namespaces.Message.Cloud, id: entry.messageId)
            return (peerId == nil || entry.peerId == peerId?.toInt64())
                && (before == nil || entry.timestamp < before!)
                && !ShadowDeletionTracking.isPending(transaction: transaction, id: id)
        }
        if notified.entries.isEmpty {
            transaction.removeItemCacheEntry(id: notifiedKey)
        } else if let value = CodableEntry(notified) {
            transaction.putItemCacheEntry(id: notifiedKey, entry: value)
        }
    }
}
