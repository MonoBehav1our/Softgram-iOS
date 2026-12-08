import Foundation
import XCTest
import SwiftSignalKit
import Postbox
import TelegramApi
@testable import TelegramCore

/// P1 of `docs/shadow-storage-deletion-confirmation.md`: the real outbox loop over a ScriptedServer. The same class runs on
/// `TelegramCoreTests` (the old executor) and `TelegramCoreTestsLeanSyncCore` (the Lean outbox), so every test pins both.
final class SoftgramShadowDeletionExecutorTests: StateSyncTestCase {
    private let userId: Int64 = 4200
    private let deleteMessages = "messages.deleteMessages"

    private var user: PeerId {
        return StateSyncFixture.userPeerId(self.userId)
    }

    private func affectedMessages() -> ScriptedAnswer {
        return .result(Api.messages.AffectedMessages.affectedMessages(.init(pts: 100, ptsCount: 0)))
    }

    private func count() -> Int {
        return self.server.requestNames.filter { $0 == self.deleteMessages }.count
    }

    private func payload(_ ids: [MessageId]) -> Data {
        return Api.functions.messages.deleteMessages(flags: 1, id: ids.map { $0.id }).1.makeData()
    }

    private func sentPayloads() -> [Data] {
        return self.server.requests.filter { $0.name == self.deleteMessages }.map { $0.payload }
    }

    @discardableResult
    private func startLoop() -> Disposable {
        let disposable = managedCloudChatRemoveMessagesOperations(postbox: self.fixture.postbox, network: self.network, stateManager: self.stateManager).start()
        self.addTeardownBlock {
            disposable.dispose()
        }
        return disposable
    }

    /// Stores `count` live messages and commits one prepared operation over all of them through the real gate.
    private func queue(count: Int, operationId: String = UUID().uuidString) -> [MessageId] {
        self.launchIdle()
        self.seedUserChat(self.userId)
        let peer = self.user
        let ids = (1 ... count).map { self.messageId(peer, Int32($0)) }
        for id in ids {
            self.fixture.storeMessage(peerId: peer, id: id.id, timestamp: self.baseDate + 1, authorId: peer, text: "live \(id.id)")
        }
        let committed = self.fixture.transaction { transaction -> String? in
            let snapshots = ids.map { SoftgramArchivedMessage(message: transaction.getMessage($0)!) }
            return softgramCommitPreparedShadowDeletion(transaction: transaction, postbox: self.fixture.postbox, peerId: peer, expected: snapshots, prepared: snapshots, freeBytes: 64 * 1024 * 1024, operationId: operationId)
        } ?? nil
        XCTAssertEqual(committed, operationId)
        return ids
    }

    private func status(_ operationId: String) -> ShadowDeletionStatus? {
        return self.fixture.transaction { ShadowDeletionTracking.read(transaction: $0, id: operationId) } ?? nil
    }

