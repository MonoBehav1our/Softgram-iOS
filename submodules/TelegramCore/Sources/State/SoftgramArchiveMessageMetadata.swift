import Foundation
import Postbox

/// Presentation metadata for an ordinary archived message. This is not a full-fidelity snapshot.
struct SoftgramArchiveMessageMetadata: Codable, Equatable {
    private struct Reply: Codable, Equatable {
        let id: MessageId
        let stableId: Int64
        let timestamp: Int32
        let author: Data?
        let text: String
        let textEntities: Data?
    }
    let groupingKey: Int64?
    let groupStableId: Int64?
    private let attributeData: [Data]
    private let peerData: [Data]
    private let authorData: Data?
    private let forward: SoftgramSnapshotMessage.Forward?
    private let associatedMediaData: [Data]
    private let missingReferencedMedia: Bool?
    private let replies: [Reply]?

    var isMediaIncomplete: Bool { return self.missingReferencedMedia ?? false }
    var hasAssociatedMedia: Bool { return !self.associatedMediaData.isEmpty }
    var hasValidPostboxPayloads: Bool {
        let direct = self.attributeData + self.peerData + self.associatedMediaData
        let optional = [self.authorData, self.forward?.author, self.forward?.source].compactMap { $0 }
        let replies = (self.replies ?? []).flatMap { [$0.author, $0.textEntities].compactMap { $0 } }
        return (direct + optional + replies).allSatisfy { SoftgramArchiveInventory.validatePostboxObjectData($0) }
    }

    private static func encode(_ object: PostboxCoding) -> Data {
        let encoder = PostboxEncoder()
        encoder.encodeRootObject(object)
        return encoder.makeData()
    }

    private static func decode(_ data: Data) -> PostboxCoding? {
        return PostboxDecoder(buffer: MemoryBuffer(data: data)).decodeRootObject()
    }

    private static func isAllowed(_ attribute: MessageAttribute) -> Bool {
        return attribute is TextEntitiesMessageAttribute || attribute is EditedMessageAttribute
            || attribute is ReplyMessageAttribute || attribute is QuotedReplyMessageAttribute
            || attribute is AuthorSignatureMessageAttribute || attribute is MediaSpoilerMessageAttribute
            || attribute is InlineBotMessageAttribute || attribute is RichTextMessageAttribute
    }

    init(message: Message) {
        self.groupingKey = message.groupingKey
        self.groupStableId = message.groupInfo.map { Int64($0.stableId) }
        let allowed = message.attributes.filter { Self.isAllowed($0) }
        self.attributeData = allowed.map { Self.encode($0) }
        self.peerData = message.peers.map { $0.1 }.sorted { $0.id.toInt64() < $1.id.toInt64() }.map { Self.encode($0) }
        self.authorData = message.author.map { Self.encode($0) }
        if let info = message.forwardInfo {
            self.forward = SoftgramSnapshotMessage.Forward(author: info.author.map { Self.encode($0) }, source: info.source.map { Self.encode($0) }, sourceMessageId: info.sourceMessageId, date: info.date, authorSignature: info.authorSignature, psaType: info.psaType, flags: info.flags.rawValue)
        } else {
            self.forward = nil
        }
        let referencedIds = Set(allowed.flatMap { $0.associatedMediaIds })
        let hasEmbeddedRichMedia = allowed.contains { attribute in
            guard let rich = attribute as? RichTextMessageAttribute else { return false }
            return !rich.instantPage.rawMedia.isEmpty || !(rich.fullInstantPage?.rawMedia.isEmpty ?? true)
        }
        self.missingReferencedMedia = hasEmbeddedRichMedia || referencedIds.contains { id in message.associatedMedia[id]?.id != id }
        self.associatedMediaData = referencedIds.sorted().compactMap { id in
            guard let media = message.associatedMedia[id], media.id == id else { return nil }
            return Self.encode(media)
        }
        let replyIds = Set(allowed.compactMap { ($0 as? ReplyMessageAttribute)?.messageId })
        self.replies = replyIds.sorted().compactMap { id in
            guard id.namespace == Namespaces.Message.Cloud,
                  let target = message.associatedMessages[id], target.id == id,
                  !target.flags.contains(.CopyProtected),
                  SoftgramMessageArchive.allowsContent(attributes: target.attributes, media: target.media),
                  let peer = target.peers[id.peerId], !peer.isCopyProtectionEnabled else { return nil }
            if let user = peer as? TelegramUser, user.restrictionInfo != nil { return nil }
            if let channel = peer as? TelegramChannel, channel.restrictionInfo != nil { return nil }
            guard peer is TelegramUser || peer is TelegramGroup || peer is TelegramChannel else { return nil }
            guard !target.text.isEmpty || !target.media.isEmpty else { return nil }
            let entities = target.text.isEmpty ? nil : target.attributes.first { $0 is TextEntitiesMessageAttribute }.map { Self.encode($0) }
            return Reply(id: id, stableId: Int64(target.stableId), timestamp: target.timestamp,
                         author: target.author.map { Self.encode($0) }, text: target.text.isEmpty ? "[Attachment]" : target.text, textEntities: entities)
        }
    }

