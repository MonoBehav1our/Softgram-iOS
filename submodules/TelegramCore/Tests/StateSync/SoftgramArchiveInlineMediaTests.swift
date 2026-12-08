import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveInlineMediaTests: StateSyncTestCase {
    private func seedMessage(peer: PeerId, id: MessageId, fileId: Int64, file: TelegramMediaFile?) {
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Peer")])
        let entity = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 1, type: .CustomEmoji(stickerPack: nil, fileId: fileId))])
        self.fixture.transaction { transaction -> Void in
            if let file { transaction.storeMediaIfNotPresent(media: file) }
            let message = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "x", attributes: [entity], media: [])
            let _ = transaction.addMessages([message], location: .Random)
            if file != nil { XCTAssertNotNil(transaction.getMessage(id)?.associatedMedia[MediaId(namespace: Namespaces.Media.CloudFile, id: fileId)]) }
            softgramArchiveReceivedDeletions(transaction: transaction, ids: [id], postbox: self.fixture.postbox)
        }
    }

    private func archived(_ peer: PeerId) -> SoftgramArchivedMessage? {
        return self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer))).first
        } ?? nil
    }

    func testInlineEmojiCaptureRestoresAndRepeatDeletionPreservesGeneration() throws {
        let peer = StateSyncFixture.userPeerId(911)
        let id = self.messageId(peer, 1)
        let bytes = Data("custom emoji".utf8)
        let resource = LocalFileMediaResource(fileId: 911, size: Int64(bytes.count))
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 911), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/x-tgsticker", size: Int64(bytes.count), attributes: [], alternativeRepresentations: [])
        let mediaBox = self.fixture.postbox.mediaBox
        mediaBox.storeResourceData(resource.id, data: bytes, synchronous: true)
        self.seedMessage(peer: peer, id: id, fileId: 911, file: file)
        let _ = self.fixture.wait(mediaBox.removeCachedResources([resource.id], force: true))
        self.fixture.eventually { self.archived(peer).map { $0.mediaCaptureId == nil && $0.mediaStorageGeneration != nil } ?? false }
        let saved = try XCTUnwrap(self.archived(peer))
        XCTAssertTrue(saved.mediaRecords.isEmpty)
        XCTAssertFalse(saved.isMediaIncomplete)
        let generation = try XCTUnwrap(saved.mediaStorageGeneration)
        self.fixture.transaction { transaction -> Void in
            softgramArchiveReceivedDeletions(transaction: transaction, ids: [id], postbox: self.fixture.postbox)
        }
        XCTAssertEqual(self.archived(peer)?.mediaStorageGeneration, generation)
        SoftgramShadowMedia.restore(message: saved, mediaBox: mediaBox)
        let emoji = try XCTUnwrap(saved.restoredMessage().associatedMedia[file.fileId] as? TelegramMediaFile)
        XCTAssertNotEqual(emoji.resource.id, resource.id)
        XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(emoji.resource.id).complete), bytes)
        let removed = try XCTUnwrap(self.fixture.transaction { transaction -> SoftgramShadowMediaReference? in
            let synthetic = MessageId(peerId: peer, namespace: Namespaces.Message.SoftgramArchived, id: id.id)
            return _internal_softgramRemoveArchivedMessage(transaction: transaction, id: synthetic, stableId: saved.stableId)
        } ?? nil)
        XCTAssertEqual(removed.generation, generation)
        SoftgramShadowMedia.remove(reference: removed, mediaBox: mediaBox)
        let directory = mediaBox.basePath + "-shadow/\(peer.toInt64())_\(id.namespace)_\(id.id).gen-" + generation
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
    }

    func testMissingReferencedEmojiIsMarkedIncomplete() throws {
        let peer = StateSyncFixture.userPeerId(912)
        let id = self.messageId(peer, 2)
        self.seedMessage(peer: peer, id: id, fileId: 912, file: nil)
        self.fixture.eventually { self.archived(peer).map { $0.mediaCaptureId == nil } ?? false }
        XCTAssertTrue(try XCTUnwrap(self.archived(peer)).isMediaIncomplete)
    }
}
