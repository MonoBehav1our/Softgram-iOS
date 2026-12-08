import Foundation
import XCTest
import Postbox
import SwiftSignalKit
@testable import TelegramCore

/// Black-box tests of docs/contracts/step-f-chat-deletion-and-viewer.md (F1 no global limit, F2 overview, F3 chat-level
/// delete for companion: pure functions, state machine with a fake executor, production executor and summary).

private typealias Policy = SoftgramChatLocalCopyPolicy
private typealias Kind = SoftgramChatLocalCopyAttachmentKind
private typealias Overview = SoftgramChatLocalCopyOverview
private typealias Row = SoftgramChatLocalCopyOverviewRow
private typealias KindBytes = SoftgramChatLocalCopyOverviewKindBytes
private typealias DCC = SoftgramDeleteChatForCompanion
private typealias Summary = SoftgramDeleteChatForCompanion.CopySummary
private typealias Problem = SoftgramDeleteChatForCompanion.Problem
private typealias Phase = SoftgramDeleteChatForCompanion.Phase
private typealias Support = SoftgramChatLocalCopySupport

private func userPeer(_ n: Int64) -> PeerId {
    return PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(n))
}

private func peerOf(_ ns: PeerId.Namespace, _ n: Int64) -> PeerId {
    return PeerId(namespace: ns, id: PeerId.Id._internalFromInt64Value(n))
}

private func mid(_ p: PeerId, _ id: Int32) -> MessageId {
    return MessageId(peerId: p, namespace: Namespaces.Message.Cloud, id: id)
}

private func ledgerOf(text: Int64 = 0, _ kinds: [Kind: Int64] = [:]) -> SoftgramChatLocalCopyLedger {
    var ledger = SoftgramChatLocalCopyLedger()
    if text != 0 { ledger.adjust(textBytes: text) }
    for kind in Kind.allCases {
        if let bytes = kinds[kind] { ledger.adjust(kind: kind, bytes: bytes) }
    }
    return ledger
}

// MARK: - F2 pure aggregation

final class SoftgramChatLocalCopyOverviewContractTests: XCTestCase {
    private func policy(enabled: Bool = true, mode: SoftgramChatLocalCopyMode? = nil) -> Policy {
        var p = Policy(enabled: enabled)
        if let mode { p.mode = mode }
        return p
    }

    private func input(_ peer: PeerId, enabled: Bool = true, mode: SoftgramChatLocalCopyMode? = nil, text: Int64 = 0, _ kinds: [Kind: Int64] = [:], messages: Int = 0, live: Bool = true) -> SoftgramChatLocalCopyOverviewInput {
        return SoftgramChatLocalCopyOverviewInput(peerId: peer, policy: self.policy(enabled: enabled, mode: mode), ledger: ledgerOf(text: text, kinds), messageCount: messages, hasLiveDialog: live)
    }

    func testEmptyInputEqualsEmpty() {
        let overview = Overview.build([])
        XCTAssertEqual(overview, Overview.empty)
        XCTAssertEqual(overview.rows, [])
        XCTAssertEqual(overview.totalBytes, 0)
        XCTAssertEqual(overview.textBytes, 0)
        XCTAssertEqual(overview.attachments, [])
        XCTAssertEqual(Overview.empty.rows, [])
        XCTAssertEqual(Overview.empty.totalBytes, 0)
    }

    func testDisabledNeverStoredPeerIsDropped() {
        let overview = Overview.build([self.input(userPeer(1), enabled: false)])
        XCTAssertEqual(overview, Overview.empty)
    }

    func testEnabledEmptyPeerIsListed() {
        let overview = Overview.build([self.input(userPeer(1), enabled: true)])
        XCTAssertEqual(overview.rows.count, 1)
        let row = overview.rows[0]
        XCTAssertEqual(row.peerId, userPeer(1))
        XCTAssertEqual(row.totalBytes, 0)
        XCTAssertTrue(row.isRecording)
        XCTAssertEqual(row.attachments, [])
    }

    func testPausedCopyWithLedgerBytesIsListedAsNotRecording() {
        let overview = Overview.build([self.input(userPeer(1), enabled: false, text: 100)])
        XCTAssertEqual(overview.rows.count, 1)
        XCTAssertFalse(overview.rows[0].isRecording)
        XCTAssertEqual(overview.rows[0].totalBytes, 100)
        XCTAssertEqual(overview.totalBytes, 100)
    }

    func testPausedCopyWithOnlyMessagesIsListed() {
        let overview = Overview.build([self.input(userPeer(1), enabled: false, messages: 3)])
        XCTAssertEqual(overview.rows.count, 1)
        XCTAssertEqual(overview.rows[0].messageCount, 3)
        XCTAssertEqual(overview.rows[0].totalBytes, 0)
    }

    func testNegativeMessageCountIsClampedAndDoesNotListDisabledPeer() {
        XCTAssertEqual(Overview.build([self.input(userPeer(1), enabled: false, messages: -5)]), Overview.empty)
        let listed = Overview.build([self.input(userPeer(1), enabled: true, messages: -5)])
        XCTAssertEqual(listed.rows.count, 1)
        XCTAssertEqual(listed.rows[0].messageCount, 0)
    }

    func testRowFieldsAreCopied() {
        let p = userPeer(7)
        let i = self.input(p, enabled: true, mode: .full, text: 40, [.photo: 1000, .audio: 5], messages: 12, live: false)
        let overview = Overview.build([i])
        XCTAssertEqual(overview.rows.count, 1)
        let row = overview.rows[0]
        XCTAssertEqual(row.peerId, p)
        XCTAssertEqual(row.totalBytes, i.ledger.totalBytes)
        XCTAssertEqual(row.totalBytes, 1045)
        XCTAssertEqual(row.textBytes, 40)
        XCTAssertEqual(row.messageCount, 12)
        XCTAssertEqual(row.isRecording, i.policy.enabled)
        XCTAssertEqual(row.mode, i.policy.mode)
        XCTAssertEqual(row.mode, .full)
        XCTAssertFalse(row.hasLiveDialog)
        XCTAssertEqual(row.attachments, [KindBytes(kind: .photo, bytes: 1000), KindBytes(kind: .audio, bytes: 5)])
    }

    func testRowIsFullyEquatableToManualConstruction() {
        let p = userPeer(7)
        let i = self.input(p, enabled: true, mode: .full, text: 10, [.video: 90], messages: 2, live: true)
        let expected = Row(peerId: p, totalBytes: 100, textBytes: 10, attachments: [KindBytes(kind: .video, bytes: 90)], messageCount: 2, isRecording: true, mode: .full, hasLiveDialog: true)
        XCTAssertEqual(Overview.build([i]).rows, [expected])
        XCTAssertEqual(Overview.build([i]), Overview(rows: [expected], totalBytes: 100, textBytes: 10, attachments: [KindBytes(kind: .video, bytes: 90)]))
    }

    func testAttachmentsSortedByBytesDescendingWithZeroKindsAbsent() {
        let overview = Overview.build([self.input(userPeer(1), [.photo: 10, .video: 300, .file: 20, .audio: 20])])
        XCTAssertEqual(overview.rows[0].attachments.map { $0.kind }, [.video, .file, .audio, .photo])
        XCTAssertFalse(overview.rows[0].attachments.contains { $0.bytes <= 0 })
        XCTAssertFalse(overview.rows[0].attachments.contains { $0.kind == .other })
    }

    func testAttachmentTiesFollowAllCasesOrder() {
        var all: [Kind: Int64] = [:]
        for kind in Kind.allCases { all[kind] = 50 }
        let overview = Overview.build([self.input(userPeer(1), all)])
        XCTAssertEqual(overview.rows[0].attachments.map { $0.kind }, Kind.allCases)
        XCTAssertEqual(overview.attachments.map { $0.kind }, Kind.allCases)
    }

    func testAllCasesOrderIsContractOrder() {
        XCTAssertEqual(Kind.allCases, [.photo, .video, .file, .voiceOrRoundVideo, .audio, .stickerOrGif, .other])
    }

    func testRowsSortedByTotalDescending() {
        let overview = Overview.build([self.input(userPeer(1), text: 10), self.input(userPeer(2), text: 300), self.input(userPeer(3), text: 20)])
        XCTAssertEqual(overview.rows.map { $0.peerId }, [userPeer(2), userPeer(3), userPeer(1)])
    }

    func testTotalTieBrokenByMessageCountDescendingThenPeerAscending() {
        let overview = Overview.build([
            self.input(userPeer(5), text: 10, messages: 1),
            self.input(userPeer(4), text: 10, messages: 9),
            self.input(userPeer(3), text: 10, messages: 9),
            self.input(userPeer(2), text: 10, messages: 1)
        ])
        XCTAssertEqual(overview.rows.map { $0.peerId }, [userPeer(3), userPeer(4), userPeer(2), userPeer(5)])
    }

    func testPeerAscendingUsesPeerIdOrderAcrossNamespaces() {
        let a = userPeer(9)
        let b = peerOf(Namespaces.Peer.CloudChannel, 1)
        let c = peerOf(Namespaces.Peer.CloudGroup, 1)
        let overview = Overview.build([self.input(a, text: 1), self.input(b, text: 1), self.input(c, text: 1)])
        let expected = [a, b, c].sorted(by: <)
        XCTAssertEqual(overview.rows.map { $0.peerId }, expected)
    }

    func testRepeatedPeerIsIgnoredAfterFirstOccurrence() {
        let overview = Overview.build([self.input(userPeer(1), text: 10), self.input(userPeer(1), text: 9999), self.input(userPeer(2), text: 5)])
        XCTAssertEqual(overview.rows.count, 2)
        XCTAssertEqual(overview.rows[0].peerId, userPeer(1))
        XCTAssertEqual(overview.rows[0].totalBytes, 10)
        XCTAssertEqual(overview.totalBytes, 15)
    }

    func testRepeatedPeerFirstOccurrenceDroppedMeansLaterIsStillIgnored() {
        // The first occurrence is a not-listed (disabled, empty) peer; per contract a repeated peerId is ignored.
        let overview = Overview.build([self.input(userPeer(1), enabled: false), self.input(userPeer(1), enabled: true, text: 50)])
        XCTAssertEqual(overview, Overview.empty)
    }

    func testTotalsAndPerKindSumsOverListedRowsOnly() {
        let overview = Overview.build([
            self.input(userPeer(1), text: 10, [.photo: 100, .video: 5]),
            self.input(userPeer(2), text: 20, [.photo: 50, .file: 7]),
            self.input(userPeer(3), enabled: false)
        ])
        XCTAssertEqual(overview.rows.count, 2)
        XCTAssertEqual(overview.textBytes, 30)
        XCTAssertEqual(overview.totalBytes, 192)
        XCTAssertEqual(overview.attachments, [KindBytes(kind: .photo, bytes: 150), KindBytes(kind: .file, bytes: 7), KindBytes(kind: .video, bytes: 5)].sorted { $0.bytes > $1.bytes })
        XCTAssertEqual(overview.attachments.map { $0.kind }, [.photo, .file, .video])
    }