    /// Drop embedded media without decoding untrusted archived payloads.
    func withoutAssociatedMedia() -> SoftgramArchiveMessageMetadata {
        return SoftgramArchiveMessageMetadata(copying: self)
    }

    private init(copying value: SoftgramArchiveMessageMetadata) {
        self.groupingKey = value.groupingKey
        self.groupStableId = value.groupStableId
        self.attributeData = value.attributeData
        self.peerData = value.peerData
        self.authorData = value.authorData
        self.forward = value.forward
        self.associatedMediaData = []
        self.missingReferencedMedia = value.missingReferencedMedia
        self.replies = value.replies
    }

    var attributes: [MessageAttribute] {
        return self.attributeData.compactMap { Self.decode($0) as? MessageAttribute }.filter { Self.isAllowed($0) }
    }

    var peers: [PeerId: Peer] {
        var result: [PeerId: Peer] = [:]
        for data in self.peerData {
            if let peer = Self.decode(data) as? Peer { result[peer.id] = peer }
        }
        return result
    }

    var author: Peer? {
        return self.authorData.flatMap { Self.decode($0) as? Peer }
    }

    var forwardInfo: MessageForwardInfo? {
        guard let forward = self.forward else { return nil }
        return MessageForwardInfo(author: forward.author.flatMap { Self.decode($0) as? Peer }, source: forward.source.flatMap { Self.decode($0) as? Peer }, sourceMessageId: forward.sourceMessageId, date: forward.date, authorSignature: forward.authorSignature, psaType: forward.psaType, flags: MessageForwardInfo.Flags(rawValue: forward.flags))
    }

    var associatedMedia: [MediaId: Media] {
        var result: [MediaId: Media] = [:]
        for data in self.associatedMediaData {
            if let media = Self.decode(data) as? Media, let id = media.id { result[id] = media }
        }
        return result
    }

    var associatedMessages: SimpleDictionary<MessageId, Message> {
        var result = SimpleDictionary<MessageId, Message>()
        for reply in self.replies ?? [] {
            guard let stableId = UInt32(exactly: reply.stableId) else { continue }
            let author = reply.author.flatMap { Self.decode($0) as? Peer }
            var peers = SimpleDictionary<PeerId, Peer>()
            if let author { peers[author.id] = author }
            let entities = reply.textEntities.flatMap { Self.decode($0) as? TextEntitiesMessageAttribute }
            result[reply.id] = Message(stableId: stableId, stableVersion: 0, id: reply.id, globallyUniqueId: nil, groupingKey: nil, groupInfo: nil, threadId: nil, timestamp: reply.timestamp, flags: [], tags: [], globalTags: [], localTags: [], customTags: [], forwardInfo: nil, author: author, text: reply.text, attributes: entities.map { [$0] } ?? [], media: [], peers: peers, associatedMessages: SimpleDictionary<MessageId, Message>(), associatedMessageIds: [], associatedMedia: [:], associatedThreadInfo: nil, associatedStories: [:])
        }
        return result
    }
}
