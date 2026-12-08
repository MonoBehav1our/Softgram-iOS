import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveAvailabilityTests: StateSyncTestCase {
    private func seedPeer(_ number: Int64) -> PeerId {
        let id = StateSyncFixture.userPeerId(number)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: id, firstName: "Peer")])
        return id
    }

    private func file(_ id: Int64, resourceSize: Int64?, fileSize: Int64) -> TelegramMediaFile {
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: id), partialReference: nil, resource: LocalFileMediaResource(fileId: id, size: resourceSize), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: fileSize, attributes: [], alternativeRepresentations: [])
    }

    private func storeMessage(_ id: MessageId, media: [Media], text: String = "saved") -> StoreMessage {
        return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: id.peerId, text: text, attributes: [], media: media)
    }

    private func archived(_ peerId: PeerId) -> SoftgramArchivedMessage? {
        return self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId))).first
        } ?? nil
    }

    func testNestedWebpageFileWithUnknownResourceSizeStaysUnavailableWhenBytesDisagree() throws {
        let peer = self.seedPeer(961)
        let id = self.messageId(peer, 1)
        let mediaBox = self.fixture.postbox.mediaBox
        let bytes = Data([1, 2, 3])
        let nestedFile = self.file(96101, resourceSize: nil, fileSize: 125)
        let content = TelegramMediaWebpageLoadedContent(url: "https://example.com/file", displayUrl: "example.com/file", hash: 1, type: "document", websiteName: nil, title: "File", text: nil, embedUrl: nil, embedType: nil, embedSize: nil, duration: nil, author: nil, isMediaLargeByDefault: false, imageIsVideoCover: false, image: nil, file: nestedFile, story: nil, attributes: [], instantPage: nil)
        let webpage = TelegramMediaWebpage(webpageId: MediaId(namespace: Namespaces.Media.CloudWebpage, id: 96101), content: .Loaded(content))
        mediaBox.storeResourceData(nestedFile.resource.id, data: bytes, synchronous: true)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([self.storeMessage(id, media: [webpage])], location: .Random)
            softgramArchiveReceivedDeletions(transaction: transaction, ids: [id], postbox: self.fixture.postbox)
        }

        self.fixture.eventually { self.archived(peer).map { $0.mediaCaptureId == nil } ?? false }
        let saved = try XCTUnwrap(self.archived(peer))
        XCTAssertTrue(saved.isMediaIncomplete)
        XCTAssertTrue(saved.mediaRecords.isEmpty)
        XCTAssertFalse(saved.hasSavedMedia)
        XCTAssertEqual(saved.mediaDescriptors?.count, 1)
    }

    func testPreparedMessageDoesNotUseLiveResourceWhenSavedGenerationIsMissing() throws {
        let peer = self.seedPeer(962)
        let id = self.messageId(peer, 1)
        let mediaBox = self.fixture.postbox.mediaBox
        let file = self.file(96201, resourceSize: nil, fileSize: 4)
        let liveBytes = Data("live".utf8)
        mediaBox.storeResourceData(file.resource.id, data: liveBytes, synchronous: true)
        let message = self.storeMessage(id, media: [file])
        let saved = try self.archivedSnapshot(message, generation: UUID().uuidString)

        XCTAssertNil(SoftgramShadowMedia.preparedMessage(message: saved, mediaBox: mediaBox))
        XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(file.resource.id).complete), liveBytes)
    }

    func testPreparedMessageFailsCleanlyWhenIsolatedDestinationIsDirectory() throws {
        let peer = self.seedPeer(963)
        let id = self.messageId(peer, 1)
        let mediaBox = self.fixture.postbox.mediaBox
        let file = self.file(96301, resourceSize: nil, fileSize: 4)
        let liveBytes = Data("live".utf8)
        let savedBytes = Data("copy".utf8)
        mediaBox.storeResourceData(file.resource.id, data: liveBytes, synchronous: true)
        let generation = UUID().uuidString
        let message = self.storeMessage(id, media: [file])
        let saved = try self.archivedSnapshot(message, generation: generation)
        let resourceName = Data(file.resource.id.stringRepresentation.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
        let shadowDirectory = mediaBox.basePath + "-shadow/\(id.peerId.toInt64())_\(id.namespace)_\(id.id).gen-\(generation)"
        let destination = mediaBox.storePathsForId(SoftgramShadowMedia.isolatedResourceId(messageId: id, generation: generation, resourceName: resourceName)).complete
        try FileManager.default.createDirectory(atPath: shadowDirectory, withIntermediateDirectories: true)
        try savedBytes.write(to: URL(fileURLWithPath: shadowDirectory + "/" + resourceName))
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: shadowDirectory)
            try? FileManager.default.removeItem(atPath: destination)
        }

        XCTAssertNil(SoftgramShadowMedia.preparedMessage(message: saved, mediaBox: mediaBox))
        XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(file.resource.id).complete), liveBytes)
    }

    private func archivedSnapshot(_ stored: StoreMessage, generation: String) throws -> SoftgramArchivedMessage {
        return try XCTUnwrap(self.fixture.transaction { transaction -> SoftgramArchivedMessage? in
            let _ = transaction.addMessages([stored], location: .Random)
            guard case let .Id(id) = stored.id,
                  let message = transaction.getMessage(id),
                  let record = SoftgramArchivedMedia(stored.media[0]) else { return nil }
            return SoftgramArchivedMessage(message: message).withMediaRecords([record], incomplete: false, mediaStorageGeneration: generation)
        } ?? nil)
    }
}