    func testOverviewTotalsEqualSumOfRows() {
        let overview = Overview.build([self.input(userPeer(1), text: 1, [.audio: 2]), self.input(userPeer(2), text: 3, [.other: 4]), self.input(userPeer(3), enabled: false, text: 8)])
        XCTAssertEqual(overview.totalBytes, overview.rows.map { $0.totalBytes }.reduce(0, +))
        XCTAssertEqual(overview.textBytes, overview.rows.map { $0.textBytes }.reduce(0, +))
        XCTAssertEqual(overview.totalBytes, 18)
    }

    func testTotalsSaturateAtInt64Max() {
        let overview = Overview.build([
            self.input(userPeer(1), text: Int64.max, [.photo: Int64.max]),
            self.input(userPeer(2), text: Int64.max, [.photo: Int64.max])
        ])
        XCTAssertEqual(overview.totalBytes, Int64.max)
        XCTAssertEqual(overview.textBytes, Int64.max)
        XCTAssertEqual(overview.attachments, [KindBytes(kind: .photo, bytes: Int64.max)])
    }

    func testOverviewIsIndependentOfInputOrderForRows() {
        let a = self.input(userPeer(1), text: 5, messages: 2)
        let b = self.input(userPeer(2), text: 50, messages: 1)
        let c = self.input(userPeer(3), text: 5, messages: 2)
        XCTAssertEqual(Overview.build([a, b, c]), Overview.build([c, b, a]))
    }

    func testZeroByteAttachmentKindsNeverAppearInOverview() {
        let overview = Overview.build([self.input(userPeer(1), text: 5)])
        XCTAssertEqual(overview.attachments, [])
        XCTAssertEqual(overview.totalBytes, 5)
    }

    func testHasLiveDialogCopiedPerRow() {
        let overview = Overview.build([self.input(userPeer(1), text: 2, live: true), self.input(userPeer(2), text: 1, live: false)])
        XCTAssertTrue(overview.rows[0].hasLiveDialog)
        XCTAssertFalse(overview.rows[1].hasLiveDialog)
    }

    func testModeCopiedForEveryMode() {
        for mode in [SoftgramChatLocalCopyMode.off, .full] {
            let i = self.input(userPeer(1), enabled: true, mode: mode, text: 1)
            let overview = Overview.build([i])
            XCTAssertEqual(overview.rows.first?.mode, i.policy.mode)
            XCTAssertEqual(overview.rows.first?.isRecording, i.policy.enabled)
        }
    }

    func testInputEquatable() {
        XCTAssertEqual(self.input(userPeer(1), text: 1), self.input(userPeer(1), text: 1))
        XCTAssertNotEqual(self.input(userPeer(1), text: 1), self.input(userPeer(1), text: 2))
        XCTAssertNotEqual(self.input(userPeer(1), text: 1, live: true), self.input(userPeer(1), text: 1, live: false))
    }
}

// MARK: - F3 pure API

final class SoftgramDeleteChatForCompanionPureContractTests: XCTestCase {
    private let me = userPeer(1)

    private func summary(mode: SoftgramChatLocalCopyMode = .full, phase: SoftgramChatLocalCopyBackfillStatus.Phase = .complete, reason: SoftgramChatLocalCopyBackfillStatus.PauseReason? = nil, error: String? = nil, captured: Int64 = 5, top: MessageId? = mid(userPeer(5), 10), scanned: Bool = true, local: Int = 3, notCopied: Int = 0, protected: Int = 0, pending: Int = 0, unavailable: Int = 0, lowSpace: Int = 0, missing: Int = 0) -> Summary {
        return Summary(mode: mode, backfillPhase: phase, backfillPauseReason: reason, backfillLastError: error, backfillMessagesCaptured: captured, topMessageId: top, scanned: scanned, localMessages: local, messagesNotCopied: notCopied, protectedMessages: protected, pendingAttachments: pending, unavailableAttachments: unavailable, lowSpaceAttachments: lowSpace, missingFiles: missing)
    }

    private func readiness(_ s: Summary, allow: Bool = false) -> DCC.Readiness {
        return DCC.readiness(s, allowIncompleteAttachments: allow)
    }

    // canOffer

    func testCanOfferNamespaces() {
        // Step J: secret chats are eligible too.
        for ns in [Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel, Namespaces.Peer.SecretChat] {
            XCTAssertTrue(DCC.canOffer(peerId: peerOf(ns, 7), accountPeerId: self.me), "ns \(ns)")
        }
        XCTAssertFalse(DCC.canOffer(peerId: peerOf(Namespaces.Peer.Empty, 7), accountPeerId: self.me))
    }

    func testCanOfferRejectsAccountPeer() {
        XCTAssertFalse(DCC.canOffer(peerId: self.me, accountPeerId: self.me))
        XCTAssertTrue(DCC.canOffer(peerId: peerOf(Namespaces.Peer.CloudGroup, 1), accountPeerId: self.me))
    }

    func testDisabledReasonMatchesMessageLevelOne() {
        XCTAssertEqual(DCC.disabledReason, SoftgramDeleteForCompanion.disabledReason)
    }

    // effectivePolicy

    func testEffectivePolicyForcesFullAndKeepsOtherFields() {
        var p = Policy(enabled: false, limit: .bytes(4096), savePhotos: false, saveVideos: true, saveFiles: false, saveStickersAndGifs: true, pinnedOverride: true)
        p.mode = .off
        let e = DCC.effectivePolicy(p)
        XCTAssertEqual(e.mode, .full)
        XCTAssertTrue(e.enabled)
        XCTAssertEqual(e.limit, .bytes(4096))
        XCTAssertFalse(e.savePhotos)
        XCTAssertTrue(e.saveVideos)
        XCTAssertFalse(e.saveFiles)
        XCTAssertTrue(e.saveStickersAndGifs)
        XCTAssertTrue(e.pinnedOverride)
    }

    func testEffectivePolicyFromEveryModeAndIdempotent() {
        for mode in [SoftgramChatLocalCopyMode.off, .full] {
            var p = Policy(limit: .fromDate(500))
            p.mode = mode
            let e = DCC.effectivePolicy(p)
            XCTAssertEqual(e.mode, .full)
            XCTAssertEqual(e.limit, .fromDate(500))
            XCTAssertEqual(DCC.effectivePolicy(e), e)
        }
    }

    // readiness

    func testReadyHappyPath() {
        XCTAssertEqual(self.readiness(self.summary()), .ready)
        XCTAssertEqual(self.readiness(self.summary(), allow: true), .ready)
    }

    func testRule1ModeNotFull() {
        XCTAssertEqual(self.readiness(self.summary(mode: .off)), .refused(.copyNotFull))
        // beats everything after it
        XCTAssertEqual(self.readiness(self.summary(mode: .off, phase: .failed, error: "x")), .refused(.copyNotFull))
    }

    func testRule2BackfillFailed() {
        XCTAssertEqual(self.readiness(self.summary(phase: .failed, error: "boom")), .refused(.historyDownloadFailed("boom")))
        XCTAssertEqual(self.readiness(self.summary(phase: .failed, error: nil)), .refused(.historyDownloadFailed(nil)))
    }

    func testRule2PausedTerminalReasonsRefuse() {
        XCTAssertEqual(self.readiness(self.summary(phase: .paused, reason: .lowSpace)), .refused(.historyDownloadPaused(.lowSpace)))
        XCTAssertEqual(self.readiness(self.summary(phase: .paused, reason: .limitReached)), .refused(.historyDownloadPaused(.limitReached)))
    }

    func testRule2WaitingStates() {
        let waiting = DCC.Readiness.waiting(.history(messagesCaptured: 42))
        XCTAssertEqual(self.readiness(self.summary(phase: .paused, reason: .floodWait, captured: 42)), waiting)
        XCTAssertEqual(self.readiness(self.summary(phase: .paused, reason: .network, captured: 42)), waiting)
        XCTAssertEqual(self.readiness(self.summary(phase: .paused, reason: nil, captured: 42)), waiting)
        XCTAssertEqual(self.readiness(self.summary(phase: .idle, captured: 42)), waiting)
        XCTAssertEqual(self.readiness(self.summary(phase: .running, captured: 42)), waiting)
    }

    func testRule2BeatsLaterRules() {
        XCTAssertEqual(self.readiness(self.summary(phase: .running, captured: 1, top: nil, notCopied: 3, protected: 4, pending: 2)), .waiting(.history(messagesCaptured: 1)))
        XCTAssertEqual(self.readiness(self.summary(phase: .failed, error: "e", protected: 4)), .refused(.historyDownloadFailed("e")))
    }

    func testRule3NotScannedWaitsForHistory() {
        XCTAssertEqual(self.readiness(self.summary(captured: 9, scanned: false)), .waiting(.history(messagesCaptured: 9)))
        XCTAssertEqual(self.readiness(self.summary(captured: 9, top: nil, scanned: false, protected: 1)), .waiting(.history(messagesCaptured: 9)))
    }

    func testRule4EmptyHistory() {
        XCTAssertEqual(self.readiness(self.summary(top: nil)), .refused(.emptyHistory))
        XCTAssertEqual(self.readiness(self.summary(top: nil, notCopied: 1, protected: 2, pending: 1)), .refused(.emptyHistory))
    }

    func testRule5Protected() {
        XCTAssertEqual(self.readiness(self.summary(protected: 2)), .refused(.protectedContent(count: 2)))
        XCTAssertEqual(self.readiness(self.summary(notCopied: 5, protected: 2, pending: 4), allow: true), .refused(.protectedContent(count: 2)))
    }

    func testRule6MessagesNotCopied() {
        XCTAssertEqual(self.readiness(self.summary(notCopied: 3)), .refused(.messagesNotCopied(count: 3)))
        XCTAssertEqual(self.readiness(self.summary(notCopied: 3, pending: 2, unavailable: 1), allow: true), .refused(.messagesNotCopied(count: 3)))
    }

    func testRule7PendingWaitsEvenWhenIncompleteAllowed() {
        XCTAssertEqual(self.readiness(self.summary(pending: 4)), .waiting(.attachments(pending: 4)))
        XCTAssertEqual(self.readiness(self.summary(pending: 4), allow: true), .waiting(.attachments(pending: 4)))
        XCTAssertEqual(self.readiness(self.summary(pending: 4, unavailable: 2), allow: false), .waiting(.attachments(pending: 4)))
    }

    func testRule8AttachmentsIncomplete() {
        XCTAssertEqual(self.readiness(self.summary(unavailable: 1)), .refused(.attachmentsIncomplete(unavailable: 1, lowSpace: 0, missingFiles: 0)))
        XCTAssertEqual(self.readiness(self.summary(lowSpace: 2)), .refused(.attachmentsIncomplete(unavailable: 0, lowSpace: 2, missingFiles: 0)))
        XCTAssertEqual(self.readiness(self.summary(missing: 3)), .refused(.attachmentsIncomplete(unavailable: 0, lowSpace: 0, missingFiles: 3)))
        XCTAssertEqual(self.readiness(self.summary(unavailable: 1, lowSpace: 2, missing: 3)), .refused(.attachmentsIncomplete(unavailable: 1, lowSpace: 2, missingFiles: 3)))
    }

