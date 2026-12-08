import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveMaintenanceTests: StateSyncTestCase {
    private func archived(_ id: MessageId, timestamp: Int32, text: String = "saved", generation: String? = nil, captureId: String? = nil) -> SoftgramArchivedMessage {
        let value = SoftgramArchivedMessage(id: id, stableId: UInt32(id.id), timestamp: timestamp, threadId: nil, authorId: id.peerId, text: text, isIncoming: true, isNotificationPreview: false)
        return value.withMediaRecords([], incomplete: captureId != nil, mediaCaptureId: captureId, mediaStorageGeneration: generation)
    }

    private func writeGeneration(_ generation: String, for id: MessageId) throws {
        let path = self.fixture.postbox.mediaBox.basePath + "-shadow/\(id.peerId.toInt64())_\(id.namespace)_\(id.id).gen-\(generation)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try Data("saved".utf8).write(to: URL(fileURLWithPath: path + "/data"))
    }

    func testInventoryRemovalFindsUnindexedDeletedAndRevisionOnlyRecords() throws {
        let peer = StateSyncFixture.userPeerId(941)
        let otherPeer = StateSyncFixture.userPeerId(942)
        let deletedId = self.messageId(peer, 10)
        let revisionOnlyId = self.messageId(peer, 11)
        let laterId = self.messageId(peer, 12)
        let otherId = self.messageId(otherPeer, 13)
        let deletedGeneration = UUID().uuidString
        let revisionGeneration = UUID().uuidString
        let revisionOnlyGeneration = UUID().uuidString
        try self.writeGeneration(deletedGeneration, for: deletedId)
        try self.writeGeneration(revisionGeneration, for: deletedId)
        try self.writeGeneration(revisionOnlyGeneration, for: revisionOnlyId)

        let deleted = self.archived(deletedId, timestamp: 100, generation: deletedGeneration)
        let later = self.archived(laterId, timestamp: 300)
        let other = self.archived(otherId, timestamp: 90)
        let oldRevisionSnapshot = self.archived(deletedId, timestamp: 110, text: "older caption", generation: revisionGeneration)
        let revisionOnlySnapshot = self.archived(revisionOnlyId, timestamp: 150, generation: revisionOnlyGeneration)
        let revisions = [SoftgramMessageRevision(text: "older caption", timestamp: 110, snapshot: oldRevisionSnapshot, revisionId: "old")]
        let revisionOnly = [SoftgramMessageRevision(text: "revision only", timestamp: 150, snapshot: revisionOnlySnapshot, revisionId: "only")]

        self.fixture.transaction { transaction -> Void in
            let live = StoreMessage(id: deletedId, customStableId: 7, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: 100, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "still live", attributes: [], media: [])
            let _ = transaction.addMessages([live], location: .Random)
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([deleted, later]))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(otherPeer), entry: SoftgramMessageArchive.encodeRecords([other]))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(deletedId), entry: SoftgramMessageArchive.encodeRecords(revisions))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(revisionOnlyId), entry: SoftgramMessageArchive.encodeRecords(revisionOnly))
            XCTAssertTrue(SoftgramArchiveIndex.peerIds(transaction: transaction).isEmpty, "fixture must remain unindexed before inventory")
        }

        let references = self.fixture.transaction { transaction -> [SoftgramShadowMediaReference] in
            guard let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox) else {
                XCTFail("legacy archive inventory failed")
                return []
            }
            XCTAssertEqual(Set(inventory.candidates.map(\.id)), Set([deletedId, revisionOnlyId, laterId, otherId]))
            let selectedForPeerAndDate = Set(inventory.candidates.filter { $0.id.peerId == peer && $0.timestamp < 200 }.map(\.id))
            XCTAssertEqual(selectedForPeerAndDate, Set([deletedId, revisionOnlyId]))
            return softgramRemoveInventoryRecords(transaction: transaction, inventory: inventory, selected: selectedForPeerAndDate)
        } ?? []

        XCTAssertEqual(Set(references.map(\.messageId)), Set([deletedId, revisionOnlyId]))
        XCTAssertEqual(Set(references.filter { $0.messageId == deletedId }.compactMap(\.generation)), Set([deletedGeneration, revisionGeneration]))
        XCTAssertEqual(Set(references.filter { $0.messageId == revisionOnlyId }.compactMap(\.generation)), Set([revisionOnlyGeneration]))
        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: references))
        self.fixture.transaction { transaction -> Void in
            let remainingDeleted = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            XCTAssertEqual(remainingDeleted.map(\.id), [laterId])
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(deletedId)))
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(revisionOnlyId)))
            XCTAssertEqual(transaction.getMessage(deletedId)?.text, "still live", "archive maintenance must not remove live history")
            let other = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(otherPeer)))
            XCTAssertEqual(other.map(\.id), [otherId])
        }
    }

    func testMediaOnlyRemovalPreservesTextAndRevisionMetadataAndReturnsEveryGeneration() throws {
        let peer = StateSyncFixture.userPeerId(943)
        let id = self.messageId(peer, 20)
        let deletedGeneration = UUID().uuidString
        let revisionGeneration = UUID().uuidString
        try self.writeGeneration(deletedGeneration, for: id)
        try self.writeGeneration(revisionGeneration, for: id)
        let deleted = self.archived(id, timestamp: 200, text: "deleted caption", generation: deletedGeneration)
        let snapshot = self.archived(id, timestamp: 190, text: "earlier caption", generation: revisionGeneration)
        let revision = SoftgramMessageRevision(text: "earlier caption", timestamp: 190, snapshot: snapshot, revisionId: "keep-this-id")
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([deleted]))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords([revision]))
        }

        let references = self.fixture.transaction { transaction -> [SoftgramShadowMediaReference] in
            guard let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox) else { XCTFail("inventory failed"); return [] }
            return softgramRemoveInventoryRecords(transaction: transaction, inventory: inventory, selected: [id], mediaOnly: true)
        } ?? []
        XCTAssertEqual(Set(references.compactMap(\.generation)), Set([deletedGeneration, revisionGeneration]))
        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: references))
        self.fixture.transaction { transaction -> Void in
            let retainedDeleted = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            XCTAssertEqual(retainedDeleted.count, 1)
            XCTAssertEqual(retainedDeleted[0].text, "deleted caption")
            XCTAssertTrue(retainedDeleted[0].mediaRecords.isEmpty)
            XCTAssertEqual(retainedDeleted[0].mediaStorageGeneration, deletedGeneration)
            XCTAssertTrue(retainedDeleted[0].mediaRemoved)
            let retainedRevisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            XCTAssertEqual(retainedRevisions.map(\.text), ["earlier caption"])
            XCTAssertEqual(retainedRevisions.map(\.timestamp), [190])
            XCTAssertEqual(retainedRevisions.map(\.revisionId), ["keep-this-id"])
            XCTAssertEqual(retainedRevisions[0].snapshot?.text, "earlier caption")
            XCTAssertEqual(retainedRevisions[0].snapshot?.mediaStorageGeneration, revisionGeneration)
            XCTAssertEqual(retainedRevisions[0].snapshot?.mediaRemoved, true)
            XCTAssertNil(retainedRevisions[0].snapshot?.mediaCaptureId)
        }
    }

    func testLimitZeroRemovesOldestUnpinnedAndRetainsPendingAndOrphanedData() throws {
        let peer = StateSyncFixture.userPeerId(944)
        let oldId = self.messageId(peer, 30)
        let newerId = self.messageId(peer, 33)
        let captureId = self.messageId(peer, 31)
        let pendingDeleteId = self.messageId(peer, 32)
        let oldGeneration = UUID().uuidString
        let newerGeneration = UUID().uuidString
        let captureGeneration = UUID().uuidString
        let deleteGeneration = UUID().uuidString
        try self.writeGeneration(oldGeneration, for: oldId)
        try self.writeGeneration(newerGeneration, for: newerId)
        try self.writeGeneration(captureGeneration, for: captureId)
        try self.writeGeneration(deleteGeneration, for: pendingDeleteId)
        let orphanPath = self.fixture.postbox.mediaBox.basePath + "-shadow/orphan-maintenance-test"
        try FileManager.default.createDirectory(atPath: orphanPath, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: URL(fileURLWithPath: orphanPath + "/data"))
        defer { try? FileManager.default.removeItem(atPath: self.fixture.postbox.mediaBox.basePath + "-shadow") }

        let records = [
            self.archived(oldId, timestamp: 10, generation: oldGeneration),
            self.archived(newerId, timestamp: 15, generation: newerGeneration),
            self.archived(captureId, timestamp: 20, generation: captureGeneration, captureId: "capture-in-flight"),
            self.archived(pendingDeleteId, timestamp: 30, generation: deleteGeneration)
        ]
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords(records))
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: "delete-in-flight", peerId: peer, messageIds: [pendingDeleteId], completedCount: 0, state: .pending))
        }

        self.fixture.transaction { transaction -> Void in
            let refs = softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: nil)
            XCTAssertTrue(refs.isEmpty)
            XCTAssertEqual(SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer))).count, 4)
        }
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0).isEmpty, "an in-flight capture pauses archive eviction")
            let key = SoftgramMessageArchive.deletedKey(peer)
            let current = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
            let completed = current.map { $0.id == captureId ? $0.withMediaRecords([], incomplete: true, mediaStorageGeneration: captureGeneration) : $0 }
            transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(completed))
        }
        let oldRemoved = self.fixture.transaction { transaction -> [SoftgramShadowMediaReference] in
            guard let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox),
                  let oldCandidate = inventory.candidates.first(where: { $0.id == oldId }) else { XCTFail("inventory omitted oldest candidate"); return [] }
            let retainAfterOldest = inventory.retainedBytes + inventory.candidates.filter { $0.id != oldId }.reduce(Int64(0)) { $0 + $1.bytes }
            XCTAssertGreaterThan(oldCandidate.bytes, 0)
            return softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: retainAfterOldest)
        } ?? []
        XCTAssertEqual(Set(oldRemoved.map(\.messageId)), [oldId])
        XCTAssertEqual(Set(oldRemoved.compactMap(\.generation)), [oldGeneration])
        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: oldRemoved))
        let zeroLimitRemoved = self.fixture.transaction { transaction -> [SoftgramShadowMediaReference] in
            return softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0)
        } ?? []
        XCTAssertEqual(Set(zeroLimitRemoved.map(\.messageId)), Set([newerId, captureId]))
        XCTAssertEqual(Set(zeroLimitRemoved.compactMap(\.generation)), Set([newerGeneration, captureGeneration]))
        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: zeroLimitRemoved))
        self.fixture.transaction { transaction -> Void in
            let retained = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            XCTAssertEqual(Set(retained.map(\.id)), Set([pendingDeleteId]))
            XCTAssertTrue(retained.allSatisfy { $0.mediaStorageGeneration != nil })
            XCTAssertGreaterThanOrEqual(try! XCTUnwrap(SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox)).retainedBytes, Int64("orphan".utf8.count))
        }
    }

    func testMalformedInventoryMakesLimitEnforcementFailClosed() throws {
        let peer = StateSyncFixture.userPeerId(945)
        let id = self.messageId(peer, 40)
        let generation = UUID().uuidString
        try self.writeGeneration(generation, for: id)
        let record = self.archived(id, timestamp: 40, generation: generation)
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([record]))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: CodableEntry(data: Data([1, 2, 3])))
            XCTAssertNil(SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox))
            XCTAssertTrue(softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0).isEmpty)
            XCTAssertNotNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
        }
    }

    func testCleanupJournalSurvivesFailedUnlinkAndPausesAnotherBatch() {
        let id = self.messageId(StateSyncFixture.userPeerId(946), 50)
        let reference = SoftgramShadowMediaReference(messageId: id, generation: "invalid-generation")
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramArchiveCleanup.register(transaction: transaction, references: [reference]))
            XCTAssertEqual(SoftgramArchiveCleanup.pending(transaction: transaction), [reference])
            XCTAssertTrue(softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0).isEmpty)
        }
        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: [reference]))
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(SoftgramArchiveCleanup.pending(transaction: transaction), [reference], "an unremovable generation must stay journaled for retry")
            XCTAssertTrue(softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0).isEmpty)
        }
    }

    func testRemovingRevisionDoesNotUnlinkGenerationSharedWithDeletedCopy() throws {
        let peer = StateSyncFixture.userPeerId(947)
        let id = self.messageId(peer, 60)
        let generation = UUID().uuidString
        try self.writeGeneration(generation, for: id)
        let deleted = self.archived(id, timestamp: 60, text: "deleted", generation: generation)
        let snapshot = self.archived(id, timestamp: 50, text: "revision", generation: generation)
        let revision = SoftgramMessageRevision(text: "revision", timestamp: 50, snapshot: snapshot, revisionId: "shared-generation")
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([deleted]))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords([revision]))
        }

        let references = self.fixture.transaction { transaction -> [SoftgramShadowMediaReference] in
            return _internal_softgramRemoveMessageRevisions(transaction: transaction, id: id)
        } ?? []
        XCTAssertTrue(references.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.fixture.postbox.mediaBox.basePath + "-shadow/\(peer.toInt64())_\(id.namespace)_\(id.id).gen-\(generation)"))
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramArchiveCleanup.pending(transaction: transaction)?.isEmpty ?? false)
            XCTAssertNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            let remainingDeleted = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            XCTAssertEqual(remainingDeleted.map(\.id), [id])
        }
    }

    func testManagedArchiveStartupRecoversJournalBeforeApplyingLimit() throws {
        let savedLimit = ShadowStorageSettings.limitGigabytes
        defer { ShadowStorageSettings.setLimitGigabytes(savedLimit) }
        ShadowStorageSettings.setLimitGigabytes(1)

        let peer = StateSyncFixture.userPeerId(948)
        let id = self.messageId(peer, 70)
        let generation = UUID().uuidString
        let directory = self.fixture.postbox.mediaBox.basePath + "-shadow/\(peer.toInt64())_\(id.namespace)_\(id.id).gen-\(generation)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let sparsePath = directory + "/sparse"
        FileManager.default.createFile(atPath: sparsePath, contents: nil)
        let sparseFile = try FileHandle(forWritingTo: URL(fileURLWithPath: sparsePath))
        try sparseFile.truncate(atOffset: 1_000_000_001)
        try sparseFile.close()

        let record = self.archived(id, timestamp: 70, generation: generation)
        let recoveryReference = SoftgramShadowMediaReference(messageId: self.messageId(peer, 71), generation: UUID().uuidString)
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([record]))
            SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peer, messages: [record])
            XCTAssertTrue(SoftgramArchiveCleanup.register(transaction: transaction, references: [recoveryReference]))
        }

        let disposable = managedSoftgramArchiveStorage(postbox: self.fixture.postbox).start()
        defer { disposable.dispose() }
        // Step F1: the journal is still recovered first, but there is no global limit any more, so the saved copy that
        // exceeds the (legacy) 1 GB preference is NOT evicted automatically.
        self.fixture.eventually(timeout: 20.0) {
            return self.fixture.transaction { transaction -> Bool in
                return SoftgramArchiveCleanup.pending(transaction: transaction)?.isEmpty == true
            } ?? false
        }
        self.fixture.transaction { transaction -> Void in
            XCTAssertNotNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory))
    }

    func testDanglingGenerationSymlinkRemainsJournaledDuringRecovery() throws {
        let peer = StateSyncFixture.userPeerId(949)
        let id = self.messageId(peer, 80)
        let generation = UUID().uuidString
        let root = self.fixture.postbox.mediaBox.basePath + "-shadow"
        let link = root + "/\(peer.toInt64())_\(id.namespace)_\(id.id).gen-\(generation)"
        let missingTarget = root + "/missing-target"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: missingTarget)
        let reference = SoftgramShadowMediaReference(messageId: id, generation: generation)
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramArchiveCleanup.register(transaction: transaction, references: [reference]))
        }

        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: [reference]))
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(SoftgramArchiveCleanup.pending(transaction: transaction), [reference])
            XCTAssertTrue(softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0).isEmpty)
        }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link)[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingTarget))
    }
    func testSingleRemovalUnlinksLegacyRevisionAndDeletedGeneration() throws {
        let peer = StateSyncFixture.userPeerId(950)
        let id = self.messageId(peer, 81)
        let generation = UUID().uuidString
        let root = self.fixture.postbox.mediaBox.basePath + "-shadow"
        let legacyPath = root + "/\(peer.toInt64())_\(id.namespace)_\(id.id)"
        let generationPath = legacyPath + ".gen-" + generation
        try self.writeGeneration(generation, for: id)
        try FileManager.default.createDirectory(atPath: legacyPath, withIntermediateDirectories: true)
        try Data("legacy".utf8).write(to: URL(fileURLWithPath: legacyPath + "/data"))
        let resource = LocalFileMediaResource(fileId: 950, size: 6)
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 950), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: 6, attributes: [], alternativeRepresentations: [])
        let media = try XCTUnwrap(SoftgramArchivedMedia(file))
        let deleted = self.archived(id, timestamp: 100, generation: generation)
        let snapshot = self.archived(id, timestamp: 90).withMediaRecords([media], incomplete: false)
        let revision = SoftgramMessageRevision(text: "legacy", timestamp: 90, snapshot: snapshot, revisionId: "legacy")
        let syntheticId = MessageId(peerId: peer, namespace: Namespaces.Message.SoftgramArchived, id: id.id)
        let reference = try XCTUnwrap(self.fixture.transaction { transaction -> SoftgramShadowMediaReference? in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([deleted]))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords([revision]))
            return _internal_softgramRemoveArchivedMessage(transaction: transaction, id: syntheticId, stableId: deleted.stableId)
        } ?? nil)
        XCTAssertEqual(Set(reference.generations), Set([generation, nil]))
        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: [reference]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: generationPath))
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(SoftgramArchiveCleanup.pending(transaction: transaction), [])
        }
    }

    func testSingleTextOnlyRemovalPreservesUnownedLegacyDirectory() throws {
        let peer = StateSyncFixture.userPeerId(951)
        let id = self.messageId(peer, 82)
        let legacyPath = self.fixture.postbox.mediaBox.basePath + "-shadow/\(peer.toInt64())_\(id.namespace)_\(id.id)"
        try FileManager.default.createDirectory(atPath: legacyPath, withIntermediateDirectories: true)
        try Data("unowned".utf8).write(to: URL(fileURLWithPath: legacyPath + "/data"))
        let deleted = self.archived(id, timestamp: 100)
        let syntheticId = MessageId(peerId: peer, namespace: Namespaces.Message.SoftgramArchived, id: id.id)
        let reference = try XCTUnwrap(self.fixture.transaction { transaction -> SoftgramShadowMediaReference? in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([deleted]))
            return _internal_softgramRemoveArchivedMessage(transaction: transaction, id: syntheticId, stableId: deleted.stableId)
        } ?? nil)
        XCTAssertEqual(reference.generationIsOwned, false)
        XCTAssertTrue(reference.generations.isEmpty)
        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: [reference]))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: legacyPath + "/data")), Data("unowned".utf8))
        self.fixture.transaction { transaction -> Void in
            XCTAssertEqual(SoftgramArchiveCleanup.pending(transaction: transaction), [])
        }
    }

    func testAutomaticEditOnlyEvictionKeepsFutureEditsEnabled() {
        let peer = StateSyncFixture.userPeerId(952)
        let automaticId = self.messageId(peer, 83)
        let manualId = self.messageId(peer, 84)
        self.fixture.transaction { transaction -> Void in
            for id in [automaticId, manualId] {
                let revision = SoftgramMessageRevision(text: "previous", timestamp: 100)
                transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords([revision]))
            }
            guard let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox) else { return XCTFail("inventory failed") }
            _ = softgramRemoveInventoryRecords(transaction: transaction, inventory: inventory, selected: [automaticId], automatic: true)
            XCTAssertFalse(SoftgramMessageArchive.isSuppressed(automaticId, transaction: transaction))
            guard let updated = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox) else { return XCTFail("inventory failed") }
            _ = softgramRemoveInventoryRecords(transaction: transaction, inventory: updated, selected: [manualId])
            XCTAssertTrue(SoftgramMessageArchive.isSuppressed(manualId, transaction: transaction))
        }
    }

    func testMediaOnlyClearDoesNotRestoreLegacyCacheOrInlineMedia() throws {
        let peer = StateSyncFixture.userPeerId(953)
        let id = self.messageId(peer, 85)
        let mediaBox = self.fixture.postbox.mediaBox
        let payload = Data("legacy bytes".utf8)
        let resource = LocalFileMediaResource(fileId: 953, size: Int64(payload.count))
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 953), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: Data([1, 2, 3]), mimeType: "application/octet-stream", size: Int64(payload.count), attributes: [], alternativeRepresentations: [])
        let entities = TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0 ..< 1, type: .CustomEmoji(stickerPack: nil, fileId: 953)), MessageTextEntity(range: 1 ..< 2, type: .Bold)])
        let live = StoreMessage(id: id, customStableId: 85, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: 100, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: peer, text: "xy", attributes: [entities], media: [file])
        let source = try XCTUnwrap(self.fixture.transaction { transaction -> Message? in
            transaction.storeMediaIfNotPresent(media: file)
            let _ = transaction.addMessages([live], location: .Random)
            return transaction.getMessage(id)
        } ?? nil)
        XCTAssertNotNil(source.associatedMedia[file.fileId])
        let generation = UUID().uuidString
        try self.writeGeneration(generation, for: id)
        let legacy = mediaBox.basePath + "-shadow/\(peer.toInt64())_\(id.namespace)_\(id.id)"
        try FileManager.default.createDirectory(atPath: legacy, withIntermediateDirectories: true)
        let name = Data(resource.id.stringRepresentation.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        try payload.write(to: URL(fileURLWithPath: legacy + "/" + name))
        let legacyId = SoftgramShadowMedia.isolatedResourceId(messageId: id, generation: nil, resourceName: name)
        mediaBox.storeResourceData(legacyId, data: payload, synchronous: true)
        let archivedMedia = try XCTUnwrap(SoftgramArchivedMedia(file))
        let original: SoftgramArchivedMessage = SoftgramArchivedMessage(message: source, mediaRecords: [archivedMedia]).withMediaRecords([archivedMedia], incomplete: false, mediaStorageGeneration: generation)
        let revision = SoftgramMessageRevision(text: "xy", timestamp: 100, snapshot: original, revisionId: "with-inline")
        let removed = self.fixture.transaction { transaction -> [SoftgramShadowMediaReference] in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords([original]))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords([revision]))
            guard let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: mediaBox) else { XCTFail("inventory failed"); return [] }
            return softgramRemoveInventoryRecords(transaction: transaction, inventory: inventory, selected: [id], mediaOnly: true)
        } ?? []
        _ = self.fixture.wait(SoftgramArchiveCleanup.finish(postbox: self.fixture.postbox, references: removed))
        let cleared = try XCTUnwrap(self.fixture.transaction { transaction -> SoftgramArchivedMessage? in
            let saved = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            let revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id)))
            XCTAssertEqual(revisions.first?.snapshot?.mediaRemoved, true)
            return saved.first
        } ?? nil)
        XCTAssertTrue(cleared.mediaRemoved)
        XCTAssertEqual(cleared.mediaStorageGeneration, generation)
        XCTAssertNil(cleared.mediaDescriptors)
        XCTAssertFalse(cleared.metadata?.hasAssociatedMedia ?? true)
        XCTAssertFalse(cleared.hasSavedMedia)
        XCTAssertFalse(cleared.hasMediaAttachment)
        XCTAssertTrue(cleared.media.isEmpty)
        let rendered = cleared.restoredMessage()
        XCTAssertEqual(rendered.text, "xy")
        XCTAssertTrue(rendered.media.isEmpty)
        XCTAssertTrue(rendered.associatedMedia.isEmpty)
        let renderedEntities = try XCTUnwrap(rendered.attributes.first { $0 is TextEntitiesMessageAttribute } as? TextEntitiesMessageAttribute)
        XCTAssertEqual(renderedEntities.entities.count, 1)
        if case .Bold = renderedEntities.entities[0].type {} else { XCTFail("ordinary formatting should remain") }
        SoftgramShadowMedia.restore(message: cleared, mediaBox: mediaBox, includeAttachments: false)
        XCTAssertNil(SoftgramShadowMedia.preparedMessage(message: cleared, mediaBox: mediaBox))
        XCTAssertEqual(MediaBoxContent.read(path: mediaBox.storePathsForId(legacyId).complete), payload)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy + "/" + name))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy + ".gen-" + generation))
        let roundTrip = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: SoftgramMessageArchive.encodeRecords([cleared]))
        XCTAssertEqual(roundTrip.first?.mediaRemoved, true)
        XCTAssertTrue(cleared.withMediaRecords([], incomplete: true).mediaRemoved)
        let oldRecord = self.archived(self.messageId(peer, 86), timestamp: 99)
        let oldRoundTrip = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: SoftgramMessageArchive.encodeRecords([oldRecord]))
        XCTAssertEqual(oldRoundTrip.first?.mediaRemoved, false)
    }

}
