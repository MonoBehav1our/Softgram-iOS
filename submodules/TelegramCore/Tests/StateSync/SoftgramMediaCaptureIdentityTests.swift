import XCTest
import Foundation
import Postbox
@testable import TelegramCore

final class SoftgramMediaCaptureIdentityTests: StateSyncTestCase {
    func testCaptureIdentitySurvivesPersistenceAndClearsAfterCapture() {
        let peerId = StateSyncFixture.userPeerId(793)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peerId, firstName: "Peer")])
        let id = MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: 1)
        self.fixture.storeMessage(peerId: peerId, id: id.id, timestamp: self.baseDate, authorId: peerId, text: "message")
        self.fixture.transaction { transaction -> Void in
            guard let message = transaction.getMessage(id) else {
                XCTFail("Expected stored message")
                return
            }
            let original = SoftgramArchivedMessage(message: message, isMediaIncomplete: true, mediaCaptureId: "attempt")
            let encoded = SoftgramMessageArchive.encodeRecords([original])
            let decoded = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: encoded)
            XCTAssertEqual(decoded.first?.mediaCaptureId, "attempt")
            XCTAssertEqual(decoded.first?.withMediaRecords([], incomplete: false).mediaCaptureId, nil)
            let generation = UUID().uuidString
            let published = original.withMediaRecords([], incomplete: false, mediaStorageGeneration: generation)
            let roundTrip = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: SoftgramMessageArchive.encodeRecords([published]))
            XCTAssertEqual(roundTrip.first?.mediaStorageGeneration, generation)
            XCTAssertNil(decoded.first?.mediaStorageGeneration)
        }
    }

    func testRemovingOldMediaGenerationKeepsNewAndLegacyCopies() throws {
        let peerId = StateSyncFixture.userPeerId(794)
        let id = MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: 2)
        let mediaBox = self.fixture.postbox.mediaBox
        let legacy = mediaBox.basePath + "-shadow/\(peerId.toInt64())_\(id.namespace)_\(id.id)"
        let oldGeneration = UUID().uuidString
        let newGeneration = UUID().uuidString
        let old = legacy + ".gen-" + oldGeneration
        let new = legacy + ".gen-" + newGeneration
        for path in [legacy, old, new] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try Data([1]).write(to: URL(fileURLWithPath: path + "/resource"))
        }
        defer { for path in [legacy, old, new] { try? FileManager.default.removeItem(atPath: path) } }
        SoftgramShadowMedia.remove(messageId: id, generation: oldGeneration, mediaBox: mediaBox)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        XCTAssertEqual(SoftgramShadowMedia.verifiedSize(messageId: id, generation: newGeneration, mediaBox: mediaBox, requireDirectory: true), 1)
        XCTAssertEqual(SoftgramShadowMedia.verifiedSize(messageId: id, mediaBox: mediaBox, requireDirectory: true), 1)
        XCTAssertNil(SoftgramShadowMedia.verifiedSize(messageId: id, generation: "../../invalid", mediaBox: mediaBox, requireDirectory: false))
        SoftgramShadowMedia.remove(messageId: id, generation: nil, mediaBox: mediaBox)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new))
    }

    func testClearReturnsTheGenerationSelectedInTheSameTransaction() {
        let peerId = StateSyncFixture.userPeerId(795)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peerId, firstName: "Peer")])
        let id = MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: 1)
        self.fixture.storeMessage(peerId: peerId, id: id.id, timestamp: self.baseDate, authorId: peerId, text: "message")
        let generation = UUID().uuidString
        self.fixture.transaction { transaction -> Void in
            guard let message = transaction.getMessage(id) else { XCTFail("Expected stored message"); return }
            let record = SoftgramArchivedMessage(message: message).withMediaRecords([], incomplete: false, mediaStorageGeneration: generation)
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId), entry: SoftgramMessageArchive.encodeRecords([record]))
            SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peerId, messages: [record])
            let removed = softgramClearIndexedTextArchive(transaction: transaction, peerId: peerId, before: nil)
            XCTAssertEqual(removed, [SoftgramShadowMediaReference(messageId: id, generation: generation)])
        }
    }
}