    private func archivedIds() -> [MessageId] {
        return self.fixture.transaction { transaction -> [MessageId] in
            return SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(self.user))).map(\.id)
        } ?? []
    }

    private func queuedOperationIds() -> [String?] {
        return self.fixture.transaction { transaction -> [String?] in
            var result: [String?] = []
            transaction.operationLogEnumerateEntries(peerId: self.user, tag: OperationLogTags.CloudChatRemoveMessages) { entry in
                result.append((entry.contents as? CloudChatRemoveMessagesOperation)?.shadowOperationId)
                return true
            }
            return result
        } ?? []
    }

    func testHeldRequestKeepsLiveMessagesArchiveAndPendingStatus() {
        let operationId = UUID().uuidString
        let ids = self.queue(count: 1, operationId: operationId)
        self.server.on(self.deleteMessages, .hold)
        self.startLoop()
        XCTAssertTrue(self.server.waitForRequest(self.deleteMessages, count: 1))
        Thread.sleep(forTimeInterval: 0.3)

        XCTAssertEqual(self.status(operationId)?.state, .pending)
        XCTAssertEqual(self.status(operationId)?.completedCount, 0)
        XCTAssertNotNil(self.fixture.message(ids[0]), "no live deletion before the response")
        XCTAssertEqual(self.archivedIds(), ids)
        XCTAssertEqual(self.sentPayloads(), [self.payload(ids)])

        XCTAssertTrue(self.server.release(self.deleteMessages, with: self.affectedMessages()))
        self.fixture.eventually { self.status(operationId)?.state == .confirmed }
        XCTAssertNil(self.fixture.message(ids[0]))
        XCTAssertEqual(self.archivedIds(), ids, "the retained copy outlives the confirmed deletion")
    }

    func testPartialBatchProgressFollowsEveryActualResponse() {
        let operationId = UUID().uuidString
        let ids = self.queue(count: 101, operationId: operationId)
        self.server.on(self.deleteMessages, self.affectedMessages())
        self.server.on(self.deleteMessages, .hold)
        self.startLoop()
        XCTAssertTrue(self.server.waitForRequest(self.deleteMessages, count: 2))
        self.fixture.eventually { self.status(operationId)?.completedCount == 100 }

        XCTAssertEqual(self.status(operationId)?.state, .pending, "one successful batch does not confirm the rest")
        XCTAssertNil(self.fixture.message(ids[99]))
        XCTAssertNotNil(self.fixture.message(ids[100]))
        XCTAssertEqual(self.archivedIds().count, 101)
        XCTAssertEqual(self.sentPayloads(), [self.payload(Array(ids[0 ..< 100])), self.payload([ids[100]])])

        XCTAssertTrue(self.server.release(self.deleteMessages, with: self.affectedMessages()))
        self.fixture.eventually { self.status(operationId)?.state == .confirmed }
        XCTAssertEqual(self.status(operationId)?.completedCount, 101)
        XCTAssertNil(self.fixture.message(ids[100]))
    }

    func testDefiniteRefusalPreservesTheCopyAndMarksFailure() {
        let operationId = UUID().uuidString
        let ids = self.queue(count: 2, operationId: operationId)
        self.server.always(self.deleteMessages, { _ in .error(code: 400, text: "MESSAGE_DELETE_FORBIDDEN") })
        self.startLoop()
        self.fixture.eventually { self.status(operationId)?.state == .failed }

        XCTAssertEqual(self.status(operationId)?.completedCount, 0)
        XCTAssertEqual(self.status(operationId)?.retainedMessages?.map(\.id), ids)
        XCTAssertEqual(self.archivedIds(), ids)
        XCTAssertNotNil(self.fixture.message(ids[0]))
        XCTAssertNotNil(self.fixture.message(ids[1]))
        XCTAssertEqual(self.count(), 1, "a definite refusal is not asked again")
    }

    func testTransientErrorsAndLostResponsesStayPendingAndNeverConfirm() {
        let operationId = UUID().uuidString
        let ids = self.queue(count: 1, operationId: operationId)
        self.server.always(self.deleteMessages, { _ in .error(code: 500, text: "INTERNAL") })
        self.startLoop()
        XCTAssertTrue(self.server.waitForRequest(self.deleteMessages, count: 2, timeout: 10))

        XCTAssertEqual(self.status(operationId)?.state, .pending)
        XCTAssertEqual(self.status(operationId)?.completedCount, 0)
        XCTAssertNotNil(self.fixture.message(ids[0]))
        XCTAssertEqual(self.queuedOperationIds(), [operationId], "the operation stays queued under the same ID")
    }

    func testRetainedCopyRemovedBetweenBatchesStopsTheNextBatch() {
        let operationId = UUID().uuidString
        let ids = self.queue(count: 101, operationId: operationId)
        self.server.on(self.deleteMessages, .hold)
        self.startLoop()
        XCTAssertTrue(self.server.waitForRequest(self.deleteMessages, count: 1))
        // The first batch's copies were valid; damage only the second batch's copy while it is in flight.
        self.fixture.transaction { transaction -> Void in
            let key = SoftgramMessageArchive.deletedKey(self.user)
            let kept = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key)).filter { $0.id != ids[100] }
            transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(kept))
        }
        XCTAssertTrue(self.server.release(self.deleteMessages, with: self.affectedMessages()))
        self.fixture.eventually { self.status(operationId)?.state == .failed }

        XCTAssertEqual(self.status(operationId)?.completedCount, 100)
        XCTAssertNotNil(self.fixture.message(ids[100]), "no request and no local deletion without a valid copy")
        XCTAssertEqual(self.count(), 1)
    }

    func testRestartBeforeAcknowledgementResendsTheSameOperationAndBatch() {
        let operationId = UUID().uuidString
        let ids = self.queue(count: 1, operationId: operationId)
        self.server.on(self.deleteMessages, .hold)
        let first = self.startLoop()
        XCTAssertTrue(self.server.waitForRequest(self.deleteMessages, count: 1))
        // The server may already have deleted the message, but nothing reached Postbox.
        first.dispose()
        XCTAssertEqual(self.status(operationId)?.state, .pending)
        XCTAssertEqual(self.status(operationId)?.completedCount, 0)
        XCTAssertNotNil(self.fixture.message(ids[0]))
        XCTAssertEqual(self.queuedOperationIds(), [operationId])

        self.server.on(self.deleteMessages, self.affectedMessages())
        self.startLoop()
        self.fixture.eventually { self.status(operationId)?.state == .confirmed }
        XCTAssertEqual(self.sentPayloads(), [self.payload(ids), self.payload(ids)])
        XCTAssertEqual(self.status(operationId)?.operationId, operationId)
        XCTAssertNil(self.fixture.message(ids[0]))
    }

    func testRestartAfterAFirstBatchResumesAtTheCompletedCount() {
        let operationId = UUID().uuidString
        let ids = self.queue(count: 101, operationId: operationId)
        self.server.on(self.deleteMessages, self.affectedMessages())
        self.server.on(self.deleteMessages, .hold)
        let first = self.startLoop()
        XCTAssertTrue(self.server.waitForRequest(self.deleteMessages, count: 2))
        self.fixture.eventually { self.status(operationId)?.completedCount == 100 }
        first.dispose()

        self.server.on(self.deleteMessages, self.affectedMessages())
        self.startLoop()
        self.fixture.eventually { self.status(operationId)?.state == .confirmed }
        let second = self.payload([ids[100]])
        XCTAssertEqual(self.sentPayloads(), [self.payload(Array(ids[0 ..< 100])), second, second], "the first batch is not sent again")
        XCTAssertEqual(self.status(operationId)?.completedCount, 101)
    }

    func testDuplicateWrongAndSkippedAcknowledgementsChangeNothing() {
        let operationId = UUID().uuidString
        let ids = self.queue(count: 3, operationId: operationId)
        let mediaBox = self.fixture.postbox.mediaBox
        self.fixture.transaction { transaction -> Void in
            // Skipping a message, a batch from the wrong position and an overrun are all rejected.
            XCTAssertFalse(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: operationId, batch: [ids[1]], completedCount: 2))
            XCTAssertFalse(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: operationId, batch: [ids[0], ids[1]], completedCount: 1))
            XCTAssertFalse(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: operationId, batch: ids + ids, completedCount: 6))
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: operationId)?.completedCount, 0)
            XCTAssertNotNil(transaction.getMessage(ids[0]))

            XCTAssertTrue(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: operationId, batch: [ids[0]], completedCount: 1))
            // The same answer delivered again must not advance or delete anything.
            XCTAssertFalse(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: operationId, batch: [ids[0]], completedCount: 1))
            XCTAssertFalse(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: operationId, batch: [ids[0]], completedCount: 0))
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: operationId)?.completedCount, 1)
            XCTAssertNotNil(transaction.getMessage(ids[1]))

            XCTAssertTrue(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: operationId, batch: [ids[1], ids[2]], completedCount: 3))
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: operationId)?.state, .confirmed)
            // A confirmed operation is terminal.
            XCTAssertFalse(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: operationId, batch: [ids[2]], completedCount: 3))
        }
    }

    /// An answer for one operation must never advance another that involves the same message.
    func testAcknowledgementIsMatchedByOperationNotByMessageId() {
        let first = UUID().uuidString
        let ids = self.queue(count: 1, operationId: first)
        let mediaBox = self.fixture.postbox.mediaBox
        self.fixture.transaction { transaction -> Void in
            XCTAssertFalse(ShadowDeletionTracking.acknowledge(transaction: transaction, mediaBox: mediaBox, id: UUID().uuidString, batch: ids, completedCount: 1))
            XCTAssertEqual(ShadowDeletionTracking.read(transaction: transaction, id: first)?.completedCount, 0)
            XCTAssertNotNil(transaction.getMessage(ids[0]))
        }
    }

    func testOperationWithoutShadowIdentifierDecodesAsOrdinaryDeletion() throws {
        let peer = StateSyncFixture.userPeerId(4201)
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 9)
        // Exactly what an older build wrote: no "shadowOperationId" key at all.
        let buffer = WriteBuffer()
        MessageId.encodeArrayToBuffer([id], buffer: buffer)
        let encoder = PostboxEncoder()
        encoder.encodeNil(forKey: "threadId")
        encoder.encodeBytes(buffer, forKey: "i")
        encoder.encodeInt32(CloudChatRemoveMessagesType.forEveryone.rawValue, forKey: "t")
        let decoded = CloudChatRemoveMessagesOperation(decoder: PostboxDecoder(buffer: MemoryBuffer(data: encoder.makeData())))
        XCTAssertNil(decoded.shadowOperationId)
        XCTAssertEqual(decoded.messageIds, [id])
        XCTAssertEqual(decoded.type, .forEveryone)

        let tracked = CloudChatRemoveMessagesOperation(messageIds: [id], threadId: nil, type: .forEveryone, shadowOperationId: "tracked")
        let again = CloudChatRemoveMessagesOperation(decoder: PostboxDecoder(buffer: MemoryBuffer(data: { () -> Data in
            let encoder = PostboxEncoder()
            tracked.encode(encoder)
            return encoder.makeData()
        }())))
        XCTAssertEqual(again.shadowOperationId, "tracked")
    }
}
