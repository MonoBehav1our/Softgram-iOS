import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveMessageMetadataTests: StateSyncTestCase {
    func testEmbeddedRichPageMediaIsMarkedIncomplete() {
        let peer = StateSyncFixture.userPeerId(817)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        self.fixture.storeMessage(peerId: peer, id: 1, timestamp: self.baseDate, authorId: peer, text: "rich")
        self.fixture.transaction { transaction -> Void in
            guard let source = transaction.getMessage(id) else { XCTFail("missing fixture message"); return }
            let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 817), partialReference: nil, resource: LocalFileMediaResource(fileId: 817, size: 10), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: 10, attributes: [], alternativeRepresentations: [])
            let page = InstantPage(blocks: [], rawMedia: [file.fileId: file], isComplete: true, rtl: false, url: "https://example.com", views: nil)
            let rich = RichTextMessageAttribute(instantPage: page, fullInstantPage: nil)
            XCTAssertTrue(SoftgramArchiveMessageMetadata(message: source.withUpdatedAttributes([rich])).isMediaIncomplete)
        }
    }

    func testReplyTargetRoundTripsAndProtectedTargetIsExcluded() {
        let peer = StateSyncFixture.userPeerId(816)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        let sourceId = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        let targetId = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 2)
        self.fixture.storeMessage(peerId: peer, id: 1, timestamp: self.baseDate, authorId: peer, text: "reply")
        self.fixture.storeMessage(peerId: peer, id: 2, timestamp: self.baseDate - 1, authorId: peer, text: "original")
        self.fixture.transaction { transaction -> Void in
            guard let source = transaction.getMessage(sourceId), let target = transaction.getMessage(targetId) else { XCTFail("missing fixture messages"); return }
            let entities = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 3, type: .Bold)])
            func message(target: Message) -> Message {
                var associated = SimpleDictionary<MessageId, Message>()
                associated[targetId] = target
                let reply = ReplyMessageAttribute(messageId: targetId, threadMessageId: nil, quote: nil, isQuote: false, innerSubject: nil)
                return Message(stableId: source.stableId, stableVersion: source.stableVersion, id: source.id, globallyUniqueId: nil, groupingKey: nil, groupInfo: nil, threadId: nil, timestamp: source.timestamp, flags: source.flags, tags: [], globalTags: [], localTags: [], customTags: [], forwardInfo: nil, author: source.author, text: source.text, attributes: [reply], media: [], peers: source.peers, associatedMessages: associated, associatedMessageIds: [targetId], associatedMedia: [:], associatedThreadInfo: nil, associatedStories: [:])
            }
            let formatted = target.withUpdatedAttributes([entities])
            guard let decoded = CodableEntry(SoftgramArchiveMessageMetadata(message: message(target: formatted)))?.get(SoftgramArchiveMessageMetadata.self),
                  let restored = decoded.associatedMessages[targetId] else { XCTFail("reply target did not round-trip"); return }
            XCTAssertEqual(restored.text, "original")
            XCTAssertEqual(restored.id, targetId)
            XCTAssertEqual(restored.stableId, target.stableId)
            XCTAssertEqual(restored.author?.id, peer)
            XCTAssertEqual((restored.attributes.first as? TextEntitiesMessageAttribute)?.entities, entities.entities)
            XCTAssertTrue(restored.media.isEmpty)
            let protected = target.withUpdatedFlags(target.flags.union(.CopyProtected))
            XCTAssertNil(SoftgramArchiveMessageMetadata(message: message(target: protected)).associatedMessages[targetId])
        }
    }

    func testPresentationMetadataRoundTripsAndExcludesOutgoingState() {
        let peer = StateSyncFixture.userPeerId(815)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        self.fixture.storeMessage(peerId: peer, id: 1, timestamp: self.baseDate, authorId: peer, text: "hello")
        self.fixture.transaction { transaction -> Void in
            guard let source = transaction.getMessage(id) else { XCTFail("missing fixture message"); return }
            let entities = TextEntitiesMessageAttribute(entities: [
                MessageTextEntity(range: 0 ..< 1, type: .Bold),
                MessageTextEntity(range: 1 ..< 2, type: .TextMention(peerId: peer)),
                MessageTextEntity(range: 2 ..< 3, type: .CustomEmoji(stickerPack: nil, fileId: 99))
            ])
            let emoji = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 99), partialReference: nil, resource: LocalFileMediaResource(fileId: 99, size: 10), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/x-tgsticker", size: 10, attributes: [], alternativeRepresentations: [])
            let unrelated = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 100), partialReference: nil, resource: LocalFileMediaResource(fileId: 100, size: 10), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: 10, attributes: [], alternativeRepresentations: [])
            let forward = MessageForwardInfo(author: source.author, source: source.author, sourceMessageId: id, date: self.baseDate - 10, authorSignature: "author", psaType: nil, flags: [.isImported])
            let message = Message(stableId: source.stableId, stableVersion: source.stableVersion, id: source.id, globallyUniqueId: nil, groupingKey: 123, groupInfo: MessageGroupInfo(stableId: 456), threadId: source.threadId, timestamp: source.timestamp, flags: source.flags, tags: [], globalTags: [], localTags: [], customTags: [], forwardInfo: forward, author: source.author, text: source.text, attributes: [entities, EditedMessageAttribute(date: self.baseDate + 3, isHidden: false), MediaSpoilerMessageAttribute(), OutgoingScheduleInfoMessageAttribute(scheduleTime: self.baseDate, repeatPeriod: nil)], media: [], peers: source.peers, associatedMessages: SimpleDictionary<MessageId, Message>(), associatedMessageIds: [], associatedMedia: [emoji.id!: emoji, unrelated.id!: unrelated], associatedThreadInfo: nil, associatedStories: [:])
            let metadata = SoftgramArchiveMessageMetadata(message: message)
            guard let restored = CodableEntry(metadata)?.get(SoftgramArchiveMessageMetadata.self) else { XCTFail("metadata could not be decoded"); return }
            XCTAssertEqual(restored, metadata)
            XCTAssertEqual(restored.groupingKey, 123)
            XCTAssertEqual(restored.groupStableId, 456)
            XCTAssertEqual(restored.author?.id, peer)
            XCTAssertNotNil(restored.peers[peer])
            XCTAssertEqual(restored.forwardInfo, forward)
            XCTAssertEqual((restored.attributes.first as? TextEntitiesMessageAttribute)?.entities, entities.entities)
            XCTAssertTrue(restored.attributes.contains { $0 is MediaSpoilerMessageAttribute })
            XCTAssertTrue(restored.attributes.contains { $0 is EditedMessageAttribute })
            XCTAssertFalse(restored.attributes.contains { $0 is OutgoingScheduleInfoMessageAttribute })
            XCTAssertNotNil(restored.associatedMedia[emoji.id!])
            XCTAssertNil(restored.associatedMedia[unrelated.id!])
        }
    }
}
