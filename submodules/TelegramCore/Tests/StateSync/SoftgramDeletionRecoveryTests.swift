import Foundation
import XCTest
import Postbox
@testable import TelegramCore

/// Crash recovery of an interrupted prepare/publish, and the pinning of copies a remote deletion depends on.
final class SoftgramDeletionRecoveryTests: StateSyncTestCase {
    private var root: String {
        return self.fixture.postbox.mediaBox.basePath + "-shadow"
    }

    private func archived(_ id: MessageId, timestamp: Int32) -> SoftgramArchivedMessage {
        return SoftgramArchivedMessage(id: id, stableId: UInt32(id.id), timestamp: timestamp, threadId: nil, authorId: id.peerId, text: "saved", isIncoming: true, isNotificationPreview: false)
    }

    private func write(_ relative: String) throws {
        let path = self.root + "/" + relative
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("bytes".utf8).write(to: URL(fileURLWithPath: path))
    }

    private func exists(_ relative: String) -> Bool {
        return FileManager.default.fileExists(atPath: self.root + "/" + relative)
    }

    private func entry(_ operationId: String, _ ids: [MessageId]) -> SoftgramDeletionJournalEntry {
        return SoftgramDeletionJournalEntry(operationId: operationId, peerId: ids[0].peerId, messageIds: ids)
    }

    private func genName(_ id: MessageId, _ operationId: String) -> String {
        return "\(id.peerId.toInt64())_\(id.namespace)_\(id.id).gen-\(operationId)"
    }

    private func recover() -> Bool {
        return self.fixture.transaction { SoftgramDeletionJournal.recover(transaction: $0, mediaBox: self.fixture.postbox.mediaBox) } ?? true
    }

    private func journal() -> [SoftgramDeletionJournalEntry] {
        return (self.fixture.transaction { SoftgramDeletionJournal.read(transaction: $0) } ?? nil) ?? []
    }

