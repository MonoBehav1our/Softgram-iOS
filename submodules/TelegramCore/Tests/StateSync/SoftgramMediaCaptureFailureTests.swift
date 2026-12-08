import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramMediaCaptureFailureTests: StateSyncTestCase {
    private func seedFileMessage(_ number: Int64) throws -> Message {
        let peerId = StateSyncFixture.userPeerId(number)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peerId, firstName: "Peer")])
        let payload = Data("attachment".utf8)
        let resource = LocalFileMediaResource(fileId: number, size: Int64(payload.count))
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: number), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: Int64(payload.count), attributes: [], alternativeRepresentations: [])
        self.fixture.postbox.mediaBox.storeResourceData(resource.id, data: payload, synchronous: true)
        self.fixture.storeMessage(peerId: peerId, id: 1, timestamp: self.baseDate, authorId: peerId, text: "", media: [file])
        return try XCTUnwrap(self.fixture.message(self.messageId(peerId, 1)))
    }

    private func blockShadowRoot() throws {
        // A regular file where the directory belongs makes createDirectory fail reliably.
        try Data("blocked".utf8).write(to: URL(fileURLWithPath: self.fixture.postbox.mediaBox.basePath + "-shadow"))
    }

    func testStagingDirectoryFailureFinishesMatchingCaptureAsIncomplete() throws {
        let message = try self.seedFileMessage(807)
        try self.blockShadowRoot()
        self.fixture.transaction { transaction -> Void in
            softgramArchiveReceivedDeletions(transaction: transaction, ids: [message.id], postbox: self.fixture.postbox)
            let records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(message.id.peerId)))
            XCTAssertNotNil(records.first?.mediaCaptureId, "the failure must finish an actual pending capture")
        }
        self.fixture.eventually {
            self.fixture.transaction { transaction in
                let records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(message.id.peerId)))
                return records.count == 1 && records[0].id == message.id && records[0].mediaCaptureId == nil
                    && records[0].isMediaIncomplete && records[0].mediaStorageGeneration == nil && records[0].mediaRecords.isEmpty
            } ?? false
        }
    }

    func testStagingDirectoryFailureDoesNotFinishReplacementAttempt() throws {
        let message = try self.seedFileMessage(808)
        try self.blockShadowRoot()
        let replacement = SoftgramArchivedMessage(message: message, isMediaIncomplete: true, mediaCaptureId: "replacement")
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(message.id.peerId), entry: SoftgramMessageArchive.encodeRecords([replacement]))
            SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: message.id.peerId, messages: [replacement])
        }
        SoftgramShadowMedia.scheduleCapture(message: message, postbox: self.fixture.postbox, attemptId: "superseded")
        // The data-queue barrier ensures the failed task has enqueued its finalizer before
        // this following Postbox transaction checks that the replacement is still unchanged.
        self.fixture.postbox.mediaBox.dataQueue.sync {}
        self.fixture.transaction { transaction -> Void in
            let records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(message.id.peerId)))
            XCTAssertEqual(records, [replacement])
        }
    }

    func testStagingDirectoryFailureDoesNotRecreateRemovedArchive() throws {
        let message = try self.seedFileMessage(809)
        try self.blockShadowRoot()
        SoftgramShadowMedia.scheduleCapture(message: message, postbox: self.fixture.postbox, attemptId: "removed")
        self.fixture.postbox.mediaBox.dataQueue.sync {}
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(message.id.peerId)))
            XCTAssertTrue(SoftgramArchiveIndex.entries(transaction: transaction, peerId: message.id.peerId).isEmpty)
        }
    }
}
