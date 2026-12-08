import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramShadowDeletionPreparationTests: StateSyncTestCase {
    private let reserve: Int64 = 16 * 1024 * 1024

    private func seedPeer(_ number: Int64) -> PeerId {
        let peer = StateSyncFixture.userPeerId(number)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peer, firstName: "Peer")])
        return peer
    }

    private func storeMessage(_ id: MessageId, text: String = "saved", attributes: [MessageAttribute] = [], media: [Media] = []) {
        let message = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: id.peerId, text: text, attributes: attributes, media: media)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([message], location: .Random)
        }
    }

    private func expected(_ id: MessageId) -> SoftgramArchivedMessage? {
        return self.fixture.transaction { transaction -> SoftgramArchivedMessage? in
            guard let message = transaction.getMessage(id) else { return nil }
            return SoftgramArchivedMessage(message: message)
        } ?? nil
    }

    private func commit(peer: PeerId, expected: [SoftgramArchivedMessage], prepared: [SoftgramArchivedMessage], freeBytes: Int64 = 64 * 1024 * 1024, operationId: String = UUID().uuidString) -> String? {
        return self.fixture.transaction { transaction -> String? in
            return softgramCommitPreparedShadowDeletion(transaction: transaction, postbox: self.fixture.postbox, peerId: peer, expected: expected, prepared: prepared, freeBytes: freeBytes, operationId: operationId)
        } ?? nil
    }

    private func queuedShadowOperations(peer: PeerId) -> [CloudChatRemoveMessagesOperation] {
        return self.fixture.transaction { transaction -> [CloudChatRemoveMessagesOperation] in
            var result: [CloudChatRemoveMessagesOperation] = []
            transaction.operationLogEnumerateEntries(peerId: peer, tag: OperationLogTags.CloudChatRemoveMessages) { entry in
                if let operation = entry.contents as? CloudChatRemoveMessagesOperation {
                    result.append(operation)
                }
                return true
            }
            return result
        } ?? []
    }

    private func assertNoPartialCommit(peer: PeerId, id: MessageId, operationId: String, file: StaticString = #filePath, line: UInt = #line) {
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)), file: file, line: line)
            XCTAssertNil(ShadowDeletionTracking.read(transaction: transaction, id: operationId), file: file, line: line)
            XCTAssertNotNil(transaction.getMessage(id), file: file, line: line)
        }
        XCTAssertTrue(self.queuedShadowOperations(peer: peer).isEmpty, file: file, line: line)
    }

    func testCancellationBeforeCommitPreventsCommit() {
        let token = SoftgramDeletionPreparationCancellation()
        XCTAssertTrue(token.cancel())
        XCTAssertTrue(token.isCancelled)
        XCTAssertFalse(token.beginCommit())
    }

    func testCancellationAfterCommitStartsDoesNotCancelIt() {
        let token = SoftgramDeletionPreparationCancellation()
        XCTAssertTrue(token.beginCommit())
        XCTAssertFalse(token.cancel())
        XCTAssertFalse(token.isCancelled)
    }

    func testCommitCanBeginOnlyOnce() {
        let token = SoftgramDeletionPreparationCancellation()
        XCTAssertTrue(token.beginCommit())
        XCTAssertFalse(token.beginCommit())
    }

    func testLiveMessageChangedAfterCommitInvalidatesRetainedCopy() throws {
        let peer = self.seedPeer(4112)
        let id = self.messageId(peer, 1)
        self.storeMessage(id, text: "original")
        let snapshot = try XCTUnwrap(self.expected(id))
        let operationId = UUID().uuidString
        XCTAssertEqual(self.commit(peer: peer, expected: [snapshot], prepared: [snapshot], operationId: operationId), operationId)
        let edited = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "newer", attributes: [], media: [])
        self.fixture.transaction { transaction -> Void in
            transaction.updateMessage(id) { _ in .update(edited) }
            let status = try! XCTUnwrap(ShadowDeletionTracking.read(transaction: transaction, id: operationId))
            XCTAssertFalse(ShadowDeletionTracking.retainedCopiesAreValid(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, status: status, batch: [id]))
            XCTAssertEqual(transaction.getMessage(id)?.text, "newer")
            XCTAssertEqual(status.completedCount, 0)
        }
    }

    func testTextCommitAtomicallyArchivesTracksQueuesAndKeepsLiveMessage() throws {
        let peer = self.seedPeer(4101)
        let id = self.messageId(peer, 1)
        self.storeMessage(id, text: "kept until acknowledged")
        let expected = try XCTUnwrap(self.expected(id))
        let operationId = UUID().uuidString

        XCTAssertEqual(self.commit(peer: peer, expected: [expected], prepared: [expected], operationId: operationId), operationId)
        self.fixture.transaction { transaction -> Void in
            let archived = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            XCTAssertEqual(archived, [expected])
            let status = ShadowDeletionTracking.read(transaction: transaction, id: operationId)
            XCTAssertEqual(status?.state, .pending)
            XCTAssertEqual(status?.messageIds, [id])
            XCTAssertEqual(status?.completedCount, 0)
            XCTAssertEqual(status?.retainedMessages, [expected])
            XCTAssertEqual(transaction.getMessage(id)?.text, "kept until acknowledged")
            XCTAssertTrue(ShadowDeletionTracking.retainedCopiesAreValid(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, status: try! XCTUnwrap(status), batch: [id]))
        }
        let operations = self.queuedShadowOperations(peer: peer)
        XCTAssertEqual(operations.count, 1)
        XCTAssertEqual(operations[0].shadowOperationId, operationId)
        XCTAssertEqual(operations[0].messageIds, [id])
    }

    func testCommitRejectsInlineEmojiWithoutSavedResource() {
        let peer = self.seedPeer(4102)
        let id = self.messageId(peer, 1)
        let entity = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 1, type: .CustomEmoji(stickerPack: nil, fileId: 41021))])
        self.storeMessage(id, text: "x", attributes: [entity])
        let snapshot = self.expected(id)!
        let operationId = UUID().uuidString

        XCTAssertNil(self.commit(peer: peer, expected: [snapshot], prepared: [snapshot], operationId: operationId))
        self.assertNoPartialCommit(peer: peer, id: id, operationId: operationId)
    }

    func testCommitRejectsMissingPreparedMediaFile() throws {
        let peer = self.seedPeer(4103)
        let id = self.messageId(peer, 1)
        let bytes = Data("expected bytes".utf8)
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 41031), partialReference: nil, resource: LocalFileMediaResource(fileId: 41031, size: Int64(bytes.count)), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: Int64(bytes.count), attributes: [], alternativeRepresentations: [])
        self.storeMessage(id, media: [file])
        let expected = try XCTUnwrap(self.expected(id))
        let mediaRecord = try XCTUnwrap(SoftgramArchivedMedia(file))
        let prepared = expected.withMediaRecords([mediaRecord], incomplete: false, mediaStorageGeneration: UUID().uuidString)
        let operationId = UUID().uuidString

        XCTAssertNil(self.commit(peer: peer, expected: [expected], prepared: [prepared], operationId: operationId))
        self.assertNoPartialCommit(peer: peer, id: id, operationId: operationId)
    }

    func testCompleteMediaCommitAndChangedOrRemovedFileBlocksSending() throws {
        for (offset, remove) in [(0, false), (1, true)] {
            let peer = self.seedPeer(Int64(4110 + offset))
            let id = self.messageId(peer, 1)
            let bytes = Data("complete attachment".utf8)
            let resource = LocalFileMediaResource(fileId: Int64(41101 + offset), size: Int64(bytes.count))
            let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: Int64(41101 + offset)), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: Int64(bytes.count), attributes: [], alternativeRepresentations: [])
            self.storeMessage(id, media: [file])
            let expected = try XCTUnwrap(self.expected(id))
            let generation = UUID().uuidString
            let prepared = expected.withMediaRecords([try XCTUnwrap(SoftgramArchivedMedia(file))], incomplete: false, mediaStorageGeneration: generation)
            let directory = self.fixture.postbox.mediaBox.basePath + "-shadow/\(peer.toInt64())_\(id.namespace)_\(id.id).gen-\(generation)"
            let name = Data(resource.id.stringRepresentation.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
            let path = directory + "/" + name
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try bytes.write(to: URL(fileURLWithPath: path))
            let operationId = UUID().uuidString
            XCTAssertEqual(self.commit(peer: peer, expected: [expected], prepared: [prepared], operationId: operationId), operationId)
            self.fixture.transaction { transaction -> Void in
                let status = try! XCTUnwrap(ShadowDeletionTracking.read(transaction: transaction, id: operationId))
                XCTAssertEqual(status.retainedMessages, [prepared])
                XCTAssertTrue(ShadowDeletionTracking.retainedCopiesAreValid(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, status: status, batch: [id]))
            }
            if remove {
                try FileManager.default.removeItem(atPath: path)
            } else {
                try Data("changed size".utf8).write(to: URL(fileURLWithPath: path))
            }
            self.fixture.transaction { transaction -> Void in
                let status = try! XCTUnwrap(ShadowDeletionTracking.read(transaction: transaction, id: operationId))
                XCTAssertFalse(ShadowDeletionTracking.retainedCopiesAreValid(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, status: status, batch: [id]))
                XCTAssertNotNil(transaction.getMessage(id))
                XCTAssertEqual(status.completedCount, 0)
            }
            XCTAssertEqual(self.queuedShadowOperations(peer: peer).count, 1)
        }
    }

    func testCommitRejectsInsufficientFreeSpace() {
        let peer = self.seedPeer(4104)
        let id = self.messageId(peer, 1)
        self.storeMessage(id)
        let snapshot = self.expected(id)!
        let operationId = UUID().uuidString

        XCTAssertNil(self.commit(peer: peer, expected: [snapshot], prepared: [snapshot], freeBytes: self.reserve, operationId: operationId))
        self.assertNoPartialCommit(peer: peer, id: id, operationId: operationId)
    }

    func testCommitRejectsWrongSnapshotWithoutPartialWrite() {
        let peer = self.seedPeer(4105)
        let id = self.messageId(peer, 1)
        self.storeMessage(id, text: "current")
        let wrong = SoftgramArchivedMessage(id: id, stableId: 1, timestamp: self.baseDate, threadId: nil, authorId: peer, text: "stale", isIncoming: true, isNotificationPreview: false)
        let operationId = UUID().uuidString

        XCTAssertNil(self.commit(peer: peer, expected: [wrong], prepared: [wrong], operationId: operationId))
        self.assertNoPartialCommit(peer: peer, id: id, operationId: operationId)
    }

    func testCommitRejectsExistingArchiveCollisionWithoutOverwriting() {
        let peer = self.seedPeer(4106)
        let id = self.messageId(peer, 1)
        self.storeMessage(id, text: "live")
        let existing = SoftgramArchivedMessage(id: id, stableId: 2, timestamp: self.baseDate - 1, threadId: nil, authorId: peer, text: "existing", isIncoming: true, isNotificationPreview: false)
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([existing]))
        }
        let snapshot = self.expected(id)!
        let operationId = UUID().uuidString

        XCTAssertNil(self.commit(peer: peer, expected: [snapshot], prepared: [snapshot], operationId: operationId))
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer))), [existing])
            XCTAssertNil(ShadowDeletionTracking.read(transaction: transaction, id: operationId))
            XCTAssertNotNil(transaction.getMessage(id))
        }
        XCTAssertTrue(self.queuedShadowOperations(peer: peer).isEmpty)
    }

    func testCommitRejectsOverlappingPendingOperationAndDuplicateSelection() {
        let peer = self.seedPeer(4107)
        let first = self.messageId(peer, 1)
        let second = self.messageId(peer, 2)
        self.storeMessage(first)
        self.storeMessage(second)
        let firstSnapshot = self.expected(first)!
        let secondSnapshot = self.expected(second)!
        let pendingOperationId = UUID().uuidString
        let rejectedOperationId = UUID().uuidString
        self.fixture.transaction { transaction -> Void in
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: pendingOperationId, peerId: peer, messageIds: [first], completedCount: 0, state: .pending))
        }

        XCTAssertNil(self.commit(peer: peer, expected: [firstSnapshot], prepared: [firstSnapshot], operationId: rejectedOperationId))
        self.assertNoPartialCommit(peer: peer, id: second, operationId: rejectedOperationId)
        XCTAssertNil(self.commit(peer: peer, expected: [secondSnapshot, secondSnapshot], prepared: [secondSnapshot, secondSnapshot], operationId: UUID().uuidString))
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            XCTAssertNotNil(transaction.getMessage(first))
            XCTAssertNotNil(transaction.getMessage(second))
            XCTAssertEqual(ShadowDeletionTracking.statuses(transaction: transaction, peerId: peer).map(\.operationId), [pendingOperationId])
        }
        XCTAssertTrue(self.queuedShadowOperations(peer: peer).isEmpty)
    }

    func testAcknowledgementUsesExactRetainedCopyAndPreservesItInTerminalStatus() throws {
        let peer = self.seedPeer(4108)
        let id = self.messageId(peer, 1)
        self.storeMessage(id, text: "durable")
        let snapshot = try XCTUnwrap(self.expected(id))
        let operationId = UUID().uuidString
        XCTAssertEqual(self.commit(peer: peer, expected: [snapshot], prepared: [snapshot], operationId: operationId), operationId)

        self.fixture.transaction { transaction -> Void in
            let status = ShadowDeletionTracking.read(transaction: transaction, id: operationId)!
            XCTAssertTrue(ShadowDeletionTracking.retainedCopiesAreValid(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, status: status, batch: [id]))
            XCTAssertTrue(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, id: operationId, batch: [id], completedCount: 1))
            XCTAssertNil(transaction.getMessage(id))
            let finished = ShadowDeletionTracking.read(transaction: transaction, id: operationId)
            XCTAssertEqual(finished?.state, .confirmed)
            XCTAssertEqual(finished?.retainedMessages, [snapshot])
            XCTAssertTrue(ShadowDeletionTracking.retainedCopiesAreValid(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, status: try! XCTUnwrap(finished), batch: [id]))
        }
    }

    func testLegacyStatusWithoutRetainedCopyDecodesAndAllowsOnlyTextArchive() throws {
        struct LegacyStatus: Encodable {
            let operationId: String
            let peerId: PeerId
            let messageIds: [MessageId]
            let completedCount: Int64
            let state: String
        }

        let peer = self.seedPeer(4109)
        let id = self.messageId(peer, 1)
        self.storeMessage(id, text: "legacy text")
        let snapshot = try XCTUnwrap(self.expected(id))
        let operationId = UUID().uuidString
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([snapshot]))
            let old = LegacyStatus(operationId: operationId, peerId: peer, messageIds: [id], completedCount: 0, state: "pending")
            let entry = try! XCTUnwrap(CodableEntry(old))
            let decoded = try! XCTUnwrap(entry.get(ShadowDeletionStatus.self))
            XCTAssertNil(decoded.retainedMessages)
            XCTAssertTrue(ShadowDeletionTracking.retainedCopiesAreValid(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, status: decoded, batch: [id]))
        }
    }

    // MARK: - P0: no partial archive, status or operation on any rejection

    func testCommitRejectsMissingSuppressedAndCrossPeerSelections() throws {
        let peer = self.seedPeer(4120)
        let other = self.seedPeer(4121)
        let good = self.messageId(peer, 1)
        let suppressed = self.messageId(peer, 2)
        let missing = self.messageId(peer, 3)
        self.storeMessage(good)
        self.storeMessage(suppressed)
        let goodSnapshot = try XCTUnwrap(self.expected(good))
        let suppressedSnapshot = try XCTUnwrap(self.expected(suppressed))
        let missingSnapshot = SoftgramArchivedMessage(id: missing, stableId: 3, timestamp: self.baseDate, threadId: nil, authorId: peer, text: "gone", isIncoming: true, isNotificationPreview: false)
        self.fixture.transaction { SoftgramMessageArchive.suppress(suppressed, transaction: $0) }

        // A valid message beside an invalid one must not be committed alone.
        for bad in [suppressedSnapshot, missingSnapshot] {
            let operationId = UUID().uuidString
            XCTAssertNil(self.commit(peer: peer, expected: [goodSnapshot, bad], prepared: [goodSnapshot, bad], operationId: operationId))
            self.assertNoPartialCommit(peer: peer, id: good, operationId: operationId)
        }
        let operationId = UUID().uuidString
        XCTAssertNil(self.commit(peer: other, expected: [goodSnapshot], prepared: [goodSnapshot], operationId: operationId), "the snapshot belongs to another peer")
        self.assertNoPartialCommit(peer: other, id: good, operationId: operationId)
        XCTAssertNil(self.commit(peer: peer, expected: [goodSnapshot], prepared: [], operationId: UUID().uuidString), "prepared copies must match one to one")
        self.assertNoPartialCommit(peer: peer, id: good, operationId: UUID().uuidString)
    }

    func testCommitRejectsCopyProtectedSecretAndNonCloudSelections() throws {
        let peer = self.seedPeer(4122)
        let protectedId = self.messageId(peer, 1)
        let message = StoreMessage(id: protectedId, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming, .CopyProtected], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "protected", attributes: [], media: [])
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([message], location: .Random)
        }
        let protectedSnapshot = SoftgramArchivedMessage(id: protectedId, stableId: 1, timestamp: self.baseDate, threadId: nil, authorId: peer, text: "protected", isIncoming: true, isNotificationPreview: false)
        let operationId = UUID().uuidString
        XCTAssertNil(self.commit(peer: peer, expected: [protectedSnapshot], prepared: [protectedSnapshot], operationId: operationId))
        self.assertNoPartialCommit(peer: peer, id: protectedId, operationId: operationId)

        let secret = PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(4123))
        let secretSnapshot = SoftgramArchivedMessage(id: MessageId(peerId: secret, namespace: Namespaces.Message.Cloud, id: 1), stableId: 1, timestamp: self.baseDate, threadId: nil, authorId: secret, text: "secret", isIncoming: true, isNotificationPreview: false)
        XCTAssertNil(self.commit(peer: secret, expected: [secretSnapshot], prepared: [secretSnapshot]))
        let local = SoftgramArchivedMessage(id: MessageId(peerId: peer, namespace: Namespaces.Message.Local, id: 1), stableId: 1, timestamp: self.baseDate, threadId: nil, authorId: peer, text: "local", isIncoming: true, isNotificationPreview: false)
        XCTAssertNil(self.commit(peer: peer, expected: [local], prepared: [local]))
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(secret)))
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
        }
        XCTAssertTrue(self.queuedShadowOperations(peer: secret).isEmpty)
        XCTAssertTrue(self.queuedShadowOperations(peer: peer).isEmpty)
    }

    func testCommitRejectsUnknownInventoryAndDoesNotTouchIt() throws {
        let peer = self.seedPeer(4124)
        let id = self.messageId(peer, 1)
        self.storeMessage(id)
        let snapshot = try XCTUnwrap(self.expected(id))
        let damaged = CodableEntry(data: Data([1, 2, 3]))
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: damaged)
        }
        let operationId = UUID().uuidString
        XCTAssertNil(self.commit(peer: peer, expected: [snapshot], prepared: [snapshot], operationId: operationId))
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            XCTAssertNil(ShadowDeletionTracking.read(transaction: transaction, id: operationId))
            XCTAssertEqual(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id))?.data, damaged.data)
        }
        XCTAssertTrue(self.queuedShadowOperations(peer: peer).isEmpty)
    }

    func testCommitRejectsReusedOperationIdentifierAndMalformedIdentifier() throws {
        let peer = self.seedPeer(4125)
        let first = self.messageId(peer, 1)
        let second = self.messageId(peer, 2)
        self.storeMessage(first)
        self.storeMessage(second)
        let firstSnapshot = try XCTUnwrap(self.expected(first))
        let secondSnapshot = try XCTUnwrap(self.expected(second))
        let operationId = UUID().uuidString
        XCTAssertEqual(self.commit(peer: peer, expected: [firstSnapshot], prepared: [firstSnapshot], operationId: operationId), operationId)
        XCTAssertNil(self.commit(peer: peer, expected: [secondSnapshot], prepared: [secondSnapshot], operationId: operationId), "an operation ID identifies exactly one request")
        XCTAssertNil(self.commit(peer: peer, expected: [secondSnapshot], prepared: [secondSnapshot], operationId: "not-a-uuid"))
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: operationId)?.messageIds, [first])
            XCTAssertEqual(SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer))).map(\.id), [first])
        }
        XCTAssertEqual(self.queuedShadowOperations(peer: peer).count, 1)
    }

    func testRemainingPartOfAnEarlierOperationDoesNotBlockItsAcknowledgedMessages() throws {
        let peer = self.seedPeer(4126)
        let first = self.messageId(peer, 1)
        let second = self.messageId(peer, 2)
        self.storeMessage(second)
        let secondSnapshot = try XCTUnwrap(self.expected(second))
        self.fixture.transaction { transaction -> Void in
            // `first` is already confirmed in this operation; only `second` remains pending.
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: UUID().uuidString, peerId: peer, messageIds: [first, second], completedCount: 1, state: .pending))
        }
        XCTAssertNil(self.commit(peer: peer, expected: [secondSnapshot], prepared: [secondSnapshot]), "the unconfirmed remainder still overlaps")
        XCTAssertTrue(self.queuedShadowOperations(peer: peer).isEmpty)
    }
}
