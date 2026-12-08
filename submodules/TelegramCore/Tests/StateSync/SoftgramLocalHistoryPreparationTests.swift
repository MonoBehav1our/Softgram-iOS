import Foundation
import Postbox
import XCTest
@testable import TelegramCore

final class SoftgramLocalHistoryPreparationTests: XCTestCase {
    func testUnknownAndIncompleteAnchorsAreNotReady() {
        let peer = StateSyncFixture.userPeerId(1)
        let top = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 20)
        let noAnchor = SoftgramLocalHistoryInspection(holes: IndexSet(), anchor: nil, topMessageId: top)
        XCTAssertEqual(softgramLocalHistoryPreparationAction(inspection: noAnchor, previousHoles: nil, requestCount: 0, maxRequests: 10), .finish(.unknownAnchor))
        let incomplete = SoftgramLocalHistoryInspection(holes: IndexSet(), anchor: .id(19), topMessageId: top)
        XCTAssertEqual(softgramLocalHistoryPreparationAction(inspection: incomplete, previousHoles: nil, requestCount: 0, maxRequests: 10), .finish(.unknownAnchor))
        let covered = SoftgramLocalHistoryInspection(holes: IndexSet(), anchor: .id(20), topMessageId: top)
        XCTAssertEqual(softgramLocalHistoryPreparationAction(inspection: covered, previousHoles: nil, requestCount: 0, maxRequests: 10), .finish(.localHistoryReady))
    }

    func testHolesRequireProgressAndObeyRequestLimit() {
        let inspection = SoftgramLocalHistoryInspection(holes: IndexSet(integersIn: 4 ... 9), anchor: nil, topMessageId: nil)
        XCTAssertEqual(softgramLocalHistoryPreparationAction(inspection: inspection, previousHoles: nil, requestCount: 0, maxRequests: 2), .fill(upper: 9, lower: 4))
        XCTAssertEqual(softgramLocalHistoryPreparationAction(inspection: inspection, previousHoles: inspection.holes, requestCount: 1, maxRequests: 2), .finish(.noProgress))
        XCTAssertEqual(softgramLocalHistoryPreparationAction(inspection: inspection, previousHoles: nil, requestCount: 2, maxRequests: 2), .finish(.requestLimitReached))
    }
}