    func testRule8NeverAppliesWhenIncompleteAllowed() {
        XCTAssertEqual(self.readiness(self.summary(unavailable: 1, lowSpace: 2, missing: 3), allow: true), .ready)
        XCTAssertEqual(self.readiness(self.summary(missing: 1), allow: true), .ready)
    }

    func testReadyIgnoresCountsThatAreOnlyInformational() {
        XCTAssertEqual(self.readiness(self.summary(local: 0)), .ready)
        XCTAssertEqual(self.readiness(self.summary(local: 1000)), .ready)
    }

    func testReadinessIgnoresPauseReasonOnNonPausedPhases() {
        XCTAssertEqual(self.readiness(self.summary(phase: .complete, reason: .lowSpace)), .ready)
        XCTAssertEqual(self.readiness(self.summary(phase: .running, reason: .lowSpace, captured: 3)), .waiting(.history(messagesCaptured: 3)))
    }

    // phase mapping

    func testPhaseForWait() {
        XCTAssertEqual(DCC.phase(wait: .history(messagesCaptured: 8)), .waitingForHistory(messagesCaptured: 8))
        XCTAssertEqual(DCC.phase(wait: .attachments(pending: 3)), .waitingForAttachments(pending: 3))
    }

    func testIsTerminal() {
        let top = mid(userPeer(5), 1)
        XCTAssertTrue(Phase.completed.isTerminal)
        XCTAssertTrue(Phase.previewFinished.isTerminal)
        XCTAssertTrue(Phase.failed(.notEligible).isTerminal)
        XCTAssertTrue(Phase.failed(.refused(.emptyHistory)).isTerminal)
        XCTAssertTrue(Phase.failed(.historyKeptChanging).isTerminal)
        XCTAssertTrue(Phase.failed(.removalFailed(reason: "x")).isTerminal)
        XCTAssertFalse(Phase.applyingPolicy.isTerminal)
        XCTAssertFalse(Phase.preservingCopy.isTerminal)
        XCTAssertFalse(Phase.waitingForHistory(messagesCaptured: 1).isTerminal)
        XCTAssertFalse(Phase.waitingForAttachments(pending: 1).isTerminal)
        XCTAssertFalse(Phase.copyComplete(topMessageId: top).isTerminal)
        XCTAssertFalse(Phase.copyComplete(topMessageId: nil).isTerminal)
        XCTAssertFalse(Phase.removingChat.isTerminal)
    }
}

// MARK: - F3 state machine with a fake executor

final class ChatDeletionFakeExecutor: SoftgramDeleteChatForCompanionExecutor {
    typealias Sum = SoftgramDeleteChatForCompanion.CopySummary
    typealias Removal = SoftgramDeleteChatForCompanion.RemovalResult

    var log: [String] = []
    var appliedPolicies: [(PeerId, SoftgramChatLocalCopyPolicy)] = []
    var preservePeers: [PeerId] = []
    var summaryPeers: [PeerId] = []
    var removeCalls: [(peerId: PeerId, top: MessageId?, allowIncomplete: Bool)] = []

    var applyHandler: () -> Signal<Never, NoError> = { .complete() }
    var preserveHandler: (Int) -> Signal<Never, NoError> = { _ in .complete() }
    var summaryHandler: (Int) -> Signal<Sum, NoError> = { _ in .never() }
    var removalHandler: (Int) -> Signal<Removal, NoError> = { _ in .single(.removed) }

    var summaryWatches = 0
    var summaryDisposed = 0
    var removeSubscriptions = 0
    var removeDisposed = 0
    var preserveCount = 0
    var applyCount = 0

    func applyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError> {
        return Signal { subscriber in
            self.log.append("apply")
            self.applyCount += 1
            self.appliedPolicies.append((peerId, policy))
            return self.applyHandler().start(completed: { subscriber.putCompletion() })
        }
    }

    func preserveCopy(peerId: PeerId) -> Signal<Never, NoError> {
        return Signal { subscriber in
            self.log.append("preserve")
            let index = self.preserveCount
            self.preserveCount += 1
            self.preservePeers.append(peerId)
            return self.preserveHandler(index).start(completed: { subscriber.putCompletion() })
        }
    }

    func copySummary(peerId: PeerId) -> Signal<Sum, NoError> {
        return Signal { subscriber in
            self.log.append("summary")
            let index = self.summaryWatches
            self.summaryWatches += 1
            self.summaryPeers.append(peerId)
            let d = self.summaryHandler(index).start(next: { subscriber.putNext($0) }, completed: { subscriber.putCompletion() })
            return ActionDisposable {
                self.summaryDisposed += 1
                d.dispose()
            }
        }
    }

    func removeChat(peerId: PeerId, expectedTopMessageId: MessageId?, allowIncompleteAttachments: Bool) -> Signal<Removal, NoError> {
        return Signal { subscriber in
            self.log.append("remove")
            let index = self.removeSubscriptions
            self.removeSubscriptions += 1
            self.removeCalls.append((peerId, expectedTopMessageId, allowIncompleteAttachments))
            let d = self.removalHandler(index).start(next: { subscriber.putNext($0) }, completed: { subscriber.putCompletion() })
            return ActionDisposable {
                self.removeDisposed += 1
                d.dispose()
            }
        }
    }
}

/// A Never-signal that completes on demand.
final class ChatDeletionCompletionGate {
    private var subscribers: [Subscriber<Never, NoError>] = []
    var subscribed: Int { return self.subscribers.count }
    var signal: Signal<Never, NoError> {
        return Signal { subscriber in
            self.subscribers.append(subscriber)
            return EmptyDisposable
        }
    }
    func open() {
        for s in self.subscribers { s.putCompletion() }
    }
}

final class ChatDeletionPhaseRun {
    private let lock = NSLock()
    private var _phases: [SoftgramDeleteChatForCompanion.Phase] = []
    private var _completed = false
    private var disposable: Disposable?
    var phases: [SoftgramDeleteChatForCompanion.Phase] { self.lock.lock(); defer { self.lock.unlock() }; return self._phases }
    var completed: Bool { self.lock.lock(); defer { self.lock.unlock() }; return self._completed }
    init(_ signal: Signal<SoftgramDeleteChatForCompanion.Phase, NoError>) {
        self.disposable = signal.start(next: { [weak self] p in
            guard let self else { return }
            self.lock.lock(); self._phases.append(p); self.lock.unlock()
        }, completed: { [weak self] in
            guard let self else { return }
            self.lock.lock(); self._completed = true; self.lock.unlock()
        })
    }
    func dispose() { self.disposable?.dispose() }
    deinit { self.disposable?.dispose() }
}

final class SoftgramDeleteChatForCompanionStateMachineContractTests: XCTestCase {
    private let peer = userPeer(5)
    private var top: MessageId { return mid(self.peer, 10) }

    private func summary(phase: SoftgramChatLocalCopyBackfillStatus.Phase = .complete, reason: SoftgramChatLocalCopyBackfillStatus.PauseReason? = nil, captured: Int64 = 5, top: MessageId?? = nil, scanned: Bool = true, notCopied: Int = 0, protected: Int = 0, pending: Int = 0, unavailable: Int = 0, lowSpace: Int = 0, missing: Int = 0, mode: SoftgramChatLocalCopyMode = .full) -> Summary {
        let topId: MessageId? = top ?? self.top
        return Summary(mode: mode, backfillPhase: phase, backfillPauseReason: reason, backfillLastError: nil, backfillMessagesCaptured: captured, topMessageId: topId, scanned: scanned, localMessages: 3, messagesNotCopied: notCopied, protectedMessages: protected, pendingAttachments: pending, unavailableAttachments: unavailable, lowSpaceAttachments: lowSpace, missingFiles: missing)
    }

    private func ready() -> Summary { return self.summary() }
    private func waitingHistory(_ n: Int64) -> Summary { return self.summary(phase: .running, captured: n, scanned: false) }

    private func run(_ ex: ChatDeletionFakeExecutor, peer: PeerId? = nil, policy: Policy = Policy(), serverDelete: Bool = true, waitForHistory: Bool = true, allowIncomplete: Bool = false, maxAttempts: Int = 3) -> ChatDeletionPhaseRun {
        return ChatDeletionPhaseRun(softgramRunDeleteChatForCompanion(executor: ex, peerId: peer ?? self.peer, policy: policy, serverDeleteEnabled: serverDelete, waitForHistory: waitForHistory, allowIncompleteAttachments: allowIncomplete, maxRemovalAttempts: maxAttempts))
    }

