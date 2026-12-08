import XCTest
import Postbox
@testable import TelegramCore

final class ShadowDeletionTrackingCodingTests: XCTestCase {
    func testPostboxRoundTripPreservesAllStatesAndFixedWidthProgress() throws {
        let peerId = StateSyncFixture.userPeerId(810)
        let id = MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: 1)
        let states: [ShadowDeletionStatus.State] = [.pending, .confirmed, .failed]
        for state in states {
            for count in [-1, 0, 1, Int(Int32.max) + 1, Int.max] {
                let original = ShadowDeletionStatus(operationId: "round-trip", peerId: peerId, messageIds: [id], completedCount: count, state: state)
                let entry = try XCTUnwrap(CodableEntry(original))
                XCTAssertEqual(entry.get(ShadowDeletionStatus.self), original)
            }
        }
    }

    func testUnknownPersistedStateIsRejected() throws {
        struct Record: Encodable {
            let operationId: String
            let peerId: PeerId
            let messageIds: [MessageId]
            let completedCount: Int64
            let state: String
        }
        let peerId = StateSyncFixture.userPeerId(811)
        let entry = try XCTUnwrap(CodableEntry(Record(operationId: "unknown", peerId: peerId, messageIds: [], completedCount: 0, state: "unknown")))
        XCTAssertNil(entry.get(ShadowDeletionStatus.self))
    }
}
