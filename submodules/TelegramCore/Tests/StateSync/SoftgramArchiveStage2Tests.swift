import Foundation
import XCTest
import Postbox
@testable import TelegramCore

private struct LegacyArchivedMessage: Codable {
    let id: MessageId
    let stableId: Int64
    let timestamp: Int32
    let threadId: Int64?
    let authorId: PeerId?
    let text: String
    let isIncoming: Bool
}

private struct LegacyRevision: Codable {
    let text: String
    let timestamp: Int32
}

final class SoftgramArchiveStage2Tests: StateSyncTestCase {
    private func seedPeer(_ number: Int64) -> PeerId {
        let id = StateSyncFixture.userPeerId(number)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: id, firstName: "Peer")])
        return id
    }

    private func store(_ id: MessageId, text: String, attributes: [MessageAttribute] = [], media: [Media] = []) -> StoreMessage {
        return StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: id.peerId, text: text, attributes: attributes, media: media)
    }

    private func file(_ id: Int64, payload: Data) -> TelegramMediaFile {
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: id), partialReference: nil, resource: LocalFileMediaResource(fileId: id, size: Int64(payload.count)), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: Int64(payload.count), attributes: [], alternativeRepresentations: [])
    }

    func testDeletedFormattedMessageRestoresEntitiesAfterUTF16Prefix() throws {
        let peer = self.seedPeer(821)
        let id = self.messageId(peer, 1)
        let entities = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 1 ..< 3, type: .Bold)])
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([self.store(id, text: "abcd", attributes: [entities, MediaSpoilerMessageAttribute()])], location: .Random)
            softgramArchiveReceivedDeletions(transaction: transaction, ids: [id], postbox: self.fixture.postbox)
        }
        let saved = try XCTUnwrap(self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer))).first
        } ?? nil)
        let restored = saved.restoredMessage(textPrefix: "🦊é\n")
        XCTAssertEqual(restored.text, "🦊é\nabcd")
        XCTAssertEqual((restored.attributes.first { $0 is TextEntitiesMessageAttribute } as? TextEntitiesMessageAttribute)?.entities.first?.range, 5 ..< 7)
        XCTAssertTrue(restored.attributes.contains { $0 is MediaSpoilerMessageAttribute })
        XCTAssertEqual(restored.author?.id, peer)
    }

    func testLegacyRecordsDecodeWithoutNewFields() throws {
        let peer = self.seedPeer(822)
        let id = self.messageId(peer, 2)
        let legacy = LegacyArchivedMessage(id: id, stableId: 7, timestamp: self.baseDate, threadId: nil, authorId: peer, text: "old", isIncoming: true)
        let entry = try XCTUnwrap(CodableEntry([legacy]))
        let saved = try XCTUnwrap(SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: entry).first)
        XCTAssertEqual(saved.text, "old")
        XCTAssertNil(saved.metadata)
        XCTAssertNil(saved.mediaDescriptors)
        let revisionEntry = try XCTUnwrap(CodableEntry([LegacyRevision(text: "before", timestamp: self.baseDate)]))
        let revision = try XCTUnwrap(SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: revisionEntry).first)
        XCTAssertEqual(revision.text, "before")
        XCTAssertNil(revision.snapshot)
        XCTAssertNil(revision.revisionId)
    }

    func testFormattingEditIsCapturedButTimestampOnlyIsIgnored() throws {
        let peer = self.seedPeer(823)
        let id = self.messageId(peer, 3)
        let plain = self.store(id, text: "hello")
        let bold = self.store(id, text: "hello", attributes: [TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 5, type: .Bold)]), EditedMessageAttribute(date: self.baseDate + 1, isHidden: false)])
        let later = self.store(id, text: "hello", attributes: [TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 5, type: .Bold)]), EditedMessageAttribute(date: self.baseDate + 2, isHidden: false)])
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([plain], location: .Random)
            transaction.updateMessage(id) { current in
                softgramArchivePreviousVersion(transaction: transaction, previous: current, replacement: bold, postbox: self.fixture.postbox)
                return .update(bold)
            }
            transaction.updateMessage(id) { current in
                softgramArchivePreviousVersion(transaction: transaction, previous: current, replacement: later, postbox: self.fixture.postbox)
                return .update(later)
            }
        }
        let revisions = try XCTUnwrap(self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
        })
        XCTAssertEqual(revisions.count, 1)
        XCTAssertEqual(revisions.first?.text, "hello")
        XCTAssertNotNil(revisions.first?.snapshot)
    }

    func testCaptionlessMediaEditPreservesOriginalBytesAfterCachePurge() throws {
        let peer = self.seedPeer(824)
        let id = self.messageId(peer, 4)
        let mediaBox = self.fixture.postbox.mediaBox
        let bytes = Data("original file bytes".utf8)
        let original = self.file(82401, payload: bytes)
        let replacement = self.file(82402, payload: Data("replacement".utf8))
        mediaBox.storeResourceData(original.resource.id, data: bytes, synchronous: true)
        let edited = self.store(id, text: "", attributes: [EditedMessageAttribute(date: self.baseDate + 1, isHidden: false)], media: [replacement])
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([self.store(id, text: "", media: [original])], location: .Random)
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: edited, postbox: self.fixture.postbox)
                return .update(edited)
            }
        }
        let _ = self.fixture.wait(mediaBox.removeCachedResources([original.resource.id], force: true))
        self.fixture.eventually {
            self.fixture.transaction { transaction in
                let revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
                return revisions.first?.snapshot.map { $0.mediaCaptureId == nil && !$0.mediaRecords.isEmpty } ?? false
            } ?? false
        }
        let snapshot = try XCTUnwrap(self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id))).first?.snapshot
        } ?? nil)
        XCTAssertFalse(snapshot.isMediaIncomplete)
        SoftgramShadowMedia.restore(message: snapshot, mediaBox: mediaBox)
        let restoredFile = try XCTUnwrap(snapshot.media.first as? TelegramMediaFile)
        XCTAssertNotEqual(restoredFile.resource.id, original.resource.id)
        XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(restoredFile.resource.id).complete), bytes)
    }

    func testPendingNotificationCapturesAlreadyArrivedCaptionlessMedia() throws {
        let peer = StateSyncFixture.userPeerId(825)
        let id = self.messageId(peer, 5)
        let mediaBox = self.fixture.postbox.mediaBox
        let bytes = Data("pending full media".utf8)
        let media = self.file(82501, payload: bytes)
        self.fixture.transaction { transaction -> Void in
            _internal_softgramRememberNotifiedMessage(transaction: transaction, id: id, threadId: nil, text: "preview")
            _internal_softgramArchiveNotifiedDeletions(transaction: transaction, ids: [id])
        }
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Peer")])
        mediaBox.storeResourceData(media.resource.id, data: bytes, synchronous: true)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([self.store(id, text: "", media: [media])], location: .Random)
            softgramRestorePendingNotifiedMessages(transaction: transaction, peerId: peer, postbox: self.fixture.postbox)
        }
        let _ = self.fixture.wait(mediaBox.removeCachedResources([media.resource.id], force: true))
        self.fixture.eventually {
            self.fixture.transaction { transaction in
                let records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
                return records.first.map { !$0.isNotificationPreview && $0.mediaCaptureId == nil && !$0.mediaRecords.isEmpty } ?? false
            } ?? false
        }
        let saved = try XCTUnwrap(self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer))).first
        } ?? nil)
        SoftgramShadowMedia.restore(message: saved, mediaBox: mediaBox)
        let restoredFile = try XCTUnwrap(saved.media.first as? TelegramMediaFile)
        XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(restoredFile.resource.id).complete), bytes)
    }
}