    private func readyExecutor(removal: [DCC.RemovalResult] = [.removed]) -> ChatDeletionFakeExecutor {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.ready()) |> then(.never()) }
        ex.removalHandler = { i in .single(removal[min(i, removal.count - 1)]) }
        return ex
    }

    private func assertInvariants(_ run: ChatDeletionPhaseRun, file: StaticString = #filePath, line: UInt = #line) {
        let phases = run.phases
        XCTAssertEqual(Array(phases.prefix(2)), [.applyingPolicy, .preservingCopy], file: file, line: line)
        let terminals = phases.filter { $0.isTerminal }
        XCTAssertLessThanOrEqual(terminals.count, 1, file: file, line: line)
        if let last = phases.last, terminals.count == 1 {
            XCTAssertTrue(last.isTerminal, file: file, line: line)
        }
    }

    // eligibility

    func testNotEligibleEmitsOnlyFailureWithoutCallingExecutor() {
        for ns in [Namespaces.Peer.Empty] {
            let ex = ChatDeletionFakeExecutor()
            let run = self.run(ex, peer: peerOf(ns, 3))
            XCTAssertEqual(run.phases, [.failed(.notEligible)])
            XCTAssertTrue(run.completed)
            XCTAssertEqual(ex.log, [])
        }
    }

    func testAllCloudNamespacesAreEligible() {
        for ns in [Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel] {
            let p = peerOf(ns, 3)
            let ex = ChatDeletionFakeExecutor()
            ex.summaryHandler = { _ in .single(self.summary(top: .some(mid(p, 2)))) }
            let run = self.run(ex, peer: p)
            XCTAssertEqual(run.phases.first, .applyingPolicy, "ns \(ns)")
            XCTAssertTrue(run.completed)
        }
    }

    // happy path

    func testHappyPathSequenceAndArguments() {
        let ex = self.readyExecutor()
        var policy = Policy(enabled: false, limit: .bytes(999), savePhotos: false, pinnedOverride: true)
        policy.mode = .off
        let run = self.run(ex, policy: policy, allowIncomplete: true)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .copyComplete(topMessageId: self.top), .removingChat, .completed])
        XCTAssertTrue(run.completed)
        XCTAssertEqual(ex.appliedPolicies.count, 1)
        XCTAssertEqual(ex.appliedPolicies[0].0, self.peer)
        XCTAssertEqual(ex.appliedPolicies[0].1, DCC.effectivePolicy(policy))
        XCTAssertEqual(ex.appliedPolicies[0].1.mode, .full)
        XCTAssertEqual(ex.preservePeers, [self.peer])
        XCTAssertEqual(ex.summaryPeers, [self.peer])
        XCTAssertEqual(ex.removeCalls.count, 1)
        XCTAssertEqual(ex.removeCalls[0].peerId, self.peer)
        XCTAssertEqual(ex.removeCalls[0].top, self.top)
        XCTAssertTrue(ex.removeCalls[0].allowIncomplete)
        XCTAssertEqual(ex.log, ["apply", "preserve", "summary", "remove"])
        self.assertInvariants(run)
    }

    func testAllowIncompleteFalseIsForwardedToRemoval() {
        let ex = self.readyExecutor()
        _ = self.run(ex, allowIncomplete: false)
        XCTAssertEqual(ex.removeCalls.count, 1)
        XCTAssertFalse(ex.removeCalls[0].allowIncomplete)
    }

    func testAllowIncompleteTrueMakesFlowReadyWithSummaryProblems() {
        // The executor's summaries are evaluated by readiness(allowIncomplete: true): missing files do not block.
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.summary(unavailable: 2, missing: 1)) |> then(.never()) }
        let run = self.run(ex, allowIncomplete: true)
        XCTAssertEqual(run.phases.last, .completed)
        let ex2 = ChatDeletionFakeExecutor()
        ex2.summaryHandler = { _ in .single(self.summary(unavailable: 2, missing: 1)) |> then(.never()) }
        let run2 = self.run(ex2, allowIncomplete: false)
        XCTAssertEqual(run2.phases.last, .failed(.refused(.attachmentsIncomplete(unavailable: 2, lowSpace: 0, missingFiles: 1))))
        XCTAssertTrue(ex2.removeCalls.isEmpty)
    }

    func testNilTopCannotBeReadyAndIsRefused() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.summary(top: .some(nil))) }
        let run = self.run(ex)
        XCTAssertEqual(run.phases.last, .failed(.refused(.emptyHistory)))
        XCTAssertTrue(ex.removeCalls.isEmpty)
    }

    // preview switch

    func testServerDeleteDisabledFinishesPreviewWithoutRemoval() {
        let ex = self.readyExecutor()
        let run = self.run(ex, serverDelete: false)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .copyComplete(topMessageId: self.top), .previewFinished])
        XCTAssertTrue(run.completed)
        XCTAssertTrue(ex.removeCalls.isEmpty)
        XCTAssertEqual(ex.removeSubscriptions, 0)
        XCTAssertFalse(run.phases.contains(.removingChat))
        self.assertInvariants(run)
    }

    func testServerDeleteDisabledStillWaitsAndRefusesLikeEnabled() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.summary(protected: 2)) }
        let run = self.run(ex, serverDelete: false)
        XCTAssertEqual(run.phases.last, .failed(.refused(.protectedContent(count: 2))))
        XCTAssertEqual(ex.removeSubscriptions, 0)
    }

    // ordering / waiting for policy and preserve

    func testPreserveNotStartedUntilPolicyCompletes() {
        let ex = self.readyExecutor()
        let gate = ChatDeletionCompletionGate()
        ex.applyHandler = { gate.signal }
        let run = self.run(ex)
        XCTAssertEqual(run.phases, [.applyingPolicy])
        XCTAssertEqual(ex.preserveCount, 0)
        XCTAssertEqual(ex.summaryWatches, 0)
        gate.open()
        XCTAssertEqual(run.phases.last, .completed)
        XCTAssertEqual(ex.log, ["apply", "preserve", "summary", "remove"])
    }

    func testSummaryNotWatchedUntilPreserveCompletes() {
        let ex = self.readyExecutor()
        let gate = ChatDeletionCompletionGate()
        ex.preserveHandler = { _ in gate.signal }
        let run = self.run(ex)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy])
        XCTAssertEqual(ex.summaryWatches, 0)
        XCTAssertEqual(ex.removeSubscriptions, 0)
        gate.open()
        XCTAssertEqual(run.phases.last, .completed)
    }

    // waiting

    func testWaitForHistoryFalseFailsOnHistoryWait() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.waitingHistory(3)) |> then(.never()) }
        let run = self.run(ex, waitForHistory: false)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .failed(.refused(.historyIncomplete))])
        XCTAssertTrue(run.completed)
        XCTAssertEqual(ex.removeSubscriptions, 0)
        XCTAssertEqual(ex.summaryDisposed, 1)
    }

    func testWaitForHistoryFalseStillWaitsForAttachments() {
        let ex = ChatDeletionFakeExecutor()
        let promise = ValuePromise<Summary>(self.summary(pending: 2), ignoreRepeated: false)
        ex.summaryHandler = { _ in promise.get() }
        let run = self.run(ex, waitForHistory: false)
        XCTAssertEqual(run.phases.last, .waitingForAttachments(pending: 2))
        XCTAssertFalse(run.completed)
        promise.set(self.ready())
        XCTAssertEqual(run.phases.suffix(3), [.copyComplete(topMessageId: self.top), .removingChat, .completed])
    }

    func testWaitForHistoryTrueWaitsThenProceeds() {
        let ex = self.readyExecutor()
        let promise = ValuePromise<Summary>(self.waitingHistory(1), ignoreRepeated: false)
        ex.summaryHandler = { _ in promise.get() }
        let run = self.run(ex)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .waitingForHistory(messagesCaptured: 1)])
        XCTAssertFalse(run.completed)
        promise.set(self.waitingHistory(7))
        XCTAssertEqual(run.phases.last, .waitingForHistory(messagesCaptured: 7))
        promise.set(self.ready())
        XCTAssertEqual(run.phases.suffix(3), [.copyComplete(topMessageId: self.top), .removingChat, .completed])
        XCTAssertTrue(run.completed)
        XCTAssertEqual(ex.removeCalls.count, 1)
    }

    func testConsecutiveEqualWaitingPhasesEmittedOnce() {
        let ex = self.readyExecutor()
        let promise = ValuePromise<Summary>(self.waitingHistory(4), ignoreRepeated: false)
        ex.summaryHandler = { _ in promise.get() }
        let run = self.run(ex)
        promise.set(self.waitingHistory(4))
        promise.set(self.waitingHistory(4))
        XCTAssertEqual(run.phases.filter { $0 == .waitingForHistory(messagesCaptured: 4) }.count, 1)
        promise.set(self.summary(pending: 3))
        promise.set(self.summary(pending: 3))
        promise.set(self.summary(pending: 2))
        XCTAssertEqual(run.phases.suffix(3), [.waitingForHistory(messagesCaptured: 4), .waitingForAttachments(pending: 3), .waitingForAttachments(pending: 2)])
        XCTAssertEqual(run.phases.filter { $0 == .waitingForAttachments(pending: 3) }.count, 1)
    }

    func testWaitingPhaseRepeatsWhenInterleavedWithADifferentWait() {
        let ex = ChatDeletionFakeExecutor()
        let promise = ValuePromise<Summary>(self.waitingHistory(4), ignoreRepeated: false)
        ex.summaryHandler = { _ in promise.get() }
        let run = self.run(ex)
        promise.set(self.summary(pending: 1))
        promise.set(self.waitingHistory(4))
        XCTAssertEqual(Array(run.phases.dropFirst(2)), [.waitingForHistory(messagesCaptured: 4), .waitingForAttachments(pending: 1), .waitingForHistory(messagesCaptured: 4)])
    }

    func testWaitingThenRefusedFails() {
        let ex = ChatDeletionFakeExecutor()
        let promise = ValuePromise<Summary>(self.waitingHistory(1), ignoreRepeated: false)
        ex.summaryHandler = { _ in promise.get() }
        let run = self.run(ex)
        promise.set(self.summary(unavailable: 1))
        XCTAssertEqual(run.phases.last, .failed(.refused(.attachmentsIncomplete(unavailable: 1, lowSpace: 0, missingFiles: 0))))
        XCTAssertTrue(run.completed)
        XCTAssertEqual(ex.removeSubscriptions, 0)
        XCTAssertEqual(ex.summaryDisposed, 1)
        self.assertInvariants(run)
    }

    func testEveryRefusedProblemBecomesFailure() {
        let cases: [(Summary, Problem)] = [
            (self.summary(mode: .off), .copyNotFull),
            (self.summary(phase: .paused, reason: .lowSpace), .historyDownloadPaused(.lowSpace)),
            (self.summary(phase: .paused, reason: .limitReached), .historyDownloadPaused(.limitReached)),
            (self.summary(top: .some(nil)), .emptyHistory),
            (self.summary(protected: 1), .protectedContent(count: 1)),
            (self.summary(notCopied: 4), .messagesNotCopied(count: 4)),
            (self.summary(lowSpace: 1), .attachmentsIncomplete(unavailable: 0, lowSpace: 1, missingFiles: 0))
        ]
        for (s, problem) in cases {
            let ex = ChatDeletionFakeExecutor()
            ex.summaryHandler = { _ in .single(s) |> then(.never()) }
            let run = self.run(ex)
            XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .failed(.refused(problem))], "\(problem)")
            XCTAssertTrue(run.completed)
            XCTAssertTrue(ex.removeCalls.isEmpty)
            XCTAssertEqual(ex.summaryDisposed, 1)
        }
    }

    func testFailedBackfillIsRefusedWithItsError() {
        let ex = ChatDeletionFakeExecutor()
        let failed = Summary(mode: .full, backfillPhase: .failed, backfillPauseReason: nil, backfillLastError: "holesRemain", backfillMessagesCaptured: 2, topMessageId: self.top, scanned: false, localMessages: 0, messagesNotCopied: 0, protectedMessages: 0, pendingAttachments: 0, unavailableAttachments: 0, lowSpaceAttachments: 0, missingFiles: 0)
        ex.summaryHandler = { _ in .single(failed) }
        let run = self.run(ex)
        XCTAssertEqual(run.phases.last, .failed(.refused(.historyDownloadFailed("holesRemain"))))
    }

    func testSummaryCompletingBeforeAVerdictFailsHistoryIncomplete() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .complete() }
        let run = self.run(ex)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .failed(.refused(.historyIncomplete))])
        XCTAssertTrue(run.completed)
        XCTAssertEqual(ex.removeSubscriptions, 0)
    }

    func testSummaryCompletingAfterWaitingFailsHistoryIncomplete() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.waitingHistory(1)) }
        let run = self.run(ex)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .waitingForHistory(messagesCaptured: 1), .failed(.refused(.historyIncomplete))])
        XCTAssertTrue(run.completed)
    }

    func testReadyStopsWatchingAndIgnoresLaterSummaries() {
        let ex = self.readyExecutor()
        let promise = ValuePromise<Summary>(self.ready(), ignoreRepeated: false)
        ex.summaryHandler = { _ in promise.get() }
        let gate = ChatDeletionCompletionGate()
        ex.removalHandler = { _ in
            return Signal { subscriber in
                // not answered yet: the flow sits in removingChat
                _ = gate
                return EmptyDisposable
            }
        }
        let run = self.run(ex)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .copyComplete(topMessageId: self.top), .removingChat])
        XCTAssertEqual(ex.summaryDisposed, 1, "summary watch must be disposed once ready")
        promise.set(self.summary(protected: 9))
        promise.set(self.waitingHistory(2))
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .copyComplete(topMessageId: self.top), .removingChat])
        XCTAssertEqual(ex.summaryWatches, 1)
    }

    // removal results

    func testRemovalTakesFirstValueOnly() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.ready()) }
        ex.removalHandler = { _ in .single(.removed) |> then(.single(.failed(reason: "late"))) |> then(.single(.historyChanged)) }
        let run = self.run(ex)
        XCTAssertEqual(run.phases.suffix(2), [.removingChat, .completed])
        XCTAssertEqual(ex.removeSubscriptions, 1)
        XCTAssertEqual(ex.preserveCount, 1)
        XCTAssertTrue(run.completed)
    }

    func testRemovalRefusedBecomesRefusedFailure() {
        let ex = self.readyExecutor(removal: [.refused(.protectedContent(count: 3))])
        let run = self.run(ex)
        XCTAssertEqual(run.phases.suffix(2), [.removingChat, .failed(.refused(.protectedContent(count: 3)))])
        XCTAssertTrue(run.completed)
        self.assertInvariants(run)
    }

    func testRemovalFailedBecomesRemovalFailed() {
        let ex = self.readyExecutor(removal: [.failed(reason: "disk")])
        let run = self.run(ex)
        XCTAssertEqual(run.phases.suffix(2), [.removingChat, .failed(.removalFailed(reason: "disk"))])
        XCTAssertTrue(run.completed)
    }

    func testRemovalCompletingWithoutValueFailsWithFixedReason() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.ready()) }
        ex.removalHandler = { _ in .complete() }
        let run = self.run(ex)
        XCTAssertEqual(run.phases.suffix(2), [.removingChat, .failed(.removalFailed(reason: "The removal stopped before it was committed. Nothing was deleted."))])
        XCTAssertTrue(run.completed)
    }

    func testRemovalPendingStaysInRemovingChat() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { _ in .single(self.ready()) }
        ex.removalHandler = { _ in .never() }
        let run = self.run(ex)
        XCTAssertEqual(run.phases.last, .removingChat)
        XCTAssertFalse(run.completed)
        run.dispose()
        XCTAssertEqual(ex.removeDisposed, 1)
    }

    // history changed

    func testHistoryChangedThenRemovedRechecksWithFreshWatch() {
        let ex = ChatDeletionFakeExecutor()
        let newTop = mid(self.peer, 11)
        ex.summaryHandler = { i in .single(i == 0 ? self.ready() : self.summary(top: .some(newTop))) |> then(.never()) }
        ex.removalHandler = { i in .single(i == 0 ? .historyChanged : .removed) }
        let run = self.run(ex)
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .copyComplete(topMessageId: self.top), .removingChat, .copyComplete(topMessageId: newTop), .removingChat, .completed])
        XCTAssertEqual(ex.preserveCount, 2)
        XCTAssertEqual(ex.summaryWatches, 2)
        XCTAssertEqual(ex.removeCalls.map { $0.top }, [self.top, newTop])
        XCTAssertEqual(ex.log, ["apply", "preserve", "summary", "remove", "preserve", "summary", "remove"])
        XCTAssertEqual(ex.applyCount, 1)
        XCTAssertTrue(run.completed)
        self.assertInvariants(run)
    }

    func testWaitingDeduplicationStartsOverAfterHistoryChanged() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { i in
            if i == 0 { return .single(self.summary(pending: 2)) |> then(.single(self.ready())) |> then(.never()) }
            return .single(self.summary(pending: 2)) |> then(.single(self.ready())) |> then(.never())
        }
        ex.removalHandler = { i in .single(i == 0 ? .historyChanged : .removed) }
        let run = self.run(ex)
        XCTAssertEqual(run.phases.filter { $0 == .waitingForAttachments(pending: 2) }.count, 2)
        XCTAssertEqual(run.phases.last, .completed)
    }

    func testHistoryKeptChangingAfterThreeAttemptsByDefault() {
        let ex = self.readyExecutor(removal: [.historyChanged])
        let run = self.run(ex)
        XCTAssertEqual(run.phases.last, .failed(.historyKeptChanging))
        XCTAssertEqual(ex.removeCalls.count, 3)
        XCTAssertEqual(ex.preserveCount, 3, "initial preserve plus one per re-check")
        XCTAssertEqual(ex.summaryWatches, 3)
        XCTAssertTrue(run.completed)
        XCTAssertEqual(run.phases.filter { $0 == .removingChat }.count, 3)
        self.assertInvariants(run)
    }

    func testMaxRemovalAttemptsIsHonoredAndClampedToOne() {
        for (max, expectedCalls) in [(1, 1), (2, 2), (5, 5), (0, 1), (-3, 1)] {
            let ex = self.readyExecutor(removal: [.historyChanged])
            let run = self.run(ex, maxAttempts: max)
            XCTAssertEqual(run.phases.last, .failed(.historyKeptChanging), "max \(max)")
            XCTAssertEqual(ex.removeCalls.count, expectedCalls, "max \(max)")
            XCTAssertEqual(ex.preserveCount, expectedCalls, "max \(max)")
        }
    }

    func testRemovedOnLastAllowedAttemptSucceeds() {
        let ex = self.readyExecutor(removal: [.historyChanged, .historyChanged, .removed])
        let run = self.run(ex)
        XCTAssertEqual(run.phases.last, .completed)
        XCTAssertEqual(ex.removeCalls.count, 3)
    }

    func testHistoryChangedThenRefusedOnRecheck() {
        let ex = ChatDeletionFakeExecutor()
        ex.summaryHandler = { i in .single(i == 0 ? self.ready() : self.summary(protected: 1)) |> then(.never()) }
        ex.removalHandler = { _ in .single(.historyChanged) }
        let run = self.run(ex)
        XCTAssertEqual(run.phases.last, .failed(.refused(.protectedContent(count: 1))))
        XCTAssertEqual(ex.removeCalls.count, 1)
        XCTAssertEqual(ex.preserveCount, 2)
    }

    func testRemoveIsOnlyCalledAfterCopyCompleteAndRemovingChatInTheSameRound() {
        let ex = self.readyExecutor(removal: [.historyChanged, .removed])
        let run = self.run(ex)
        let phases = run.phases
        // every removingChat is directly preceded by a copyComplete
        for (i, p) in phases.enumerated() where p == .removingChat {
            XCTAssertGreaterThan(i, 0)
            if case .copyComplete = phases[i - 1] {} else { XCTFail("removingChat not preceded by copyComplete: \(phases)") }
        }
        XCTAssertEqual(ex.removeCalls.count, phases.filter { $0 == .removingChat }.count)
    }

    // disposal and cancellation

    func testDisposeWhileWaitingDisposesExecutorAndNeverRemoves() {
        let ex = self.readyExecutor()
        let promise = ValuePromise<Summary>(self.waitingHistory(1), ignoreRepeated: false)
        ex.summaryHandler = { _ in promise.get() }
        let run = self.run(ex)
        XCTAssertEqual(ex.summaryWatches, 1)
        run.dispose()
        XCTAssertEqual(ex.summaryDisposed, 1)
        promise.set(self.ready())
        XCTAssertEqual(ex.removeSubscriptions, 0)
        XCTAssertEqual(run.phases.last, .waitingForHistory(messagesCaptured: 1))
    }

    func testDisposeWhilePreservingAndApplyingNeverRemoves() {
        let ex = self.readyExecutor()
        let gate = ChatDeletionCompletionGate()
        ex.applyHandler = { gate.signal }
        let run = self.run(ex)
        run.dispose()
        gate.open()
        XCTAssertEqual(ex.preserveCount, 0)
        XCTAssertEqual(ex.removeSubscriptions, 0)

        let ex2 = self.readyExecutor()
        let gate2 = ChatDeletionCompletionGate()
        ex2.preserveHandler = { _ in gate2.signal }
        let run2 = self.run(ex2)
        run2.dispose()
        gate2.open()
        XCTAssertEqual(ex2.summaryWatches, 0)
        XCTAssertEqual(ex2.removeSubscriptions, 0)
    }

    // invariants over a matrix

    func testInvariantsHoldForManyScenarios() {
        let scenarios: [(String, [DCC.RemovalResult], Summary, Bool, Bool, Bool)] = [
            ("ready", [.removed], self.ready(), true, true, false),
            ("preview", [.removed], self.ready(), false, true, false),
            ("changing", [.historyChanged], self.ready(), true, true, false),
            ("refused", [.refused(.emptyHistory)], self.ready(), true, true, false),
            ("failed", [.failed(reason: "x")], self.ready(), true, true, false),
            ("waitNoHistory", [.removed], self.waitingHistory(1), true, false, false),
            ("unavailableAllowed", [.removed], self.summary(unavailable: 1), true, true, true),
            ("unavailableRefused", [.removed], self.summary(unavailable: 1), true, true, false)
        ]
        for (name, removal, summary, serverDelete, waitHistory, allow) in scenarios {
            let ex = ChatDeletionFakeExecutor()
            ex.summaryHandler = { _ in .single(summary) |> then(.never()) }
            ex.removalHandler = { i in .single(removal[min(i, removal.count - 1)]) }
            let run = self.run(ex, serverDelete: serverDelete, waitForHistory: waitHistory, allowIncomplete: allow)
            self.assertInvariants(run)
            XCTAssertTrue(run.phases.last?.isTerminal ?? false, name)
            XCTAssertTrue(run.completed, name)
            if !serverDelete { XCTAssertEqual(ex.removeSubscriptions, 0, name) }
        }
    }
}

