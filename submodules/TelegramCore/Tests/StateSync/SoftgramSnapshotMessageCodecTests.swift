import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramSnapshotMessageCodecTests: StateSyncTestCase {
    func testTextAndSupportedAttributesRoundTrip() {
        let peer = StateSyncFixture.userPeerId(795)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        self.fixture.storeMessage(peerId: peer, id: 1, timestamp: self.baseDate, authorId: peer, text: "hello")
        self.fixture.transaction { transaction -> Void in
            guard let source = transaction.getMessage(id) else { XCTFail("missing fixture message"); return }
            let edited = EditedMessageAttribute(date: self.baseDate + 3, isHidden: false)
            let entities = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 5, type: .Bold)])
            let message = source.withUpdatedAttributes([edited, entities])
            guard let captured = SoftgramSnapshotMessage.capture(message) else { XCTFail("supported message rejected"); return }
            XCTAssertEqual(captured.id, id)
            XCTAssertEqual(captured.text, "hello")
            XCTAssertEqual(captured.attributes.count, 2)
            XCTAssertNotNil(captured.author)
            XCTAssertEqual(CodableEntry(captured)?.get(SoftgramSnapshotMessage.self), captured)
            guard let restoredMessage = captured.restore() else { XCTFail("snapshot could not restore"); return }
            XCTAssertEqual(restoredMessage.id, message.id)
            XCTAssertEqual(restoredMessage.stableId, message.stableId)
            XCTAssertEqual(restoredMessage.text, message.text)
            XCTAssertEqual(restoredMessage.author?.id, message.author?.id)
            XCTAssertEqual(restoredMessage.peers.count, message.peers.count)
            XCTAssertEqual((restoredMessage.attributes.last as? TextEntitiesMessageAttribute)?.entities, entities.entities)
            let mention = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 5, type: .TextMention(peerId: peer))])
            let mentioned = source.withUpdatedAttributes([mention])
            guard let restoredMention = SoftgramSnapshotMessage.capture(mentioned)?.restore() else { XCTFail("known mention was not restored"); return }
            XCTAssertEqual((restoredMention.attributes.first as? TextEntitiesMessageAttribute)?.entities, mention.entities)
            XCTAssertNotNil(restoredMention.peers[peer])
            let forward = MessageForwardInfo(author: source.author, source: source.author, sourceMessageId: id, date: self.baseDate - 10, authorSignature: "author", psaType: nil, flags: [.isImported])
            guard let restoredForward = SoftgramSnapshotMessage.capture(source.withUpdatedForwardInfo(forward))?.restore() else { XCTFail("forward was not restored"); return }
            XCTAssertEqual(restoredForward.forwardInfo, forward)
            let restored = captured.attributes.compactMap { PostboxDecoder(buffer: MemoryBuffer(data: $0)).decodeRootObject() as? MessageAttribute }
            XCTAssertEqual((restored.first as? EditedMessageAttribute)?.date, self.baseDate + 3)
            XCTAssertEqual((restored.last as? TextEntitiesMessageAttribute)?.entities, entities.entities)
        }
    }

    func testUnsupportedAttributeAndReferencesAreRejected() {
        let peer = StateSyncFixture.userPeerId(796)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        self.fixture.storeMessage(peerId: peer, id: 1, timestamp: self.baseDate, authorId: peer, text: "hello")
        self.fixture.transaction { transaction -> Void in
            guard let message = transaction.getMessage(id) else { XCTFail("missing fixture message"); return }
            XCTAssertNil(SoftgramSnapshotMessage.capture(message.withUpdatedAttributes([AutoremoveTimeoutMessageAttribute(timeout: 10, countdownBeginTime: nil)])))
            let mention = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 5, type: .TextMention(peerId: StateSyncFixture.userPeerId(798)))])
            XCTAssertNil(SoftgramSnapshotMessage.capture(message.withUpdatedAttributes([mention])))
        }
    }

    func testInvalidStoredNumericFieldsCannotRestore() {
        let peer = StateSyncFixture.userPeerId(797)
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        let bad = SoftgramSnapshotMessage(id: id, stableId: -1, stableVersion: 0, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: 0, tags: 0, globalTags: 0, localTags: 0, author: nil, forward: nil, peers: [], text: "bad", attributes: [])
        XCTAssertNil(bad.restore())
    }
}
