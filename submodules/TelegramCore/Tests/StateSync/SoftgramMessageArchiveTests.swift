import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramMessageArchiveTests: StateSyncTestCase {
    private func seedPeer(_ number: Int64) -> PeerId {
        let peerId = StateSyncFixture.userPeerId(number)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peerId, firstName: "Peer")])
        return peerId
    }

    private func message(_ id: MessageId, text: String, editDate: Int32? = nil, flags: StoreMessageFlags = [.Incoming], attributes: [MessageAttribute] = []) -> StoreMessage {
        let editAttributes: [MessageAttribute] = editDate.map { [EditedMessageAttribute(date: $0, isHidden: false)] } ?? []
        return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: flags, tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: id.peerId, text: text, attributes: attributes + editAttributes, media: [])
    }

    func testReadsRecordsWrittenByPreviousBuild() throws {
        let revisions = [
            SoftgramMessageRevision(text: "first", timestamp: self.baseDate),
            SoftgramMessageRevision(text: "second", timestamp: self.baseDate + 3)
        ]
        let entry = try XCTUnwrap(CodableEntry(revisions))
        XCTAssertEqual(SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: entry), revisions)
    }

    func testNotificationSnapshotIsArchivedWhenDeletionArrivesBeforeMessage() {
        let peerId = self.seedPeer(702)
        let id = self.messageId(peerId, 42)
        self.fixture.transaction { transaction -> Void in
            _internal_softgramRememberNotifiedMessage(transaction: transaction, id: id, threadId: nil, text: "notification preview")
            _internal_softgramArchiveNotifiedDeletions(transaction: transaction, ids: [id])
            _internal_deleteMessages(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, ids: [id], deleteMedia: true)
        }
        let archived = self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
        }
        XCTAssertEqual(archived?.map(\.text), ["notification preview"])
        XCTAssertNil(self.fixture.message(id))
    }

    func testConfirmedDeletionPreservesTextOutsideCloudHistoryAndSkipsProtectedOrExpiringMessages() throws {
        let peerId = self.seedPeer(700)
        let ordinary = self.messageId(peerId, 20)
        let protected = self.messageId(peerId, 21)
        let expiring = self.messageId(peerId, 22)
        let outgoing = self.messageId(peerId, 23)
        let mediaBox = self.fixture.postbox.mediaBox
        let messages = [
            self.message(ordinary, text: "retained"),
            self.message(protected, text: "protected", flags: [.Incoming, .CopyProtected]),
            self.message(expiring, text: "expiring", attributes: [AutoclearTimeoutMessageAttribute(timeout: 10, countdownBeginTime: nil)]),
            self.message(outgoing, text: "outgoing", flags: [])
        ]
        let ids = [ordinary, protected, expiring, outgoing]
        let previous = try XCTUnwrap(self.fixture.transaction { transaction -> Message? in
            let _ = transaction.addMessages(messages, location: .Random)
            return transaction.getMessage(ordinary)
        } ?? nil)

        self.fixture.transaction { transaction -> Void in
            let _ = deleteStoredMessagesAsReceivedDeletion(transaction: transaction, mediaBox: mediaBox, ids: ids)
            let _ = deleteStoredMessagesAsReceivedDeletion(transaction: transaction, mediaBox: mediaBox, ids: ids)
        }

        let archived = self.fixture.transaction { transaction in
            return SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
        }
        XCTAssertEqual(archived, [SoftgramArchivedMessage(message: previous)])
        for id in ids {
            XCTAssertNil(self.fixture.message(id))
        }
    }

    func testEditsPreserveChronologicalPreviousTextsWithoutCapturingStaleAnswers() throws {
        let peerId = self.seedPeer(701)
        let id = self.messageId(peerId, 50)
        let first = self.message(id, text: "first")
        let second = self.message(id, text: "second", editDate: self.baseDate + 3)
        let stale = self.message(id, text: "stale", editDate: self.baseDate + 2)
        let third = self.message(id, text: "third", editDate: self.baseDate + 4)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([first], location: .Random)
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: second)
                return .update(second)
            }
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: stale)
                return .skip
            }
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: third)
                return .update(third)
            }
        }

        let revisions = self.fixture.transaction { transaction in
            return SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
        }
        XCTAssertEqual(revisions?.map(\.text), ["first", "second"])
        XCTAssertEqual(revisions?.map(\.timestamp), [self.baseDate, self.baseDate + 3])
        XCTAssertEqual(self.fixture.message(id)?.text, "third")
    }
}
