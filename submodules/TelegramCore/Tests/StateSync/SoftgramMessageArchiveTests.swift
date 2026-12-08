import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramMessageArchiveTests: StateSyncTestCase {
    func testEvictionPlanRemovesOldestAndSkipsPinnedMessages() {
        let peer = self.seedPeer(688)
        let oldest = self.messageId(peer, 1)
        let pinned = self.messageId(peer, 2)
        let newest = self.messageId(peer, 3)
        let plan = softgramOldestFirstEviction([
            SoftgramEvictionCandidate(id: newest, timestamp: 30, bytes: 40, pinned: false),
            SoftgramEvictionCandidate(id: pinned, timestamp: 10, bytes: 20, pinned: true),
            SoftgramEvictionCandidate(id: oldest, timestamp: 20, bytes: 30, pinned: false)
        ], limit: 50)
        XCTAssertEqual(plan?.selected, [oldest, newest])
        XCTAssertEqual(plan?.remainingBytes, 20)
        XCTAssertEqual(plan?.reachedLimit, true)
        let protected = softgramOldestFirstEviction([SoftgramEvictionCandidate(id: pinned, timestamp: 10, bytes: 20, pinned: true)], limit: 10)
        XCTAssertEqual(protected?.selected, [])
        XCTAssertEqual(protected?.remainingBytes, 20)
        XCTAssertEqual(protected?.reachedLimit, false)
    }

    func testEvictionPlanRejectsDuplicateNegativeAndOverflowSizes() {
        let peer = self.seedPeer(687)
        let first = self.messageId(peer, 1)
        let second = self.messageId(peer, 2)
        let value = SoftgramEvictionCandidate(id: first, timestamp: 1, bytes: 1, pinned: false)
        XCTAssertNil(softgramOldestFirstEviction([value, value], limit: 0))
        XCTAssertNil(softgramOldestFirstEviction([SoftgramEvictionCandidate(id: first, timestamp: 1, bytes: -1, pinned: false)], limit: 0))
        XCTAssertNil(softgramOldestFirstEviction([SoftgramEvictionCandidate(id: first, timestamp: 1, bytes: Int64.max, pinned: false), SoftgramEvictionCandidate(id: second, timestamp: 2, bytes: 1, pinned: false)], limit: 0))
        XCTAssertNil(softgramOldestFirstEviction([], limit: -1))
    }

    func testShadowFileUsesIsolatedResourceWithoutChangingOriginal() throws {
        let peer = self.seedPeer(691)
        let message = self.messageId(peer, 1)
        let resource = LocalFileMediaResource(fileId: 123, size: 12)
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 123), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: 12, attributes: [], alternativeRepresentations: [])
        let isolated = try XCTUnwrap(SoftgramShadowMedia.isolatedMedia(file, messageId: message, generation: UUID().uuidString) as? TelegramMediaFile)
        XCTAssertNotEqual(isolated.resource.id, resource.id)
        XCTAssertEqual(file.resource.id, resource.id)
        XCTAssertEqual(isolated.size, file.size)
        XCTAssertEqual(isolated.mimeType, file.mimeType)
    }

    func testShadowMediaResourceIdsAreIsolatedByMessageAndGeneration() {
        let peer = self.seedPeer(693)
        let first = self.messageId(peer, 1)
        let second = self.messageId(peer, 2)
        let generation = UUID().uuidString
        let firstId = SoftgramShadowMedia.isolatedResourceId(messageId: first, generation: generation, resourceName: "resource")
        XCTAssertEqual(firstId, SoftgramShadowMedia.isolatedResourceId(messageId: first, generation: generation, resourceName: "resource"))
        XCTAssertNotEqual(firstId, SoftgramShadowMedia.isolatedResourceId(messageId: second, generation: generation, resourceName: "resource"))
        XCTAssertNotEqual(firstId, SoftgramShadowMedia.isolatedResourceId(messageId: first, generation: UUID().uuidString, resourceName: "resource"))
        XCTAssertNotEqual(firstId, SoftgramShadowMedia.isolatedResourceId(messageId: first, generation: generation, resourceName: "another"))
        XCTAssertNotEqual(firstId, MediaResourceId("resource"))
    }

    func testRemovingShadowMediaSuspendsItsIsolatedResourceOnly() throws {
        let peer = self.seedPeer(692)
        let id = self.messageId(peer, 1)
        let generation = UUID().uuidString
        let name = "cmVzb3VyY2U="
        let isolated = SoftgramShadowMedia.isolatedResourceId(messageId: id, generation: generation, resourceName: name)
        let live = MediaResourceId("resource")
        let mediaBox = self.fixture.postbox.mediaBox
        let directory = mediaBox.basePath + "-shadow/\(peer.toInt64())_\(id.namespace)_\(id.id).gen-" + generation
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try Data("archive".utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        mediaBox.storeResourceData(isolated, data: Data("archive".utf8), synchronous: true)
        mediaBox.storeResourceData(live, data: Data("live".utf8), synchronous: true)

        SoftgramShadowMedia.remove(messageId: id, generation: generation, mediaBox: mediaBox)
        XCTAssertTrue(mediaBox.isResourceStorageSuspended(isolated))
        XCTAssertFalse(mediaBox.isResourceStorageSuspended(live))
        XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(live).complete), Data("live".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
    }

    func testVerifiedMediaSizeExcludesTemporaryFilesAndRequiresDirectory() throws {
        let peerId = self.seedPeer(694)
        let id = self.messageId(peerId, 42)
        let mediaBox = self.fixture.postbox.mediaBox
        let directory = mediaBox.basePath + "-shadow/\(id.peerId.toInt64())_\(id.namespace)_\(id.id)"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        XCTAssertEqual(SoftgramShadowMedia.verifiedSize(messageId: id, mediaBox: mediaBox, requireDirectory: false), 0)
        XCTAssertNil(SoftgramShadowMedia.verifiedSize(messageId: id, mediaBox: mediaBox, requireDirectory: true))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 10).write(to: URL(fileURLWithPath: directory + "/resource"))
        try Data(repeating: 2, count: 20).write(to: URL(fileURLWithPath: directory + "/.stage-test"))
        try Data(repeating: 3, count: 30).write(to: URL(fileURLWithPath: directory + "/resource.shadowtmp"))
        XCTAssertEqual(SoftgramShadowMedia.verifiedSize(messageId: id, mediaBox: mediaBox, requireDirectory: true), 10)
    }

    func testMediaCaptureDoesNotHideIncompleteMergedAttachments() {
        // A complete earlier capture does not make an incomplete later capture complete.
        XCTAssertTrue(softgramMergedMediaIsIncomplete(hadRecords: true, wasIncomplete: false, captureIncomplete: true))
        // A later success cannot prove what was missing from an older partial capture.
        XCTAssertTrue(softgramMergedMediaIsIncomplete(hadRecords: true, wasIncomplete: true, captureIncomplete: false))
        // A new snapshot is marked incomplete while its first capture is pending.
        XCTAssertFalse(softgramMergedMediaIsIncomplete(hadRecords: false, wasIncomplete: true, captureIncomplete: false))
        XCTAssertFalse(softgramMergedMediaIsIncomplete(hadRecords: false, wasIncomplete: false, captureIncomplete: false))
    }

    func testMediaCaptureRejectsSupersededAndRemovedAttempt() {
        XCTAssertTrue(softgramMediaCaptureMatches(currentAttempt: "new", completedAttempt: "new"))
        XCTAssertFalse(softgramMediaCaptureMatches(currentAttempt: "new", completedAttempt: "old"))
        XCTAssertFalse(softgramMediaCaptureMatches(currentAttempt: nil, completedAttempt: "old"))
    }

    func testRemovingSyntheticArchiveOnlyDeletesItsOwnCopyAndDoesNotRearchive() {
        let peerId = self.seedPeer(697)
        let first = self.messageId(peerId, 20)
        let second = self.messageId(peerId, 21)
        let synthetic = MessageId(peerId: peerId, namespace: Namespaces.Message.SoftgramArchived, id: first.id)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([self.message(first, text: "first"), self.message(second, text: "second")], location: .Random)
            softgramArchiveReceivedDeletions(transaction: transaction, ids: [first, second])
            let stableId = transaction.getMessage(first)!.stableId
            _internal_softgramRemoveArchivedMessage(transaction: transaction, id: first, stableId: stableId)
            XCTAssertEqual(SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId))).count, 2, "real IDs must not trigger local copy removal")
            _internal_softgramRemoveArchivedMessage(transaction: transaction, id: synthetic, stableId: stableId)
            XCTAssertNotNil(transaction.getMessage(first), "removing the local archive must not delete the live message")
            softgramArchiveReceivedDeletions(transaction: transaction, ids: [first])
            let entries = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
            XCTAssertEqual(entries.map(\.id), [second])
            XCTAssertTrue(SoftgramMessageArchive.isSuppressed(first, transaction: transaction))
            XCTAssertFalse(SoftgramMessageArchive.isSuppressed(second, transaction: transaction))
        }
    }

    func testShadowDeletionProgressAndTerminalStatusPersist() {
        let peerId = self.seedPeer(698)
        let ids = (1 ... 101).map { self.messageId(peerId, Int32($0)) }
        self.fixture.transaction { transaction -> Void in
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: "attempt-a", peerId: peerId, messageIds: ids, completedCount: 0, state: .pending))
            ShadowDeletionTracking.update(transaction: transaction, id: "attempt-a", completedCount: 100, state: .pending)
        }
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: "attempt-a")?.completedCount, 100)
            ShadowDeletionTracking.update(transaction: transaction, id: "attempt-a", state: .failed)
            // A late duplicate response must not turn a failure into a confirmation.
            ShadowDeletionTracking.update(transaction: transaction, id: "attempt-a", completedCount: 101, state: .confirmed)
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: "attempt-a")?.state, .failed)
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: "attempt-a")?.completedCount, 100)
            XCTAssertNil(ShadowDeletionTracking.read(transaction: transaction, id: "attempt-b"))
        }
    }

    func testShadowDeletionAcknowledgementRejectsWrongBatch() {
        let peerId = self.seedPeer(696)
        let first = self.messageId(peerId, 1)
        let second = self.messageId(peerId, 2)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([self.message(first, text: "one"), self.message(second, text: "two")], location: .Random)
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: "batch", peerId: peerId, messageIds: [first, second], completedCount: 0, state: .pending))
            XCTAssertFalse(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, id: "batch", batch: [second], completedCount: 1))
            XCTAssertNotNil(transaction.getMessage(first))
            XCTAssertNotNil(transaction.getMessage(second))
            XCTAssertTrue(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, id: "batch", batch: [first], completedCount: 1))
            XCTAssertNil(transaction.getMessage(first))
            XCTAssertNotNil(transaction.getMessage(second))
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: "batch")?.state, .pending)
            XCTAssertTrue(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, id: "batch", batch: [second], completedCount: 2))
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: "batch")?.state, .confirmed)
        }
    }

    func testClearIndexedTextArchiveOnlyRemovesSelectedPeerAndOlderRecords() {
        let peer = self.seedPeer(695)
        let otherPeer = self.seedPeer(696)
        let oldId = self.messageId(peer, 1)
        let newId = self.messageId(peer, 2)
        let otherId = self.messageId(otherPeer, 3)
        self.fixture.transaction { transaction -> Void in
            for (id, time) in [(oldId, self.baseDate), (newId, self.baseDate + 10), (otherId, self.baseDate)] {
                let record = SoftgramArchivedMessage(id: id, stableId: 1, timestamp: time, threadId: nil, authorId: id.peerId, text: "saved", isIncoming: true, isNotificationPreview: false)
                let key = SoftgramMessageArchive.deletedKey(id.peerId)
                var records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
                records.append(record)
                transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(records))
                SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: id.peerId, messages: records)
                let revisions = [SoftgramMessageRevision(text: "before edit", timestamp: time)]
                transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords(revisions))
                SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: id, timestamp: time, revisions: revisions)
            }
            softgramClearIndexedTextArchive(transaction: transaction, peerId: peer, before: self.baseDate + 5)
            XCTAssertEqual(SoftgramArchiveIndex.entries(transaction: transaction, peerId: peer).map(\.messageId), [newId])
            XCTAssertEqual(SoftgramArchiveIndex.entries(transaction: transaction, peerId: otherPeer).map(\.messageId), [otherId])
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(oldId)))
            XCTAssertNotNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(newId)))
            XCTAssertEqual(SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer))).map(\.id), [newId])
        }
    }

    func testArchiveIndexTracksBothKindsAndRemovesEmptyPeers() {
        let peerId = self.seedPeer(699)
        let id = self.messageId(peerId, 17)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([self.message(id, text: "original")], location: .Random)
            guard let message = transaction.getMessage(id) else { XCTFail("missing fixture message"); return }
            let archived = SoftgramArchivedMessage(message: message)
            SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peerId, messages: [archived])
            SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: id, timestamp: message.timestamp, revisions: [SoftgramMessageRevision(text: "older", timestamp: message.timestamp)])
        }
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(SoftgramArchiveIndex.peerIds(transaction: transaction), [peerId])
            let entries = SoftgramArchiveIndex.entries(transaction: transaction, peerId: peerId)
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.messageId, id)
            XCTAssertGreaterThan(entries.first?.deletedBytes ?? 0, 0)
            XCTAssertGreaterThan(entries.first?.revisionBytes ?? 0, 0)
            SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peerId, messages: [])
            XCTAssertEqual(SoftgramArchiveIndex.entries(transaction: transaction, peerId: peerId).first?.deletedBytes, 0)
            SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: id, timestamp: self.baseDate, revisions: [])
            XCTAssertTrue(SoftgramArchiveIndex.entries(transaction: transaction, peerId: peerId).isEmpty)
            XCTAssertTrue(SoftgramArchiveIndex.peerIds(transaction: transaction).isEmpty)
        }
    }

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

    func testNotificationDeletionCapturesFilesBeforeCachePurge() throws {
        let peerId = self.seedPeer(706)
        let mediaBox = self.fixture.postbox.mediaBox
        for number in 1 ... 4 {
            let id = self.messageId(peerId, Int32(number))
            let payload = Data("attachment-\(number)".utf8)
            let resource = LocalFileMediaResource(fileId: Int64(70600 + number), size: Int64(payload.count))
            let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: Int64(number)), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: Int64(payload.count), attributes: [], alternativeRepresentations: [])
            let caption = number.isMultiple(of: 2) ? "caption" : ""
            let flags: StoreMessageFlags = number <= 2 ? [.Incoming] : []
            mediaBox.storeResourceData(resource.id, data: payload, synchronous: true)
            self.fixture.transaction { transaction -> Void in
                let message = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: flags, tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peerId, text: caption, attributes: [], media: [file])
                let _ = transaction.addMessages([message], location: .Random)
                _internal_softgramArchiveNotifiedDeletions(transaction: transaction, ids: [id], postbox: self.fixture.postbox)
                _internal_deleteMessages(transaction: transaction, mediaBox: mediaBox, ids: [id], deleteMedia: true)
            }
            // Queue forced cache cleanup immediately after the notification transaction. Staging
            // must retain the original bytes before this purge, even if copying finishes later.
            let _ = self.fixture.wait(mediaBox.removeCachedResources([resource.id], force: true))
            XCTAssertFalse(FileManager.default.fileExists(atPath: mediaBox.storePathsForId(resource.id).complete))
            self.fixture.eventually {
                self.fixture.transaction { transaction in
                    let records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
                    return records.contains { $0.id == id && !$0.mediaRecords.isEmpty && $0.mediaCaptureId == nil }
                } ?? false
            }
            let saved = try XCTUnwrap(self.fixture.transaction { transaction in
                SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId))).first { $0.id == id }
            } ?? nil)
            XCTAssertEqual(saved.text, caption)
            XCTAssertEqual(saved.isIncoming, flags.contains(.Incoming))
            XCTAssertFalse(saved.isMediaIncomplete)
            XCTAssertNil(self.fixture.message(id))
            SoftgramShadowMedia.restore(message: saved, mediaBox: mediaBox)
            let savedFile = try XCTUnwrap(saved.media.first as? TelegramMediaFile)
            XCTAssertNotEqual(savedFile.resource.id, resource.id)
            XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(savedFile.resource.id).complete), payload)
        }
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
        XCTAssertEqual(archived?.first?.isNotificationPreview, true)
        XCTAssertNil(self.fixture.message(id))
    }

    func testNotificationDeletionWaitsUntilPeerIsAvailable() {
        let peerId = StateSyncFixture.userPeerId(703)
        let id = self.messageId(peerId, 43)
        self.fixture.transaction { transaction -> Void in
            _internal_softgramRememberNotifiedMessage(transaction: transaction, id: id, threadId: nil, text: "partial preview")
            _internal_softgramArchiveNotifiedDeletions(transaction: transaction, ids: [id])
        }
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peerId, firstName: "Peer")])
        self.fixture.transaction { transaction -> Void in
            softgramRestorePendingNotifiedMessages(transaction: transaction, peerId: peerId)
        }
        let archived = self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
        }
        XCTAssertEqual(archived?.map(\.text), ["partial preview"])
        XCTAssertEqual(archived?.first?.isNotificationPreview, true)
        XCTAssertNil(self.fixture.message(id))
    }

    func testBulkClearKeepsNotificationSnapshotForPendingDeletion() {
        let peerId = StateSyncFixture.userPeerId(705)
        let id = self.messageId(peerId, 44)
        self.fixture.transaction { transaction -> Void in
            _internal_softgramRememberNotifiedMessage(transaction: transaction, id: id, threadId: nil, text: "pending preview")
            _internal_softgramArchiveNotifiedDeletions(transaction: transaction, ids: [id])
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: "pending-preview", peerId: peerId, messageIds: [id], completedCount: 0, state: .pending))
            softgramClearIndexedTextArchive(transaction: transaction, peerId: peerId, before: nil)
        }
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: peerId, firstName: "Peer")])
        self.fixture.transaction { transaction -> Void in
            softgramRestorePendingNotifiedMessages(transaction: transaction, peerId: peerId)
        }
        let archived = self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
        }
        XCTAssertEqual(archived?.map(\.text), ["pending preview"])
    }

    func testFirstEditInOriginalSecondIsCapturedButAmbiguousOlderEditsAreNot() {
        let peerId = self.seedPeer(704)
        let id = self.messageId(peerId, 51)
        let first = self.message(id, text: "first")
        let second = self.message(id, text: "second", editDate: self.baseDate)
        let ambiguous = self.message(id, text: "ambiguous", editDate: self.baseDate)
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([first], location: .Random)
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: second)
                return .update(second)
            }
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: ambiguous)
                return .skip
            }
        }
        let revisions = self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
        }
        XCTAssertEqual(revisions?.map(\.text), ["first"])
    }

    func testOutgoingEditPreservesPreviousTextAndRejectsChangedDirection() {
        let peerId = self.seedPeer(706)
        let id = self.messageId(peerId, 52)
        let original = self.message(id, text: "original", flags: [])
        let edited = self.message(id, text: "edited", editDate: self.baseDate + 1, flags: [])
        let mismatched = self.message(id, text: "mismatch", editDate: self.baseDate + 2, flags: [.Incoming])
        self.fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([original], location: .Random)
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: edited)
                return .update(edited)
            }
            transaction.updateMessage(id) { previous in
                softgramArchivePreviousVersion(transaction: transaction, previous: previous, replacement: mismatched)
                return .skip
            }
        }
        let revisions = self.fixture.transaction { transaction in
            SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
        }
        XCTAssertEqual(revisions?.map(\.text), ["original"])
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
        let previous = try XCTUnwrap(self.fixture.transaction { transaction -> [Message]? in
            let _ = transaction.addMessages(messages, location: .Random)
            guard let ordinaryMessage = transaction.getMessage(ordinary), let outgoingMessage = transaction.getMessage(outgoing) else {
                return nil
            }
            return [ordinaryMessage, outgoingMessage]
        } ?? nil)

        self.fixture.transaction { transaction -> Void in
            let _ = deleteStoredMessagesAsReceivedDeletion(transaction: transaction, mediaBox: mediaBox, ids: ids)
            let _ = deleteStoredMessagesAsReceivedDeletion(transaction: transaction, mediaBox: mediaBox, ids: ids)
        }

        let archived = self.fixture.transaction { transaction in
            return SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
        }
        XCTAssertEqual(archived, previous.map { SoftgramArchivedMessage(message: $0) })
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
