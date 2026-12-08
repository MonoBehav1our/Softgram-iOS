import Foundation
import XCTest
import Postbox
import TelegramApi
@testable import TelegramCore

/// Ghost Mode's "Go Offline Automatically": after the account sends a message the server marks it online, so an
/// offline status is pushed right away. These tests pin the policy (when) and the coalescing gate (how often).
final class AutomaticOfflinePolicyTests: XCTestCase {
    private let ghost: SoftgramSettings.GhostModeOptions = [.enabled, .automaticOffline]

    func testEverySendSourceRequestsOfflineInGhostMode() {
        for source in [AutomaticOfflineRefreshSource.outgoingMessage, .scheduledMessageAccepted, .scheduledMessageSent, .ownPresenceOnline, .presencePolicy] {
            XCTAssertTrue(source.requiresOfflineRefresh(ghostMode: self.ghost), source.rawValue)
        }
    }

    func testNoOfflineWhenGhostModeIsOffOrAutomaticOfflineDisabled() {
        XCTAssertFalse(AutomaticOfflineRefreshSource.outgoingMessage.requiresOfflineRefresh(ghostMode: []))
        XCTAssertFalse(AutomaticOfflineRefreshSource.outgoingMessage.requiresOfflineRefresh(ghostMode: [.automaticOffline]))
        XCTAssertFalse(AutomaticOfflineRefreshSource.outgoingMessage.requiresOfflineRefresh(ghostMode: [.enabled, .onlineStatus]))
    }

    func testReadHistoryNeedsReadOnActions() {
        XCTAssertFalse(AutomaticOfflineRefreshSource.readHistory.requiresOfflineRefresh(ghostMode: self.ghost))
        XCTAssertTrue(AutomaticOfflineRefreshSource.readHistory.requiresOfflineRefresh(ghostMode: self.ghost.union([.messageReads, .readOnActions])))
    }

    func testSendResultSourceDistinguishesScheduledAcceptance() {
        let sent = Api.Updates.updatesTooLong
        XCTAssertEqual(AutomaticOfflineRefreshSource.sendResult(sent), .outgoingMessage)
    }

    func testRapidRequestsAreCoalescedIntoOneFollowUp() {
        var gate = AutomaticOfflineRequestGate()
        XCTAssertTrue(gate.request())
        gate.begin(isOffline: true)
        XCTAssertFalse(gate.request())
        XCTAssertFalse(gate.request())
        XCTAssertTrue(gate.finish(stillRequired: true))
        gate.begin(isOffline: true)
        XCTAssertFalse(gate.finish(stillRequired: true))
        XCTAssertTrue(gate.request())
    }

    func testFollowUpIsDroppedWhenGhostModeWasTurnedOff() {
        var gate = AutomaticOfflineRequestGate()
        gate.begin(isOffline: true)
        XCTAssertFalse(gate.request())
        XCTAssertFalse(gate.finish(stillRequired: false))
        XCTAssertFalse(gate.needsRefresh)
    }

    func testFailedRequestDoesNotWedgeTheGate() {
        // A failed offline request completes like a successful one: the gate reopens and the next send retries.
        var gate = AutomaticOfflineRequestGate()
        gate.begin(isOffline: true)
        XCTAssertFalse(gate.finish(stillRequired: true))
        XCTAssertFalse(gate.inFlight)
        XCTAssertTrue(gate.request())
    }

    func testOnlinePresenceDetection() {
        XCTAssertTrue(isOnlinePresence(TelegramUserPresence(status: .present(until: 200), lastActivity: 0), now: 100))
        XCTAssertFalse(isOnlinePresence(TelegramUserPresence(status: .present(until: 100), lastActivity: 0), now: 100))
        XCTAssertFalse(isOnlinePresence(TelegramUserPresence(status: .recently(isHidden: false), lastActivity: 0), now: 100))
        XCTAssertFalse(isOnlinePresence(nil, now: 100))
    }
}
