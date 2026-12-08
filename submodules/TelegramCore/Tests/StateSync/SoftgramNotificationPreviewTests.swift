import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramNotificationPreviewTests: StateSyncTestCase {
    func testConfirmedDeletionKeepsNotificationPreviewProvenance() throws {
        let peerId = StateSyncFixture.userPeerId(812)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peerId, firstName: "Peer")])
        let id = self.messageId(peerId, 1)
        self.fixture.transaction { transaction -> Void in
            _internal_softgramRememberNotifiedMessage(transaction: transaction, id: id, threadId: nil, text: "short preview")
            let deleted = deleteStoredMessagesAsReceivedDeletion(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, ids: [id], postbox: self.fixture.postbox)
            XCTAssertEqual(deleted, [id])
        }
        let saved = try XCTUnwrap(self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId))).first
        } ?? nil)
        XCTAssertEqual(saved.text, "short preview")
        XCTAssertTrue(saved.isNotificationPreview)
        XCTAssertNil(self.fixture.message(id))
    }

    func testConfirmedDeletionPrefersFullStoredMessageOverNotificationPreview() throws {
        let peerId = StateSyncFixture.userPeerId(813)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peerId, firstName: "Peer")])
        let id = self.messageId(peerId, 1)
        self.fixture.transaction { transaction -> Void in
            _internal_softgramRememberNotifiedMessage(transaction: transaction, id: id, threadId: nil, text: "short preview")
        }
        self.fixture.storeMessage(peerId: peerId, id: id.id, timestamp: self.baseDate, authorId: peerId, text: "the complete message delivered after its push")
        let original = try XCTUnwrap(self.fixture.message(id))
        self.fixture.transaction { transaction -> Void in
            let deleted = deleteStoredMessagesAsReceivedDeletion(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, ids: [id], postbox: self.fixture.postbox)
            XCTAssertEqual(deleted, [id])
        }
        let saved = try XCTUnwrap(self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId))).first
        } ?? nil)
        XCTAssertEqual(saved.text, original.text)
        XCTAssertEqual(saved.stableId, original.stableId)
        XCTAssertEqual(saved.timestamp, original.timestamp)
        XCTAssertFalse(saved.isNotificationPreview)
        XCTAssertNil(self.fixture.message(id))
    }
}
