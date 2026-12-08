import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramDeletedChatSnapshotsTests: StateSyncTestCase {
    private struct LegacySnapshot: Codable {
        let id: String
        let peerId: PeerId
        let createdAt: Int32
        let messages: [SoftgramArchivedMessage]
    }

    func testSnapshotWithoutFullFidelityFieldRemainsReadable() {
        let peer = StateSyncFixture.userPeerId(792)
        let previous = LegacySnapshot(id: "old", peerId: peer, createdAt: self.baseDate, messages: [])
        guard let decoded = CodableEntry(previous)?.get(SoftgramDeletedChatSnapshot.self) else {
            XCTFail("legacy snapshot was not decoded")
            return
        }
        XCTAssertEqual(decoded.id, previous.id)
        XCTAssertNil(decoded.fullFidelityMessages)
    }

    func testPlainSnapshotStoreRejectsSecretChat() {
        let secret = PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(787))
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(SoftgramDeletedChatSnapshots.save(transaction: transaction, peerId: secret, createdAt: self.baseDate, messages: []))
            XCTAssertNil(SoftgramDeletedChatSnapshots.saveLocalCloudTextHistory(transaction: transaction, peerId: secret, createdAt: self.baseDate))
            XCTAssertNil(SoftgramDeletedChatSnapshots.saveCurrentTextMessages(transaction: transaction, peerId: secret, createdAt: self.baseDate, ids: []))
            XCTAssertTrue(SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: secret).isEmpty)
        }
    }

    func testCurrentTextCaptureIsAtomicAndRestorable() {
        let peer = StateSyncFixture.userPeerId(793)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        let first = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        let missing = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 2)
        self.fixture.storeMessage(peerId: peer, id: 1, timestamp: self.baseDate, authorId: peer, text: "hello")
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(SoftgramDeletedChatSnapshots.saveCurrentTextMessages(transaction: transaction, peerId: peer, createdAt: self.baseDate, ids: [first, missing]))
            XCTAssertTrue(SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).isEmpty)
            XCTAssertNil(SoftgramDeletedChatSnapshots.saveCurrentTextMessages(transaction: transaction, peerId: peer, createdAt: self.baseDate, ids: [first, first]))
            XCTAssertNotNil(SoftgramDeletedChatSnapshots.saveCurrentTextMessages(transaction: transaction, peerId: peer, createdAt: self.baseDate, ids: [first]))
            let snapshot = SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).first
            XCTAssertEqual(snapshot?.fullFidelityMessages?.first?.restore()?.text, "hello")
            XCTAssertEqual(snapshot?.fullFidelityMessages?.first?.restore()?.id, first)
            guard let snapshot else { XCTFail("snapshot missing"); return }
            XCTAssertTrue(SoftgramDeletedChatSnapshots.capturedTextStillMatches(transaction: transaction, snapshot: snapshot))
            let edited = StoreMessage(id: first, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "changed", attributes: [], media: [])
            transaction.updateMessage(first) { _ in .update(edited) }
            XCTAssertFalse(SoftgramDeletedChatSnapshots.capturedTextStillMatches(transaction: transaction, snapshot: snapshot))
            _internal_deleteMessages(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, ids: [first], deleteMedia: false)
            XCTAssertFalse(SoftgramDeletedChatSnapshots.capturedTextStillMatches(transaction: transaction, snapshot: snapshot))
        }
    }

    func testLocalHistoryRevalidationRejectsHolesAndNewMessages() {
        let peer = StateSyncFixture.userPeerId(791)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        self.fixture.storeMessage(peerId: peer, id: 1, timestamp: self.baseDate, authorId: peer, text: "first")
        self.fixture.removeAllHoles(peerId: peer)
        let first = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        self.fixture.transaction { transaction -> Void in
            guard SoftgramDeletedChatSnapshots.saveCurrentTextMessages(transaction: transaction, peerId: peer, createdAt: self.baseDate, ids: [first]) != nil,
                  let snapshot = SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).first else {
                XCTFail("snapshot missing"); return
            }
            XCTAssertTrue(SoftgramDeletedChatSnapshots.capturedLocalCloudHistoryStillMatches(transaction: transaction, snapshot: snapshot))
            transaction.addHole(peerId: peer, threadId: nil, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 2 ... 3)
            XCTAssertFalse(SoftgramDeletedChatSnapshots.capturedLocalCloudHistoryStillMatches(transaction: transaction, snapshot: snapshot))
            transaction.removeHole(peerId: peer, threadId: nil, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 2 ... 3)
            let second = StoreMessage(id: MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 2), customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate + 1, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "second", attributes: [], media: [])
            let _ = transaction.addMessages([second], location: .Random)
            XCTAssertFalse(SoftgramDeletedChatSnapshots.capturedLocalCloudHistoryStillMatches(transaction: transaction, snapshot: snapshot))
        }
    }

    func testLocalHistoryCaptureRejectsKnownHoles() {
        let peer = StateSyncFixture.userPeerId(790)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        self.fixture.storeMessage(peerId: peer, id: 1, timestamp: self.baseDate, authorId: peer, text: "first")
        self.fixture.removeAllHoles(peerId: peer)
        self.fixture.transaction { transaction -> Void in
            transaction.addHole(peerId: peer, threadId: nil, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 2 ... 3)
            XCTAssertNil(SoftgramDeletedChatSnapshots.saveLocalCloudTextHistory(transaction: transaction, peerId: peer, createdAt: self.baseDate))
            XCTAssertTrue(SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).isEmpty)
            transaction.removeHole(peerId: peer, threadId: nil, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 2 ... 3)
            XCTAssertNotNil(SoftgramDeletedChatSnapshots.saveLocalCloudTextHistory(transaction: transaction, peerId: peer, createdAt: self.baseDate))
            guard let snapshot = SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).first else { XCTFail("snapshot missing"); return }
            XCTAssertTrue(SoftgramDeletedChatSnapshots.capturedLocalCloudHistoryStillMatches(transaction: transaction, snapshot: snapshot))
        }
    }

    func testLocalHistoryCaptureRejectsUnsupportedMessageWithoutPartialSnapshot() {
        let peer = StateSyncFixture.userPeerId(789)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        self.fixture.removeAllHoles(peerId: peer)
        self.fixture.transaction { transaction -> Void in
            let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
            let message = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "expires", attributes: [AutoremoveTimeoutMessageAttribute(timeout: 10, countdownBeginTime: nil)], media: [])
            let _ = transaction.addMessages([message], location: .Random)
            XCTAssertNil(SoftgramDeletedChatSnapshots.saveLocalCloudTextHistory(transaction: transaction, peerId: peer, createdAt: self.baseDate))
            XCTAssertTrue(SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).isEmpty)
        }
    }

    func testLocalHistoryCaptureRejectsHoleInKnownThread() {
        let peer = StateSyncFixture.userPeerId(788)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Sender")])
        self.fixture.removeAllHoles(peerId: peer)
        self.fixture.transaction { transaction -> Void in
            let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
            let message = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: 7, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "thread", attributes: [], media: [])
            let _ = transaction.addMessages([message], location: .Random)
            guard SoftgramDeletedChatSnapshots.saveCurrentTextMessages(transaction: transaction, peerId: peer, createdAt: self.baseDate, ids: [id]) != nil,
                  let snapshot = SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).first else {
                XCTFail("thread text fixture was not supported"); return
            }
            transaction.addHole(peerId: peer, threadId: 7, namespace: Namespaces.Message.Cloud, space: .everywhere, range: 2 ... 3)
            XCTAssertNil(SoftgramDeletedChatSnapshots.saveLocalCloudTextHistory(transaction: transaction, peerId: peer, createdAt: self.baseDate))
            XCTAssertFalse(SoftgramDeletedChatSnapshots.capturedLocalCloudHistoryStillMatches(transaction: transaction, snapshot: snapshot))
            XCTAssertEqual(SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).count, 1)
        }
    }
    func testSavedGenerationsAreSeparateAndCanBeRemovedIndependently() {
        let peer = StateSyncFixture.userPeerId(793)
        let otherPeer = StateSyncFixture.userPeerId(794)
        let first = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        let later = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 2)
        func record(_ id: MessageId, _ text: String) -> SoftgramArchivedMessage {
            return SoftgramArchivedMessage(id: id, stableId: UInt32(id.id), timestamp: self.baseDate, threadId: nil, authorId: id.peerId, text: text, isIncoming: true, isNotificationPreview: false)
        }
        var firstSnapshot: String?
        var secondSnapshot: String?
        self.fixture.transaction { transaction -> Void in
            firstSnapshot = SoftgramDeletedChatSnapshots.save(transaction: transaction, peerId: peer, createdAt: self.baseDate, messages: [record(first, "first")])
            secondSnapshot = SoftgramDeletedChatSnapshots.save(transaction: transaction, peerId: peer, createdAt: self.baseDate + 1, messages: [record(later, "later")])
            XCTAssertNotNil(SoftgramDeletedChatSnapshots.save(transaction: transaction, peerId: otherPeer, createdAt: self.baseDate, messages: [record(MessageId(peerId: otherPeer, namespace: Namespaces.Message.Cloud, id: 1), "other")]))
            XCTAssertNil(SoftgramDeletedChatSnapshots.save(transaction: transaction, peerId: peer, createdAt: self.baseDate, messages: [record(first, "first"), record(first, "first")]))
            XCTAssertNil(SoftgramDeletedChatSnapshots.save(transaction: transaction, peerId: otherPeer, createdAt: self.baseDate, messages: [record(first, "first")]))
        }
        XCTAssertNotNil(firstSnapshot)
        XCTAssertNotNil(secondSnapshot)
        XCTAssertNotEqual(firstSnapshot, secondSnapshot)
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).map { $0.messages.map(\.id) }, [[first], [later]])
            SoftgramDeletedChatSnapshots.remove(transaction: transaction, id: firstSnapshot!)
        }
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: peer).map(\.id), [secondSnapshot!])
            XCTAssertEqual(SoftgramDeletedChatSnapshots.snapshots(transaction: transaction, peerId: otherPeer).count, 1)
        }
    }
}
