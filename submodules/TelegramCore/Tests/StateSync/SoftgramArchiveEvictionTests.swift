import Foundation
import XCTest
import Postbox
@testable import TelegramCore

/// The oldest-first planner alone; its use against a real inventory is in `SoftgramArchiveMaintenanceTests`.
final class SoftgramArchiveEvictionTests: XCTestCase {
    private let peer = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(7001))

    private func candidate(_ id: Int32, timestamp: Int32, bytes: Int64, pinned: Bool = false) -> SoftgramEvictionCandidate {
        return SoftgramEvictionCandidate(id: MessageId(peerId: self.peer, namespace: Namespaces.Message.Cloud, id: id), timestamp: timestamp, bytes: bytes, pinned: pinned)
    }

    private func id(_ value: Int32) -> MessageId {
        return MessageId(peerId: self.peer, namespace: Namespaces.Message.Cloud, id: value)
    }

    func testUnderTheLimitSelectsNothing() throws {
        let plan = try XCTUnwrap(softgramOldestFirstEviction([self.candidate(1, timestamp: 1, bytes: 10)], limit: 10))
        XCTAssertTrue(plan.selected.isEmpty)
        XCTAssertTrue(plan.reachedLimit)
        XCTAssertEqual(plan.remainingBytes, 10)
    }

    func testRemovesOldestFirstOnlyUntilTheLimitIsMet() throws {
        let plan = try XCTUnwrap(softgramOldestFirstEviction([
            self.candidate(3, timestamp: 30, bytes: 10), self.candidate(1, timestamp: 10, bytes: 10), self.candidate(2, timestamp: 20, bytes: 10)
        ], limit: 15))
        XCTAssertEqual(plan.selected, [self.id(1), self.id(2)])
        XCTAssertEqual(plan.remainingBytes, 10)
        XCTAssertTrue(plan.reachedLimit)
    }

    func testPinnedCandidatesAreNeverSelectedAndMayLeaveTheLimitExceeded() throws {
        let plan = try XCTUnwrap(softgramOldestFirstEviction([
            self.candidate(1, timestamp: 1, bytes: 50, pinned: true), self.candidate(2, timestamp: 2, bytes: 5)
        ], limit: 10))
        XCTAssertEqual(plan.selected, [self.id(2)])
        XCTAssertEqual(plan.remainingBytes, 50)
        XCTAssertFalse(plan.reachedLimit)
    }

    func testEqualTimestampsBreakTiesByMessageIdDeterministically() throws {
        let plan = try XCTUnwrap(softgramOldestFirstEviction([
            self.candidate(9, timestamp: 5, bytes: 10), self.candidate(4, timestamp: 5, bytes: 10)
        ], limit: 10))
        XCTAssertEqual(plan.selected, [self.id(4)])
    }

    func testInvalidInputIsRejectedInsteadOfPlanned() {
        XCTAssertNil(softgramOldestFirstEviction([self.candidate(1, timestamp: 1, bytes: 1)], limit: -1))
        XCTAssertNil(softgramOldestFirstEviction([self.candidate(1, timestamp: 1, bytes: -1)], limit: 0))
        XCTAssertNil(softgramOldestFirstEviction([self.candidate(1, timestamp: 1, bytes: 1), self.candidate(1, timestamp: 2, bytes: 1)], limit: 0), "duplicate IDs")
        XCTAssertNil(softgramOldestFirstEviction([self.candidate(1, timestamp: 1, bytes: Int64.max), self.candidate(2, timestamp: 2, bytes: 1)], limit: 0), "byte overflow")
    }

    func testZeroLimitSelectsEveryUnpinnedCandidate() throws {
        let plan = try XCTUnwrap(softgramOldestFirstEviction([
            self.candidate(1, timestamp: 1, bytes: 3), self.candidate(2, timestamp: 2, bytes: 4), self.candidate(3, timestamp: 3, bytes: 5, pinned: true)
        ], limit: 0))
        XCTAssertEqual(plan.selected, [self.id(1), self.id(2)])
        XCTAssertEqual(plan.remainingBytes, 5)
    }
}