// MARK: - F3 production summary and executor, F2 reader, F1 maintenance

final class SoftgramChatDeletionProductionContractTests: StateSyncTestCase {
    private var peerId: PeerId!
    private var savedReserve: Int64 = 0
    private let gb: Int64 = 1_073_741_824

    override func setUpWithError() throws {
        try super.setUpWithError()
        self.savedReserve = SoftgramChatLocalCopySpaceProbe.reserveBytes
        SoftgramChatLocalCopySpaceProbe.reserveBytes = 0
        SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = nil
        self.peerId = StateSyncFixture.userPeerId(9100 + Int64(arc4random_uniform(100000)))
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: self.peerId, firstName: "Peer")])
    }

    override func tearDown() {
        Support.overrideFreeSpace(nil)
        SoftgramChatLocalCopySpaceProbe.reserveBytes = self.savedReserve
        super.tearDown()
    }

    // helpers

    private var fullPolicy: Policy {
        var p = Policy()
        p.mode = .full
        return p
    }

    private func markComplete(_ peer: PeerId? = nil) {
        let p = peer ?? self.peerId!
        self.fixture.transaction { transaction -> Void in
            var s = SoftgramChatLocalCopyBackfillState()
            s.phase = "complete"
            s.beginningReached = true
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: p, state: s)
        }
    }

    private func prepareFullComplete(_ policy: Policy? = nil) {
        Support.setPolicy(self.fixture, peerId: self.peerId, policy ?? self.fullPolicy)
        self.markComplete()
    }

    @discardableResult
    private func put(_ n: Int32, text: String = "m", media: [Media] = [], flags: StoreMessageFlags = [], attributes: [MessageAttribute] = [], timestamp: Int32? = nil, capture: Bool = true) -> MessageId {
        let id = Support.store(self.fixture, peerId: self.peerId, id: n, timestamp: timestamp ?? (1_700_000_000 + n), authorId: self.peerId, text: text, media: media, attributes: attributes, flags: flags)
        if capture { Support.capture(self.fixture, ids: [id]) }
        return id
    }

    private func summary() -> Summary {
        return self.fixture.transaction { transaction -> Summary in
            return DCC.summary(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox, peerId: self.peerId)
        }!
    }

    private func executor(enabled: Bool = true, removed: @escaping (PeerId) -> Void = { _ in }) -> SoftgramDeleteChatForCompanionAccountExecutor {
        return SoftgramDeleteChatForCompanionAccountExecutor(postbox: self.fixture.postbox, remove: { transaction, peerId in
            removed(peerId)
            transaction.updatePeerChatListInclusion(peerId, inclusion: .notIncluded)
        }, serverDeleteEnabled: { enabled })
    }

    private func waitCompleted(_ signal: Signal<Never, NoError>, timeout: Double = 10.0, file: StaticString = #filePath, line: UInt = #line) {
        let semaphore = DispatchSemaphore(value: 0)
        let disposable = signal.start(completed: { semaphore.signal() })
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            XCTFail("signal did not complete", file: file, line: line)
        }
        disposable.dispose()
    }

    private func removeResult(_ ex: SoftgramDeleteChatForCompanionAccountExecutor, top: MessageId?, allow: Bool = false) -> DCC.RemovalResult? {
        return self.fixture.wait(ex.removeChat(peerId: self.peerId, expectedTopMessageId: top, allowIncompleteAttachments: allow), timeout: 15.0)
    }

    private func copyMessageCount() -> Int {
        return Support.count(self.fixture, peerId: self.peerId)
    }

    // MARK: summary

    func testSummaryWithoutPolicyIsNotScannedAndCountsAreZero() {
        self.put(1, capture: false)
        let s = self.summary()
        XCTAssertEqual(s.mode, .off)
        XCTAssertFalse(s.scanned)
        XCTAssertEqual(s.backfillPhase, .idle)
        XCTAssertEqual(s.backfillMessagesCaptured, 0)
        XCTAssertEqual(s.localMessages, 0)
        XCTAssertEqual(s.messagesNotCopied, 0)
        XCTAssertEqual(s.protectedMessages, 0)
        XCTAssertEqual(s.pendingAttachments + s.unavailableAttachments + s.lowSpaceAttachments + s.missingFiles, 0)
        XCTAssertEqual(s.topMessageId, mid(self.peerId, 1))
    }

    func testSummaryOffCopyIsNotScanned() {
        var p = Policy(); p.mode = .off
        Support.setPolicy(self.fixture, peerId: self.peerId, p)
        self.put(1)
        let s = self.summary()
        XCTAssertEqual(s.mode, .off)
        XCTAssertFalse(s.scanned)
        XCTAssertEqual(s.localMessages, 0)
    }

    func testSummaryFullButBackfillNotCompleteIsNotScanned() {
        Support.setPolicy(self.fixture, peerId: self.peerId, self.fullPolicy)
        self.fixture.transaction { transaction -> Void in
            var s = SoftgramChatLocalCopyBackfillState()
            s.phase = "running"
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: self.peerId, state: s)
        }
        self.put(1, capture: false)
        let s = self.summary()
        XCTAssertEqual(s.mode, .full)
        XCTAssertEqual(s.backfillPhase, .running)
        XCTAssertFalse(s.scanned)
        XCTAssertEqual(s.localMessages, 0)
        XCTAssertEqual(s.messagesNotCopied, 0)
    }

    func testSummaryReportsBackfillPauseReasonAndError() {
        Support.setPolicy(self.fixture, peerId: self.peerId, self.fullPolicy)
        self.fixture.transaction { transaction -> Void in
            var s = SoftgramChatLocalCopyBackfillState()
            s.phase = "paused"
            s.pauseReason = "network"
            s.messagesCaptured = 12
            s.lastError = "network"
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: self.peerId, state: s)
        }
        let s = self.summary()
        XCTAssertEqual(s.backfillPhase, .paused)
        XCTAssertEqual(s.backfillPauseReason, .network)
        XCTAssertEqual(s.backfillMessagesCaptured, 12)
        XCTAssertEqual(s.backfillLastError, "network")
        XCTAssertFalse(s.scanned)
    }

    func testSummaryFullCompleteAllCopiedIsReady() {
        self.prepareFullComplete()
        self.put(1); self.put(2); self.put(3)
        let s = self.summary()
        XCTAssertTrue(s.scanned)
        XCTAssertEqual(s.mode, .full)
        XCTAssertEqual(s.backfillPhase, .complete)
        XCTAssertEqual(s.localMessages, 3)
        XCTAssertEqual(s.messagesNotCopied, 0)
        XCTAssertEqual(s.topMessageId, mid(self.peerId, 3))
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: false), .ready)
    }

    func testSummaryCountsMessagesWithoutCopyRecord() {
        self.prepareFullComplete()
        self.put(1); self.put(2, capture: false); self.put(3, capture: false)
        let s = self.summary()
        XCTAssertEqual(s.localMessages, 3)
        XCTAssertEqual(s.messagesNotCopied, 2)
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: true), .refused(.messagesNotCopied(count: 2)))
    }

    func testSummaryProtectedMessagesCountedAndNotAsNotCopied() {
        self.prepareFullComplete()
        self.put(1)
        self.put(2, flags: [.CopyProtected], capture: false)
        self.put(3, attributes: [RestrictedContentMessageAttribute(rules: [RestrictionRule(platform: "all", reason: "x", text: "r")])], capture: false)
        let s = self.summary()
        XCTAssertEqual(s.localMessages, 3)
        XCTAssertEqual(s.protectedMessages, 2)
        XCTAssertEqual(s.messagesNotCopied, 0)
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: false), .refused(.protectedContent(count: 2)))
    }

    func testSummarySkipsUnsentSendingFailedMessages() {
        self.prepareFullComplete()
        self.put(1)
        self.put(2, flags: [.Unsent], capture: false)
        self.put(3, flags: [.Sending], capture: false)
        self.put(4, flags: [.Failed], capture: false)
        let s = self.summary()
        XCTAssertEqual(s.localMessages, 1)
        XCTAssertEqual(s.messagesNotCopied, 0)
        XCTAssertEqual(s.protectedMessages, 0)
    }

    func testSummaryMessagesTheDateLimitDoesNotKeepAreNotExpected() {
        var p = fullPolicy
        p.limit = .fromDate(1_700_000_100)
        self.prepareFullComplete(p)
        self.put(1, timestamp: 1_700_000_001)
        self.put(2, timestamp: 1_700_000_200)
        let s = self.summary()
        XCTAssertEqual(s.localMessages, 2)
        XCTAssertEqual(s.messagesNotCopied, 0, "an old message the policy does not keep is not expected in the copy")
        XCTAssertEqual(self.copyMessageCount(), 1)
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: false), .ready)
    }

    func testSummaryDateLimitMessageStillExpectedWhenNewer() {
        var p = fullPolicy
        p.limit = .fromDate(1_700_000_100)
        self.prepareFullComplete(p)
        self.put(2, timestamp: 1_700_000_200, capture: false)
        XCTAssertEqual(self.summary().messagesNotCopied, 1)
    }

    func testSummarySavedAttachmentsAreCompleteAndMissingFileIsDetected() throws {
        self.prepareFullComplete()
        let file = Support.makeFile(self.fixture, fileId: 9101, bytes: Data(repeating: 1, count: 500))
        self.put(1, media: [file])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let attachment = try XCTUnwrap(Support.messages(self.fixture, peerId: self.peerId).first?.attachments.first)
        XCTAssertEqual(attachment.status, .saved)
        XCTAssertEqual(attachment.byteSize, 500)
        var s = self.summary()
        XCTAssertEqual(s.missingFiles, 0)
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: false), .ready)

        let directory = Support.attachmentDirectoryRoot(self.fixture) + "/\(self.peerId.toInt64())/\(Namespaces.Message.Cloud)_1"
        let path = directory + "/att-\(attachment.mediaIndex)"
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "saved attachment path per contract: \(path)")
        try FileManager.default.removeItem(atPath: path)
        s = self.summary()
        XCTAssertEqual(s.missingFiles, 1)
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: false), .refused(.attachmentsIncomplete(unavailable: 0, lowSpace: 0, missingFiles: 1)))
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: true), .ready)
    }

    func testSummaryWrongSizedSavedFileCountsAsMissing() throws {
        self.prepareFullComplete()
        let file = Support.makeFile(self.fixture, fileId: 9102, bytes: Data(repeating: 2, count: 400))
        self.put(1, media: [file])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let attachment = try XCTUnwrap(Support.messages(self.fixture, peerId: self.peerId).first?.attachments.first)
        let path = Support.attachmentDirectoryRoot(self.fixture) + "/\(self.peerId.toInt64())/\(Namespaces.Message.Cloud)_1/att-\(attachment.mediaIndex)"
        try Data(repeating: 3, count: 10).write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(self.summary().missingFiles, 1)
    }

    func testSummaryMessageWithTwoMissingFilesCountsOnce() throws {
        self.prepareFullComplete()
        let a = Support.makeFile(self.fixture, fileId: 9103, bytes: Data(repeating: 1, count: 100))
        let b = Support.makeImage(self.fixture, imageId: 9104, bytes: Data(repeating: 2, count: 100))
        self.put(1, media: [a, b])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let attachments = try XCTUnwrap(Support.messages(self.fixture, peerId: self.peerId).first?.attachments)
        XCTAssertEqual(attachments.filter { $0.status == .saved }.count, 2)
        for attachment in attachments {
            let path = Support.attachmentDirectoryRoot(self.fixture) + "/\(self.peerId.toInt64())/\(Namespaces.Message.Cloud)_1/att-\(attachment.mediaIndex)"
            try FileManager.default.removeItem(atPath: path)
        }
        XCTAssertEqual(self.summary().missingFiles, 1)
    }

    func testSummaryUnavailableAttachmentCounted() {
        self.prepareFullComplete()
        let notDownloaded = Support.makeFile(self.fixture, fileId: 9105, bytes: nil, declaredSize: 1000)
        self.put(1, media: [notDownloaded])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let s = self.summary()
        XCTAssertEqual(s.unavailableAttachments, 1)
        XCTAssertEqual(s.pendingAttachments, 0)
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: false), .refused(.attachmentsIncomplete(unavailable: 1, lowSpace: 0, missingFiles: 0)))
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: true), .ready)
    }

    func testSummaryLowSpaceAttachmentCounted() {
        self.prepareFullComplete()
        Support.overrideFreeSpace(100)
        Support.setSpaceReserve(0)
        let file = Support.makeFile(self.fixture, fileId: 9106, bytes: Data(repeating: 1, count: 1000))
        self.put(1, media: [file])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let s = self.summary()
        XCTAssertEqual(s.lowSpaceAttachments, 1)
        XCTAssertEqual(s.unavailableAttachments, 0)
    }

    func testSummaryPolicySkippedKindsCountNothing() {
        var p = fullPolicy
        p.savePhotos = false
        self.prepareFullComplete(p)
        let image = Support.makeImage(self.fixture, imageId: 9107, bytes: Data(repeating: 1, count: 100))
        self.put(1, media: [image])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let attachments = Support.messages(self.fixture, peerId: self.peerId).first?.attachments ?? []
        XCTAssertEqual(attachments.map { $0.status }, [.skippedKindDisabled])
        let s = self.summary()
        XCTAssertEqual(s.pendingAttachments + s.unavailableAttachments + s.lowSpaceAttachments + s.missingFiles, 0)
        XCTAssertEqual(DCC.readiness(s, allowIncompleteAttachments: false), .ready)
    }

    func testSummarySizeLimitSkipCountsNothing() {
        var p = fullPolicy
        p.limit = .bytes(50)
        self.prepareFullComplete(p)
        let file = Support.makeFile(self.fixture, fileId: 9108, bytes: Data(repeating: 1, count: 5000))
        self.put(1, media: [file])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let attachments = Support.messages(self.fixture, peerId: self.peerId).first?.attachments ?? []
        XCTAssertEqual(attachments.map { $0.status }, [.skippedSizeLimit])
        let s = self.summary()
        XCTAssertEqual(s.pendingAttachments + s.unavailableAttachments + s.lowSpaceAttachments + s.missingFiles, 0)
    }

    func testSummaryIsReadOnly() {
        self.prepareFullComplete()
        self.put(1); self.put(2, capture: false)
        let before = Support.messages(self.fixture, peerId: self.peerId)
        let ledger = Support.state(self.fixture, peerId: self.peerId)?.ledger
        _ = self.summary()
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peerId), before)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peerId)?.ledger, ledger)
    }

    // MARK: executor applyPolicy / preserveCopy

    func testExecutorApplyPolicyWritesPolicyAndTurnsTheCopyOn() {
        var append = Policy(); append.mode = .off
        Support.setPolicy(self.fixture, peerId: self.peerId, append)
        let ex = self.executor()
        self.waitCompleted(ex.applyPolicy(peerId: self.peerId, policy: DCC.effectivePolicy(append)))
        let stored = self.fixture.transaction { SoftgramChatLocalCopyStore.policy(transaction: $0, peerId: self.peerId) }
        XCTAssertEqual(stored?.mode, .full)
        let state = self.fixture.transaction { SoftgramChatLocalCopyBackfillStore.state(transaction: $0, peerId: self.peerId) }
        // Step K: off -> on with no stored walk leaves the state absent/idle; the backfill manager starts it.
        XCTAssertTrue(state == nil || state?.phase == "idle" || state?.phase == "running")
    }

    func testExecutorApplyPolicyFullToFullKeepsCompleteState() {
        self.prepareFullComplete()
        let ex = self.executor()
        self.waitCompleted(ex.applyPolicy(peerId: self.peerId, policy: DCC.effectivePolicy(Policy())))
        let state = self.fixture.transaction { SoftgramChatLocalCopyBackfillStore.state(transaction: $0, peerId: self.peerId) }
        XCTAssertEqual(state?.phase, "complete")
    }

    func testExecutorPreserveCopyCapturesStoredMessagesWithoutRecord() {
        self.prepareFullComplete()
        self.put(1, text: "one")
        self.put(2, text: "two", capture: false)
        self.put(3, text: "three", capture: false)
        XCTAssertEqual(self.copyMessageCount(), 1)
        let ex = self.executor()
        self.waitCompleted(ex.preserveCopy(peerId: self.peerId))
        XCTAssertEqual(self.copyMessageCount(), 3)
        XCTAssertEqual(self.summary().messagesNotCopied, 0)
        XCTAssertEqual(Set(Support.messages(self.fixture, peerId: self.peerId).map { $0.text }), Set(["one", "two", "three"]))
    }

    func testExecutorPreserveCopyDoesNotDuplicateOrChangeExistingRecords() {
        self.prepareFullComplete()
        self.put(1, text: "one")
        let before = Support.messages(self.fixture, peerId: self.peerId)
        self.waitCompleted(self.executor().preserveCopy(peerId: self.peerId))
        self.waitCompleted(self.executor().preserveCopy(peerId: self.peerId))
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peerId), before)
    }

    func testExecutorPreserveCopyDoesNotCaptureProtectedMessages() {
        self.prepareFullComplete()
        self.put(1, flags: [.CopyProtected], capture: false)
        self.waitCompleted(self.executor().preserveCopy(peerId: self.peerId))
        XCTAssertEqual(self.copyMessageCount(), 0)
        XCTAssertEqual(self.summary().protectedMessages, 1)
    }

    func testExecutorPreserveCopyRetriesAttachmentsOfTheWholeCopy() throws {
        self.prepareFullComplete()
        let file = Support.makeFile(self.fixture, fileId: 9120, bytes: nil, declaredSize: 300)
        self.put(1, media: [file])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peerId).first?.attachments.first?.status, .unavailable)
        // The bytes arrive in the cache later.
        let resource = LocalFileMediaResource(fileId: 9120)
        self.fixture.postbox.mediaBox.storeResourceData(resource.id, data: Data(repeating: 4, count: 300), synchronous: true)
        self.waitCompleted(self.executor().preserveCopy(peerId: self.peerId))
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        self.fixture.eventually(timeout: 15.0) {
            return Support.messages(self.fixture, peerId: self.peerId).first?.attachments.first?.status == .saved
        }
        XCTAssertEqual(self.summary().unavailableAttachments, 0)
    }

    // MARK: executor removeChat

    func testRemoveChatDisabledGateFailsWithoutCallingRemove() {
        self.prepareFullComplete()
        self.put(1)
        var removed = 0
        let ex = self.executor(enabled: false, removed: { _ in removed += 1 })
        let result = self.removeResult(ex, top: mid(self.peerId, 1))
        XCTAssertEqual(result, .failed(reason: DCC.disabledReason))
        XCTAssertEqual(removed, 0)
        let inclusion = self.fixture.transaction { $0.getPeerChatListIndex(self.peerId) }
        _ = inclusion
        XCTAssertEqual(self.copyMessageCount(), 1)
    }

    func testRemoveChatDisabledGateIsCheckedEveryTime() {
        self.prepareFullComplete()
        self.put(1)
        var enabled = false
        var removed = 0
        let ex = SoftgramDeleteChatForCompanionAccountExecutor(postbox: self.fixture.postbox, remove: { _, _ in removed += 1 }, serverDeleteEnabled: { enabled })
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 1)), .failed(reason: DCC.disabledReason))
        enabled = true
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 1)), .removed)
        XCTAssertEqual(removed, 1)
    }

    func testRemoveChatReadyRemovesOnceAndKeepsTheCopy() {
        self.prepareFullComplete()
        self.put(1, text: "keep me")
        self.put(2, text: "and me")
        let ledgerBefore = Support.state(self.fixture, peerId: self.peerId)?.ledger
        let messagesBefore = Support.messages(self.fixture, peerId: self.peerId)
        var removedPeers: [PeerId] = []
        let ex = self.executor(removed: { removedPeers.append($0) })
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 2)), .removed)
        XCTAssertEqual(removedPeers, [self.peerId])
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peerId), messagesBefore)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peerId)?.ledger, ledgerBefore)
        let policy = self.fixture.transaction { SoftgramChatLocalCopyStore.policy(transaction: $0, peerId: self.peerId) }
        XCTAssertEqual(policy?.mode, .full)
    }

    func testRemoveChatTopMismatchIsHistoryChanged() {
        self.prepareFullComplete()
        self.put(1); self.put(2)
        var removed = 0
        let ex = self.executor(removed: { _ in removed += 1 })
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 1)), .historyChanged)
        XCTAssertEqual(self.removeResult(ex, top: nil), .historyChanged)
        XCTAssertEqual(removed, 0)
    }

    func testRemoveChatNewMessageAfterVerificationIsHistoryChanged() {
        self.prepareFullComplete()
        self.put(1)
        let verifiedTop = mid(self.peerId, 1)
        self.put(2, capture: false)
        let ex = self.executor()
        XCTAssertEqual(self.removeResult(ex, top: verifiedTop), .historyChanged)
    }

    func testRemoveChatWaitingReadinessIsHistoryChanged() {
        Support.setPolicy(self.fixture, peerId: self.peerId, self.fullPolicy)
        self.fixture.transaction { transaction -> Void in
            var s = SoftgramChatLocalCopyBackfillState()
            s.phase = "running"
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: self.peerId, state: s)
        }
        self.put(1)
        var removed = 0
        let ex = self.executor(removed: { _ in removed += 1 })
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 1)), .historyChanged)
        XCTAssertEqual(removed, 0)
    }

    func testRemoveChatRefusedProblemsAreReturned() {
        self.prepareFullComplete()
        self.put(1)
        self.put(2, flags: [.CopyProtected], capture: false)
        var removed = 0
        let ex = self.executor(removed: { _ in removed += 1 })
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 2)), .refused(.protectedContent(count: 1)))
        XCTAssertEqual(removed, 0)
    }

    func testRemoveChatNotFullCopyIsRefused() {
        var p = Policy(); p.mode = .off
        Support.setPolicy(self.fixture, peerId: self.peerId, p)
        self.put(1)
        let ex = self.executor()
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 1)), .refused(.copyNotFull))
    }

    func testRemoveChatEmptyHistoryIsRefused() {
        self.prepareFullComplete()
        var removed = 0
        let ex = self.executor(removed: { _ in removed += 1 })
        XCTAssertEqual(self.removeResult(ex, top: nil), .refused(.emptyHistory))
        XCTAssertEqual(removed, 0)
    }

    func testRemoveChatIncompleteAttachmentsRefusedUnlessAllowed() {
        self.prepareFullComplete()
        let file = Support.makeFile(self.fixture, fileId: 9130, bytes: nil, declaredSize: 100)
        self.put(1, media: [file])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        var removed = 0
        let ex = self.executor(removed: { _ in removed += 1 })
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 1), allow: false), .refused(.attachmentsIncomplete(unavailable: 1, lowSpace: 0, missingFiles: 0)))
        XCTAssertEqual(removed, 0)
        XCTAssertEqual(self.removeResult(ex, top: mid(self.peerId, 1), allow: true), .removed)
        XCTAssertEqual(removed, 1)
    }

    // MARK: full pipeline

    private func runPipeline(_ ex: SoftgramDeleteChatForCompanionAccountExecutor, serverDelete: Bool = true, waitForHistory: Bool = true) -> ChatDeletionPhaseRun {
        return ChatDeletionPhaseRun(softgramRunDeleteChatForCompanion(executor: ex, peerId: self.peerId, policy: Policy(), serverDeleteEnabled: serverDelete, waitForHistory: waitForHistory, allowIncompleteAttachments: false))
    }

    func testPipelineWaitsForBackfillThenDeletesAndKeepsCopy() {
        self.put(1, text: "first", capture: false)
        self.put(2, text: "second", capture: false)
        var removedPeers: [PeerId] = []
        let ex = self.executor(removed: { removedPeers.append($0) })
        let run = self.runPipeline(ex)
        self.fixture.eventually(timeout: 15.0) { run.phases.contains { if case .waitingForHistory = $0 { return true } else { return false } } }
        XCTAssertFalse(run.completed)
        XCTAssertTrue(removedPeers.isEmpty)
        XCTAssertEqual(run.phases.prefix(2).map { $0 }, [.applyingPolicy, .preservingCopy])
        let policy = self.fixture.transaction { SoftgramChatLocalCopyStore.policy(transaction: $0, peerId: self.peerId) }
        XCTAssertEqual(policy?.mode, .full)
        self.markComplete()
        self.fixture.eventually(timeout: 15.0) { run.completed }
        XCTAssertEqual(run.phases.suffix(3), [.copyComplete(topMessageId: mid(self.peerId, 2)), .removingChat, .completed])
        XCTAssertEqual(removedPeers, [self.peerId])
        XCTAssertEqual(self.copyMessageCount(), 2)
        XCTAssertGreaterThan(Support.state(self.fixture, peerId: self.peerId)?.ledger.textBytes ?? 0, 0)
        XCTAssertEqual(Set(Support.messages(self.fixture, peerId: self.peerId).map { $0.text }), Set(["first", "second"]))
        run.dispose()
    }

    func testPipelineWaitForHistoryFalseFailsAndDeletesNothing() {
        self.put(1, capture: false)
        var removed = 0
        let ex = self.executor(removed: { _ in removed += 1 })
        let run = self.runPipeline(ex, waitForHistory: false)
        self.fixture.eventually(timeout: 15.0) { run.completed }
        XCTAssertEqual(run.phases, [.applyingPolicy, .preservingCopy, .failed(.refused(.historyIncomplete))])
        XCTAssertEqual(removed, 0)
        XCTAssertEqual(self.copyMessageCount(), 1, "preservation stays applied")
        let policy = self.fixture.transaction { SoftgramChatLocalCopyStore.policy(transaction: $0, peerId: self.peerId) }
        XCTAssertEqual(policy?.mode, .full, "policy edit stays applied")
    }

    func testPipelineWithRealExecutorAndSwitchOffNeverDeletesSilently() {
        self.prepareFullComplete()
        self.put(1, capture: false)
        var removed = 0
        // serverDeleteEnabled false for the machine: preview only
        let ex = self.executor(enabled: true, removed: { _ in removed += 1 })
        let run = self.runPipeline(ex, serverDelete: false)
        self.fixture.eventually(timeout: 15.0) { run.completed }
        XCTAssertEqual(run.phases.last, .previewFinished)
        XCTAssertEqual(removed, 0)
        // and the executor's own gate, when the machine asks for removal but the switch is off
        let gated = self.executor(enabled: false, removed: { _ in removed += 1 })
        let run2 = self.runPipeline(gated, serverDelete: true)
        self.fixture.eventually(timeout: 15.0) { run2.completed }
        XCTAssertEqual(run2.phases.last, .failed(.removalFailed(reason: DCC.disabledReason)))
        XCTAssertEqual(removed, 0)
    }

    // MARK: F2 reader

    func testOverviewInputsReaderReflectsCatalogLedgerCountsAndLiveDialog() {
        let a = self.peerId!
        let b = StateSyncFixture.userPeerId(9500 + Int64(arc4random_uniform(1000)))
        let c = StateSyncFixture.userPeerId(9600 + Int64(arc4random_uniform(1000)))
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: b, firstName: "B"), StateSyncFixture.makeUser(id: c, firstName: "C")])
        Support.setPolicy(self.fixture, peerId: a, self.fullPolicy)
        Support.setPolicy(self.fixture, peerId: b, Policy(enabled: false))
        self.put(1, text: "hello")
        self.fixture.transaction { transaction -> Void in
            _ = SoftgramChatLocalCopyStore.adjustLedger(transaction: transaction, peerId: c) { $0.adjust(kind: .photo, bytes: 77) }
        }
        self.fixture.seedChat(peerId: a)
        let inputs = self.fixture.transaction { SoftgramChatLocalCopyOverview.inputs(transaction: $0) } ?? []
        XCTAssertEqual(inputs.map { $0.peerId }, Set([a, b, c]).sorted { $0.toInt64() < $1.toInt64() })
        let inputA = inputs.first { $0.peerId == a }
        XCTAssertEqual(inputA?.messageCount, 1)
        XCTAssertEqual(inputA?.hasLiveDialog, true)
        XCTAssertEqual(inputA?.policy.mode, .full)
        XCTAssertGreaterThan(inputA?.ledger.textBytes ?? 0, 0)
        let inputB = inputs.first { $0.peerId == b }
        XCTAssertEqual(inputB?.hasLiveDialog, false)
        XCTAssertEqual(inputB?.messageCount, 0)
        XCTAssertEqual(inputB?.policy.enabled, false)
        let inputC = inputs.first { $0.peerId == c }
        XCTAssertEqual(inputC?.ledger.bytes(for: .photo), 77)
        XCTAssertEqual(inputC?.policy.enabled, false, "absent policy reads as the default disabled policy")
        XCTAssertEqual(inputC?.hasLiveDialog, false)

        let overview = SoftgramChatLocalCopyOverview.build(inputs)
        XCTAssertEqual(Set(overview.rows.map { $0.peerId }), Set([a, c]), "b never stored anything and is disabled")
        XCTAssertEqual(overview.rows.first { $0.peerId == c }?.isRecording, false)
    }

    func testOverviewInputsReaderIsReadOnlyAndEmptyWithoutCatalog() {
        let inputs = self.fixture.transaction { SoftgramChatLocalCopyOverview.inputs(transaction: $0) } ?? [SoftgramChatLocalCopyOverviewInput(peerId: self.peerId, policy: Policy(), ledger: SoftgramChatLocalCopyLedger(), messageCount: 0, hasLiveDialog: false)]
        XCTAssertEqual(inputs, [])
        let catalog = self.fixture.transaction { SoftgramChatLocalCopyStore.peerIdsWithCopy(transaction: $0) }
        XCTAssertEqual(catalog, [])
    }

    func testInternalOverviewSignalEmitsAndUpdatesOnLedgerChange() {
        Support.setPolicy(self.fixture, peerId: self.peerId, self.fullPolicy)
        let recorder = self.fixture.observe(_internal_chatLocalCopyOverview(postbox: self.fixture.postbox))
        let first = recorder.wait(timeout: 10.0) { !$0.isEmpty }
        XCTAssertEqual(first.first?.rows.map { $0.peerId }, [self.peerId])
        self.put(1, text: "abc")
        let values = recorder.wait(timeout: 10.0) { $0.last?.rows.first?.messageCount == 1 }
        XCTAssertEqual(values.last?.rows.first?.messageCount, 1)
        for pair in zip(values, values.dropFirst()) {
            XCTAssertNotEqual(pair.0, pair.1, "distinctUntilChanged")
        }
    }

    // MARK: F1

    private func generationDirectory(_ peer: PeerId, _ id: MessageId, _ generation: String) -> String {
        return self.fixture.postbox.mediaBox.basePath + "-shadow/\(peer.toInt64())_\(id.namespace)_\(id.id).gen-\(generation)"
    }

    func testLegacyLimitPreferenceStillReadableAndWritable() {
        let saved = ShadowStorageSettings.limitGigabytes
        defer { ShadowStorageSettings.setLimitGigabytes(saved) }
        ShadowStorageSettings.setLimitGigabytes(10)
        XCTAssertEqual(ShadowStorageSettings.limitGigabytes, 10)
        ShadowStorageSettings.setLimitGigabytes(5)
        XCTAssertEqual(ShadowStorageSettings.limitGigabytes, 5)
    }

    func testManagedArchiveNeverEvictsOverLimitRecordsAndFinishesPendingCleanup() throws {
        let savedLimit = ShadowStorageSettings.limitGigabytes
        defer { ShadowStorageSettings.setLimitGigabytes(savedLimit) }
        ShadowStorageSettings.setLimitGigabytes(1)

        let peer = StateSyncFixture.userPeerId(9700 + Int64(arc4random_uniform(1000)))
        let ids = [MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 70), MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 71)]
        var records: [SoftgramArchivedMessage] = []
        var directories: [String] = []
        for (index, id) in ids.enumerated() {
            let generation = UUID().uuidString
            let directory = self.generationDirectory(peer, id, generation)
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let path = directory + "/sparse"
            FileManager.default.createFile(atPath: path, contents: nil)
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try handle.truncate(atOffset: 1_200_000_000)
            try handle.close()
            directories.append(directory)
            let value = SoftgramArchivedMessage(id: id, stableId: UInt32(id.id), timestamp: Int32(70 + index), threadId: nil, authorId: peer, text: "saved \(index)", isIncoming: true, isNotificationPreview: false)
            records.append(value.withMediaRecords([], incomplete: false, mediaCaptureId: nil, mediaStorageGeneration: generation))
        }

        // A journaled cleanup of a directory that must really be removed.
        let cleanupId = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 99)
        let cleanupGeneration = UUID().uuidString
        let cleanupDirectory = self.generationDirectory(peer, cleanupId, cleanupGeneration)
        try FileManager.default.createDirectory(atPath: cleanupDirectory, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: cleanupDirectory + "/data"))
        let reference = SoftgramShadowMediaReference(messageId: cleanupId, generation: cleanupGeneration)

        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer), entry: SoftgramMessageArchive.encodeRecords(records))
            SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: peer, messages: records)
            XCTAssertTrue(SoftgramArchiveCleanup.register(transaction: transaction, references: [reference]))
        }

        let disposable = managedSoftgramArchiveStorage(postbox: self.fixture.postbox).start()
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20.0) {
            return self.fixture.transaction { transaction -> Bool in
                return SoftgramArchiveCleanup.pending(transaction: transaction)?.isEmpty == true
            } ?? false
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanupDirectory), "journaled cleanup finished")
        // A settings change triggers a re-run: still nothing is evicted.
        ShadowStorageSettings.setLimitGigabytes(2)
        ShadowStorageSettings.setLimitGigabytes(1)
        Thread.sleep(forTimeInterval: 1.0)
        self.fixture.transaction { transaction -> Void in
            XCTAssertNotNil(transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peer)))
        }
        for directory in directories {
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory), "over-limit generation kept: \(directory)")
        }
    }

    func testChatLocalCopiesAreNotTouchedByArchiveMaintenance() {
        self.prepareFullComplete()
        self.put(1, text: "kept")
        let before = Support.messages(self.fixture, peerId: self.peerId)
        let savedLimit = ShadowStorageSettings.limitGigabytes
        defer { ShadowStorageSettings.setLimitGigabytes(savedLimit) }
        ShadowStorageSettings.setLimitGigabytes(1)
        let disposable = managedSoftgramArchiveStorage(postbox: self.fixture.postbox).start()
        defer { disposable.dispose() }
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peerId), before)
    }
}
