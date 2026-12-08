import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramRevisionSuppressionTests: StateSyncTestCase {
    private func seedPeer(_ number: Int64) -> PeerId {
        let id = StateSyncFixture.userPeerId(number)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: id, firstName: "Peer")])
        return id
    }

    func testSuppressesOnlyMatchingContentAndPersistsPerMessage() {
        let peer = self.seedPeer(951)
        let id = self.messageId(peer, 1)
        let otherId = self.messageId(peer, 2)
        let removed = SoftgramMessageRevision(text: "removed", timestamp: self.baseDate, revisionId: "revision-a")
        let changedText = SoftgramMessageRevision(text: "different", timestamp: self.baseDate, revisionId: "revision-a")
        let changedTime = SoftgramMessageRevision(text: "removed", timestamp: self.baseDate + 1, revisionId: "revision-a")

        self.fixture.transaction { transaction -> Void in
            SoftgramRevisionSuppression.add(transaction: transaction, id: id, revisions: [removed])
        }
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramRevisionSuppression.contains(transaction: transaction, id: id, revision: removed))
            XCTAssertFalse(SoftgramRevisionSuppression.contains(transaction: transaction, id: id, revision: changedText))
            XCTAssertFalse(SoftgramRevisionSuppression.contains(transaction: transaction, id: id, revision: changedTime))
            XCTAssertFalse(SoftgramRevisionSuppression.contains(transaction: transaction, id: otherId, revision: removed))
        }
    }

    func testIgnoresRevisionAndCaptureIdentityWhenContentIsUnchanged() throws {
        let peer = self.seedPeer(952)
        let id = self.messageId(peer, 1)
        let captured = try self.revision(id: id, text: "same", attributes: [], media: [])
        let base = SoftgramMessageRevision(text: captured.text, timestamp: captured.timestamp, snapshot: captured.snapshot, revisionId: "first")
        let changedCapture = captured.snapshot?.withMediaRecords([], incomplete: false, mediaCaptureId: "capture-finished")
        let laterIdentity = SoftgramMessageRevision(text: "same", timestamp: self.baseDate, snapshot: changedCapture, revisionId: "second")
        self.fixture.transaction { transaction -> Void in
            SoftgramRevisionSuppression.add(transaction: transaction, id: id, revisions: [base])
            XCTAssertTrue(SoftgramRevisionSuppression.contains(transaction: transaction, id: id, revision: laterIdentity))
        }
    }

    func testFormattingAndMediaRemainPartOfTheFingerprint() throws {
        let peer = self.seedPeer(953)
        let id = self.messageId(peer, 1)
        let bold = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 4, type: .Bold)])
        let italic = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 4, type: .Italic)])
        let image = TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: 501), representations: [], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
        let base = try self.revision(id: id, text: "same", attributes: [bold], media: [image])
        let otherFormatting = try self.revision(id: id, text: "same", attributes: [italic], media: [image])
        let otherMedia = try self.revision(id: id, text: "same", attributes: [bold], media: [])
        self.fixture.transaction { transaction -> Void in
            SoftgramRevisionSuppression.add(transaction: transaction, id: id, revisions: [base])
            XCTAssertFalse(SoftgramRevisionSuppression.contains(transaction: transaction, id: id, revision: otherFormatting))
            XCTAssertFalse(SoftgramRevisionSuppression.contains(transaction: transaction, id: id, revision: otherMedia))
        }
    }

    func testRenewedDocumentCredentialsKeepRevisionSuppressedAndDoNotCreateEdit() throws {
        let peer = self.seedPeer(954)
        let id = self.messageId(peer, 1)
        let oldResource = CloudDocumentMediaResource(datacenterId: 1, fileId: 95401, accessHash: 1, size: 12, fileReference: Data([1]), fileName: "same.txt")
        let renewedResource = CloudDocumentMediaResource(datacenterId: 1, fileId: 95401, accessHash: 2, size: 12, fileReference: Data([2]), fileName: "same.txt")
        let oldFile = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 95401), partialReference: nil, resource: oldResource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "text/plain", size: 12, attributes: [.FileName(fileName: "same.txt")], alternativeRepresentations: [])
        let renewedFile = TelegramMediaFile(fileId: oldFile.fileId, partialReference: nil, resource: renewedResource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: oldFile.mimeType, size: oldFile.size, attributes: oldFile.attributes, alternativeRepresentations: [])
        let stored = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "same text", attributes: [], media: [oldFile])
        var oldMessage: Message?
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([stored], location: .Random)
            oldMessage = transaction.getMessage(id)
        }
        let previous = try XCTUnwrap(oldMessage)
        let renewedMessage = previous.withUpdatedMedia([renewedFile])
        let replacement = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: previous.text, attributes: [EditedMessageAttribute(date: self.baseDate + 1, isHidden: false)], media: [renewedFile])
        let oldRevision = SoftgramMessageRevision(text: previous.text, timestamp: previous.timestamp, snapshot: SoftgramArchivedMessage(message: previous), revisionId: "old-version")
        let renewedRevision = SoftgramMessageRevision(text: renewedMessage.text, timestamp: renewedMessage.timestamp, snapshot: SoftgramArchivedMessage(message: renewedMessage), revisionId: "renewed-version")

        self.fixture.transaction { transaction -> Void in
            softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: replacement)
            XCTAssertTrue(SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id))).isEmpty)
            SoftgramRevisionSuppression.add(transaction: transaction, id: id, revisions: [oldRevision])
            XCTAssertTrue(SoftgramRevisionSuppression.contains(transaction: transaction, id: id, revision: renewedRevision))
        }
    }

    private func revision(id: MessageId, text: String, attributes: [MessageAttribute], media: [Media]) throws -> SoftgramMessageRevision {
        let stored = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: id.peerId, text: text, attributes: attributes, media: media)
        var result: SoftgramMessageRevision?
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([stored], location: .Random)
            if let message = transaction.getMessage(id) {
                result = SoftgramMessageRevision(text: text, timestamp: self.baseDate, snapshot: SoftgramArchivedMessage(message: message))
            }
        }
        return try XCTUnwrap(result)
    }
}
