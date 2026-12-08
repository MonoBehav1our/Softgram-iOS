import Foundation
import Postbox

/// A deliberately narrow full-fidelity representation for ordinary text messages. Unsupported
/// content is rejected, not silently truncated. This encodes metadata only; history coverage,
/// disk durability and any media resources must be checked separately before remote deletion.
struct SoftgramSnapshotMessage: Codable, Equatable {
    struct Forward: Codable, Equatable {
        let author: Data?
        let source: Data?
        let sourceMessageId: MessageId?
        let date: Int32
        let authorSignature: String?
        let psaType: String?
        let flags: Int32
    }
    let id: MessageId
    let stableId: Int64
    let stableVersion: Int64
    let globallyUniqueId: Int64?
    let groupingKey: Int64?
    let threadId: Int64?
    let timestamp: Int32
    let flags: Int64
    let tags: Int64
    let globalTags: Int64
    let localTags: Int64
    let author: Data?
    let forward: Forward?
    let peers: [Data]
    let text: String
    let attributes: [Data]

    private static func encodedObject(_ object: PostboxCoding) -> Data? {
        let encoder = PostboxEncoder()
        encoder.encodeRootObject(object)
        let data = encoder.makeData()
        guard let decoded = PostboxDecoder(buffer: MemoryBuffer(data: data)).decodeRootObject(),
              type(of: decoded) == type(of: object) else { return nil }
        let check = PostboxEncoder()
        check.encodeRootObject(decoded)
        guard data == check.makeData() else { return nil }
        return data
    }

    /// Only attributes that can be reconstructed without additional associated objects are
    /// admitted. Add new types only with explicit tests of all their dependencies and payloads.
    static func capture(_ message: Message) -> SoftgramSnapshotMessage? {
        guard message.id.namespace == Namespaces.Message.Cloud,
              message.media.isEmpty,
              message.groupInfo == nil,
              message.customTags.isEmpty,
              message.associatedMessages.isEmpty,
              message.associatedMessageIds.isEmpty,
              message.associatedMedia.isEmpty,
              message.associatedThreadInfo == nil,
              message.associatedStories.isEmpty,
              MessageFlags(StoreMessageFlags(message.flags)) == message.flags else { return nil }
        var attributes: [Data] = []
        for attribute in message.attributes {
            guard (attribute is EditedMessageAttribute || attribute is TextEntitiesMessageAttribute),
                  attribute.associatedPeerIds.allSatisfy({ message.peers[$0] != nil }),
                  attribute.associatedMessageIds.isEmpty,
                  attribute.associatedMediaIds.isEmpty,
                  attribute.associatedStoryIds.isEmpty,
                  let data = encodedObject(attribute) else { return nil }
            attributes.append(data)
        }
        let author: Data?
        if let peer = message.author {
            guard let data = encodedObject(peer) else { return nil }
            author = data
        } else {
            author = nil
        }
        let forward: Forward?
        if let info = message.forwardInfo {
            let forwardAuthor: Data?
            if let peer = info.author {
                guard let data = encodedObject(peer) else { return nil }
                forwardAuthor = data
            } else {
                forwardAuthor = nil
            }
            let source: Data?
            if let peer = info.source {
                guard let data = encodedObject(peer) else { return nil }
                source = data
            } else {
                source = nil
            }
            forward = Forward(author: forwardAuthor, source: source, sourceMessageId: info.sourceMessageId, date: info.date, authorSignature: info.authorSignature, psaType: info.psaType, flags: info.flags.rawValue)
        } else {
            forward = nil
        }
        var peers: [Data] = []
        for (peerId, peer) in message.peers {
            guard peer.id == peerId, let data = encodedObject(peer) else { return nil }
            peers.append(data)
        }
        let snapshot = SoftgramSnapshotMessage(id: message.id, stableId: Int64(message.stableId), stableVersion: Int64(message.stableVersion), globallyUniqueId: message.globallyUniqueId, groupingKey: message.groupingKey, threadId: message.threadId, timestamp: message.timestamp, flags: Int64(message.flags.rawValue), tags: Int64(message.tags.rawValue), globalTags: Int64(message.globalTags.rawValue), localTags: Int64(message.localTags.rawValue), author: author, forward: forward, peers: peers, text: message.text, attributes: attributes)
        // A successful construction is not enough: verify the outer persisted encoding as well.
        guard CodableEntry(snapshot)?.get(SoftgramSnapshotMessage.self) == snapshot,
              snapshot.restore() != nil else { return nil }
        return snapshot
    }

