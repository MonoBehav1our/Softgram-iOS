import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveRemovalTests: StateSyncTestCase {
    private func peer(_ number: Int64) -> PeerId {
        let id = StateSyncFixture.userPeerId(number)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: id, firstName: "Peer")])
        return id
    }

    private func message(_ id: MessageId, text: String, editDate: Int32? = nil, media: [Media] = []) -> StoreMessage {
        let attributes: [MessageAttribute] = editDate.map { [EditedMessageAttribute(date: $0, isHidden: false)] } ?? []
        return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: id.peerId, text: text, attributes: attributes, media: media)
    }

    private func directory(_ id: MessageId, generation: String) -> String {
        return self.fixture.postbox.mediaBox.basePath + "-shadow/\(id.peerId.toInt64())_\(id.namespace)_\(id.id).gen-" + generation
    }

    func testRemovingDeletedCopyPurgesBothGenerationsButKeepsLiveResource() throws {
        let peer = self.peer(831)
        let id = self.messageId(peer, 1)
        let mediaBox = self.fixture.postbox.mediaBox
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 831), partialReference: nil, resource: LocalFileMediaResource(fileId: 831, size: 4), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: 4, attributes: [], alternativeRepresentations: [])
        let liveBytes = Data("live".utf8)
        mediaBox.storeResourceData(file.resource.id, data: liveBytes, synchronous: true)
        let deletedGeneration = UUID().uuidString
        let revisionGeneration = UUID().uuidString
        let name = "cmVzb3VyY2U="
        for generation in [deletedGeneration, revisionGeneration] {
            let path = self.directory(id, generation: generation)
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try Data("saved".utf8).write(to: URL(fileURLWithPath: path + "/" + name))
            mediaBox.storeResourceData(SoftgramShadowMedia.isolatedResourceId(messageId: id, generation: generation, resourceName: name), data: Data("saved".utf8), synchronous: true)
        }
        let removed = try XCTUnwrap(self.fixture.transaction { transaction -> SoftgramShadowMediaReference? in
            let _ = transaction.addMessages([self.message(id, text: "caption", media: [file])], location: .Random)
            guard let source = transaction.getMessage(id), let record = SoftgramArchivedMedia(file) else { XCTFail("missing fixture message"); return nil }
            let base = SoftgramArchivedMessage(message: source)
            let deleted = base.withMediaRecords([record], incomplete: false, mediaStorageGeneration: deletedGeneration)
            let revision = base.withMediaRecords([record], incomplete: false, mediaStorageGeneration: revisionGeneration)
            let revisions = [SoftgramMessageRevision(text: revision.text, timestamp: revision.timestamp, snapshot: revision, revisionId: UUID().uuidString)]
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([deleted]))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords(revisions))
            SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peer, messages: [deleted])
            SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: id, timestamp: source.timestamp, revisions: revisions)
            let synthetic = MessageId(peerId: peer, namespace: Namespaces.Message.SoftgramArchived, id: id.id)
            return _internal_softgramRemoveArchivedMessage(transaction: transaction, id: synthetic, stableId: source.stableId)
        } ?? nil)
        XCTAssertEqual(removed.generation, deletedGeneration)
        XCTAssertEqual(removed.revisionGenerations, [revisionGeneration])
        SoftgramShadowMedia.remove(reference: removed, mediaBox: mediaBox)
        for generation in [deletedGeneration, revisionGeneration] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.directory(id, generation: generation)))
            let isolated = SoftgramShadowMedia.isolatedResourceId(messageId: id, generation: generation, resourceName: name)
            XCTAssertTrue(mediaBox.isResourceStorageSuspended(isolated))
            self.fixture.eventually { !FileManager.default.fileExists(atPath: mediaBox.storePathsForId(isolated).complete) }
        }
        XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(file.resource.id).complete), liveBytes)
        self.fixture.transaction { transaction -> Void in
            XCTAssertNotNil(transaction.getMessage(id))
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            XCTAssertTrue(SoftgramMessageArchive.isSuppressed(id, transaction: transaction))
        }
    }

    func testRemovingHistorySuppressesSameVersionButKeepsLaterDistinctVersion() throws {
        let peer = self.peer(832)
        let id = self.messageId(peer, 2)
        let first = self.message(id, text: "first")
        let second = self.message(id, text: "second", editDate: self.baseDate + 1)
        let third = self.message(id, text: "third", editDate: self.baseDate + 2)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([first], location: .Random)
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: second)
                return .update(second)
            }
        }
        let removedOriginal = try XCTUnwrap(self.fixture.transaction { transaction -> Message? in
            let revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            guard let snapshot = revisions.first?.snapshot else { XCTFail("missing first revision"); return nil }
            return snapshot.restoredMessage()
        } ?? nil)
        // The archive uses a synthetic namespace for rendering; recover the original ID for replay.
        let original = removedOriginal.withUpdatedId(id: id)
        self.fixture.transaction { transaction -> Void in
            let _ = _internal_softgramRemoveMessageRevisions(transaction: transaction, id: id)
            XCTAssertEqual(transaction.getMessage(id)?.text, "second")
            softgramArchivePreviousVersion(transaction: transaction, previous: original, replacement: second)
            let same = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            XCTAssertTrue(same.isEmpty)
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: third)
                return .update(third)
            }
            let distinct = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            XCTAssertEqual(distinct.map(\.text), ["second"])
            XCTAssertEqual(transaction.getMessage(id)?.text, "third")
        }
    }

    func testRemovingHistoryWhileMediaCaptureIsInFlightDoesNotResurrectIt() {
        let peer = self.peer(833)
        let id = self.messageId(peer, 3)
        let mediaBox = self.fixture.postbox.mediaBox
        let bytes = Data("in flight".utf8)
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 833), partialReference: nil, resource: LocalFileMediaResource(fileId: 833, size: Int64(bytes.count)), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: Int64(bytes.count), attributes: [], alternativeRepresentations: [])
        mediaBox.storeResourceData(file.resource.id, data: bytes, synchronous: true)
        let edited = self.message(id, text: "new", editDate: self.baseDate + 1)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([self.message(id, text: "old", media: [file])], location: .Random)
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: edited, postbox: self.fixture.postbox)
                return .update(edited)
            }
            XCTAssertNotNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            let _ = _internal_softgramRemoveMessageRevisions(transaction: transaction, id: id)
        }
        mediaBox.dataQueue.sync {}
        let root = mediaBox.basePath + "-shadow"
        self.fixture.eventually {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            return !names.contains { $0.hasPrefix(".stage-") }
        }
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            XCTAssertEqual(transaction.getMessage(id)?.text, "new")
        }
        let prefix = "\(peer.toInt64())_\(id.namespace)_\(id.id).gen-"
        XCTAssertFalse(((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).contains { $0.hasPrefix(prefix) })
    }
}