    func testUncommittedPreparationRemovesOnlyThePathsItsJournalNames() throws {
        let id = self.messageId(StateSyncFixture.userPeerId(5001), 1)
        let other = self.messageId(StateSyncFixture.userPeerId(5001), 2)
        let operation = UUID().uuidString
        let unrelated = UUID().uuidString
        try self.write(".stage-delete-\(operation)/0/file")
        try self.write(self.genName(id, operation) + "/file")
        try self.write(".stage-delete-\(unrelated)/0/file")
        try self.write(self.genName(other, unrelated) + "/file")
        try self.write(self.genName(id, unrelated) + "/file")
        try self.write("orphan-unknown/file")
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(operation, [id])))
        }

        XCTAssertFalse(self.recover())

        XCTAssertFalse(self.exists(".stage-delete-\(operation)"))
        XCTAssertFalse(self.exists(self.genName(id, operation)))
        XCTAssertTrue(self.exists(".stage-delete-\(unrelated)/0/file"), "another operation's staging is not ours to remove")
        XCTAssertTrue(self.exists(self.genName(other, unrelated) + "/file"))
        XCTAssertTrue(self.exists(self.genName(id, unrelated) + "/file"), "same message, different generation")
        XCTAssertTrue(self.exists("orphan-unknown/file"))
        XCTAssertTrue(self.journal().isEmpty)
    }

    func testCommittedOperationKeepsItsPublishedCopyAndDropsOnlyLeftoverStaging() throws {
        let id = self.messageId(StateSyncFixture.userPeerId(5002), 1)
        let operation = UUID().uuidString
        try self.write(".stage-delete-\(operation)/leftover")
        try self.write(self.genName(id, operation) + "/file")
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(operation, [id])))
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: operation, peerId: id.peerId, messageIds: [id], completedCount: 0, state: .pending))
        }

        XCTAssertFalse(self.recover())

        XCTAssertFalse(self.exists(".stage-delete-\(operation)"))
        XCTAssertTrue(self.exists(self.genName(id, operation) + "/file"), "the pending operation owns the copy")
        XCTAssertTrue(self.journal().isEmpty)
    }

    func testArchiveReferencingTheGenerationAlsoKeepsIt() throws {
        let id = self.messageId(StateSyncFixture.userPeerId(5003), 1)
        let operation = UUID().uuidString
        try self.write(self.genName(id, operation) + "/file")
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(operation, [id])))
            let record = self.archived(id, timestamp: 10).withMediaRecords([], incomplete: false, mediaStorageGeneration: operation)
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(id.peerId), entry: SoftgramMessageArchive.encodeRecords([record]))
        }
        XCTAssertFalse(self.recover())
        XCTAssertTrue(self.exists(self.genName(id, operation) + "/file"))
    }

    func testOperationStillRunningInThisProcessIsNotRecovered() throws {
        let id = self.messageId(StateSyncFixture.userPeerId(5004), 1)
        let operation = UUID().uuidString
        try self.write(".stage-delete-\(operation)/0/file")
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(operation, [id])))
        }
        SoftgramDeletionActiveOperations.begin(operation)
        XCTAssertTrue(self.recover(), "an in-flight operation is unresolved")
        XCTAssertTrue(self.exists(".stage-delete-\(operation)/0/file"))
        XCTAssertEqual(self.journal().count, 1)

        SoftgramDeletionActiveOperations.finish(operation)
        XCTAssertFalse(self.recover())
        XCTAssertFalse(self.exists(".stage-delete-\(operation)"))
    }

    func testDamagedJournalFailsClosedAndBlocksEviction() throws {
        let id = self.messageId(StateSyncFixture.userPeerId(5005), 1)
        try self.write(".stage-delete-\(UUID().uuidString)/0/file")
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramDeletionJournal.key, entry: CodableEntry(data: Data([1, 2, 3])))
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(id.peerId), entry: SoftgramMessageArchive.encodeRecords([self.archived(id, timestamp: 1)]))
            XCTAssertNil(SoftgramDeletionJournal.read(transaction: transaction))
            XCTAssertFalse(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(UUID().uuidString, [id])))
            XCTAssertTrue(SoftgramDeletionJournal.recover(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox))
            XCTAssertTrue(softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0).isEmpty)
            XCTAssertNotNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(id.peerId)))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.root).count, 1)
    }

    func testJournalRejectsDuplicateAndOverlappingOperations() {
        let peer = StateSyncFixture.userPeerId(5006)
        let first = self.messageId(peer, 1)
        let second = self.messageId(peer, 2)
        let operation = UUID().uuidString
        self.fixture.transaction { transaction -> Void in
            XCTAssertTrue(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(operation, [first])))
            XCTAssertFalse(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(operation, [second])), "same operation ID")
            XCTAssertFalse(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(UUID().uuidString, [first, second])), "overlapping message")
            XCTAssertTrue(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(UUID().uuidString, [second])))
            XCTAssertEqual(SoftgramDeletionJournal.pinnedMessages(transaction: transaction), [first, second])
            SoftgramDeletionJournal.end(transaction: transaction, operationId: operation)
            XCTAssertEqual(SoftgramDeletionJournal.pinnedMessages(transaction: transaction), [second])
        }
    }

    func testUnjournaledStagingIsAccountedAsRetainedAndNeverRemoved() throws {
        try self.write(".stage-delete-\(UUID().uuidString)/0/file")
        XCTAssertFalse(self.recover())
        self.fixture.transaction { transaction -> Void in
            let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox)
            XCTAssertGreaterThanOrEqual(inventory?.retainedBytes ?? 0, 5)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.root).count, 1)
    }

    func testPreparationAndPendingCopiesAreNotEvictedOrCleanedUntilTheyAreResolved() {
        let peer = StateSyncFixture.userPeerId(5007)
        let preparing = self.messageId(peer, 1)
        let pending = self.messageId(peer, 2)
        let ordinary = self.messageId(peer, 3)
        let operation = UUID().uuidString
        self.fixture.transaction { transaction -> Void in
            let records = [self.archived(preparing, timestamp: 1), self.archived(pending, timestamp: 2), self.archived(ordinary, timestamp: 3)]
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords(records))
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: "pending-op", peerId: peer, messageIds: [pending], completedCount: 0, state: .pending))
            XCTAssertTrue(SoftgramDeletionJournal.begin(transaction: transaction, entry: self.entry(operation, [preparing])))

            let inventory = try! XCTUnwrap(SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox))
            XCTAssertEqual(Set(inventory.candidates.filter(\.pinned).map(\.id)), [preparing, pending])
            // Manual cleanup of everything removes only the unpinned copy.
            let removed = softgramRemoveInventoryRecords(transaction: transaction, inventory: inventory, selected: [preparing, pending, ordinary])
            XCTAssertTrue(removed.isEmpty)
            let kept = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
            XCTAssertEqual(Set(kept.map(\.id)), [preparing, pending])
            // Eviction waits for the journal even though the pending copy is the only other candidate.
            XCTAssertTrue(softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0).isEmpty)

            SoftgramDeletionJournal.end(transaction: transaction, operationId: operation)
            let after = try! XCTUnwrap(SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox))
            XCTAssertEqual(Set(after.candidates.filter(\.pinned).map(\.id)), [pending])
            XCTAssertTrue(softgramEnforceArchiveLimit(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, limit: 0).isEmpty, "only a pinned copy remains")

            ShadowDeletionTracking.update(transaction: transaction, id: "pending-op", state: .failed)
            let failed = try! XCTUnwrap(SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox))
            XCTAssertTrue(failed.candidates.filter(\.pinned).isEmpty, "a failed operation no longer needs its copy pinned")
        }
    }

    // MARK: - Presentation of the persisted state

    func testStatusProgressIsClampedForDisplay() {
        let peer = StateSyncFixture.userPeerId(5008)
        let ids = (1 ... 3).map { self.messageId(peer, Int32($0)) }
        func attribute(_ completed: Int, _ state: ShadowDeletionStatus.State) -> ShadowDeletionDisplayAttribute {
            return ShadowDeletionDisplayAttribute(status: ShadowDeletionStatus(operationId: "p", peerId: peer, messageIds: ids, completedCount: completed, state: state))
        }
        XCTAssertEqual(attribute(1, .pending).statusText, "Deletion pending (1 of 3 confirmed)")
        XCTAssertEqual(attribute(2, .failed).statusText, "Deletion failed (2 of 3 confirmed)")
        XCTAssertEqual(attribute(-5, .pending).completed, 0)
        XCTAssertEqual(attribute(99, .pending).completed, 3)
        let single = ShadowDeletionDisplayAttribute(status: ShadowDeletionStatus(operationId: "s", peerId: peer, messageIds: [ids[0]], completedCount: 0, state: .pending))
        XCTAssertEqual(single.statusText, "Deletion pending")
    }

    func testDisplayAttributeRoundTripsAndDecodesOlderEncodings() {
        let encoder = PostboxEncoder()
        ShadowDeletionDisplayAttribute(failed: true, completed: 4, total: 9).encode(encoder)
        let decoded = ShadowDeletionDisplayAttribute(decoder: PostboxDecoder(buffer: MemoryBuffer(data: encoder.makeData())))
        XCTAssertTrue(decoded.failed)
        XCTAssertEqual(decoded.completed, 4)
        XCTAssertEqual(decoded.total, 9)

        let legacy = PostboxEncoder()
        legacy.encodeInt32(1, forKey: "f")
        let old = ShadowDeletionDisplayAttribute(decoder: PostboxDecoder(buffer: MemoryBuffer(data: legacy.makeData())))
        XCTAssertTrue(old.failed)
        XCTAssertEqual(old.statusText, "Deletion failed")
    }

    func testConfirmedStatusLeavesThePeerIndexButStaysReadable() {
        let peer = StateSyncFixture.userPeerId(5009)
        let id = self.messageId(peer, 1)
        self.fixture.transaction { transaction -> Void in
            ShadowDeletionTracking.put(transaction: transaction, status: ShadowDeletionStatus(operationId: "c", peerId: peer, messageIds: [id], completedCount: 0, state: .pending))
            XCTAssertEqual(ShadowDeletionTracking.statuses(transaction: transaction, peerId: peer).map(\.state), [.pending])
            ShadowDeletionTracking.update(transaction: transaction, id: "c", completedCount: 1, state: .confirmed)
            XCTAssertTrue(ShadowDeletionTracking.statuses(transaction: transaction, peerId: peer).isEmpty)
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: "c")?.state, .confirmed)
            // Terminal states are final: a late failure cannot overwrite a confirmation.
            ShadowDeletionTracking.update(transaction: transaction, id: "c", state: .failed)
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: "c")?.state, .confirmed)
        }
    }
}