    /// Decode all parts or reject the record. A partially reconstructed message must never
    /// be mistaken for a full-fidelity copy before a destructive server operation.
    func restore() -> Message? {
        guard let stableId = UInt32(exactly: self.stableId),
              let stableVersion = UInt32(exactly: self.stableVersion),
              let flags = UInt32(exactly: self.flags),
              let tags = UInt32(exactly: self.tags),
              let globalTags = UInt32(exactly: self.globalTags),
              let localTags = UInt32(exactly: self.localTags) else { return nil }
        let author: Peer?
        if let data = self.author {
            guard let decoded = PostboxDecoder(buffer: MemoryBuffer(data: data)).decodeRootObject() as? Peer else { return nil }
            author = decoded
        } else {
            author = nil
        }
        let forwardInfo: MessageForwardInfo?
        if let forward = self.forward {
            let forwardAuthor: Peer?
            if let data = forward.author {
                guard let peer = PostboxDecoder(buffer: MemoryBuffer(data: data)).decodeRootObject() as? Peer else { return nil }
                forwardAuthor = peer
            } else {
                forwardAuthor = nil
            }
            let source: Peer?
            if let data = forward.source {
                guard let peer = PostboxDecoder(buffer: MemoryBuffer(data: data)).decodeRootObject() as? Peer else { return nil }
                source = peer
            } else {
                source = nil
            }
            forwardInfo = MessageForwardInfo(author: forwardAuthor, source: source, sourceMessageId: forward.sourceMessageId, date: forward.date, authorSignature: forward.authorSignature, psaType: forward.psaType, flags: MessageForwardInfo.Flags(rawValue: forward.flags))
        } else {
            forwardInfo = nil
        }
        var decodedPeers = SimpleDictionary<PeerId, Peer>()
        for data in self.peers {
            guard let peer = PostboxDecoder(buffer: MemoryBuffer(data: data)).decodeRootObject() as? Peer,
                  decodedPeers[peer.id] == nil else { return nil }
            decodedPeers[peer.id] = peer
        }
        var decodedAttributes: [MessageAttribute] = []
        for data in self.attributes {
            guard let attribute = PostboxDecoder(buffer: MemoryBuffer(data: data)).decodeRootObject() as? MessageAttribute,
                  (attribute is EditedMessageAttribute || attribute is TextEntitiesMessageAttribute),
                  attribute.associatedPeerIds.allSatisfy({ decodedPeers[$0] != nil }),
                  attribute.associatedMessageIds.isEmpty,
                  attribute.associatedMediaIds.isEmpty,
                  attribute.associatedStoryIds.isEmpty else { return nil }
            decodedAttributes.append(attribute)
        }
        return Message(stableId: stableId, stableVersion: stableVersion, id: self.id, globallyUniqueId: self.globallyUniqueId, groupingKey: self.groupingKey, groupInfo: nil, threadId: self.threadId, timestamp: self.timestamp, flags: MessageFlags(rawValue: flags), tags: MessageTags(rawValue: tags), globalTags: GlobalMessageTags(rawValue: globalTags), localTags: LocalMessageTags(rawValue: localTags), customTags: [], forwardInfo: forwardInfo, author: author, text: self.text, attributes: decodedAttributes, media: [], peers: decodedPeers, associatedMessages: SimpleDictionary<MessageId, Message>(), associatedMessageIds: [], associatedMedia: [:], associatedThreadInfo: nil, associatedStories: [:])
    }
}
