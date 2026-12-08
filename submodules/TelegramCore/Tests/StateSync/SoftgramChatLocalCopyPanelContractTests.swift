import Foundation
import XCTest
import Postbox
@testable import TelegramCore

/// Black-box tests of docs/contracts/step-d-chat-local-copy-panel.md (pure functions of SoftgramChatLocalCopyPanel).
final class SoftgramChatLocalCopyPanelContractTests: XCTestCase {
    typealias Panel = SoftgramChatLocalCopyPanel
    typealias Kind = SoftgramChatLocalCopyAttachmentKind
    typealias Status = SoftgramChatLocalCopyBackfillStatus

    private let gb: Int64 = 1_073_741_824

    // MARK: fixtures

    private func policy(_ mode: SoftgramChatLocalCopyMode, _ limit: SoftgramChatLocalCopyLimit = .none) -> SoftgramChatLocalCopyPolicy {
        var p = SoftgramChatLocalCopyPolicy(enabled: false, limit: limit)
        p.mode = mode
        return p
    }

    private func status(_ phase: Status.Phase, reason: Status.PauseReason? = nil, until: Int32? = nil, captured: Int64 = 0, oldest: Int32? = nil, error: String? = nil) -> Status {
        return Status(phase: phase, pauseReason: reason, pausedUntil: until, beginningReached: false, oldestMessageId: nil, oldestTimestamp: oldest, pagesFetched: 0, messagesSeen: 0, messagesCaptured: captured, noProgressCount: 0, lastError: error)
    }

    private func vd(_ p: SoftgramChatLocalCopyPolicy, ledger: SoftgramChatLocalCopyLedger = SoftgramChatLocalCopyLedger(), space: SoftgramChatLocalCopySpaceStatus = .none, backfill: Status? = nil) -> Panel.ViewData {
        return Panel.viewData(policy: p, ledger: ledger, spaceStatus: space, backfill: backfill)
    }

    private let allModes: [SoftgramChatLocalCopyMode] = [.off, .full]

    // MARK: eligibility

    func testPeerCanHaveCopyNamespaces() {
        let me = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(1))
        for ns in [Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel, Namespaces.Peer.SecretChat] {
            XCTAssertTrue(Panel.peerCanHaveCopy(peerId: PeerId(namespace: ns, id: PeerId.Id._internalFromInt64Value(5)), accountPeerId: me), "ns \(ns)")
        }
        XCTAssertFalse(Panel.peerCanHaveCopy(peerId: PeerId(namespace: Namespaces.Peer.Empty, id: PeerId.Id._internalFromInt64Value(5)), accountPeerId: me))
    }

    func testPeerCanHaveCopyRejectsSavedMessages() {
        let me = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(1))
        XCTAssertFalse(Panel.peerCanHaveCopy(peerId: me, accountPeerId: me))
        XCTAssertTrue(Panel.peerCanHaveCopy(peerId: PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(2)), accountPeerId: me))
    }

    func testPeerCanHaveCopySameIdOtherNamespaceIsNotSavedMessages() {
        let me = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(1))
        XCTAssertTrue(Panel.peerCanHaveCopy(peerId: PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(1)), accountPeerId: me))
        XCTAssertTrue(Panel.peerCanHaveCopy(peerId: PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(1)), accountPeerId: me))
    }

    // MARK: constants

    func testConstants() {
        XCTAssertEqual(Panel.bytesPerGigabyte, 1_073_741_824)
        XCTAssertEqual(Panel.defaultLimitBytes, 5 * 1_073_741_824)
        XCTAssertEqual(Panel.limitPresetGigabytes, [1, 2, 5, 10, 20, 50, 100])
        XCTAssertEqual(Panel.maximumLimitGigabytes, 1_000_000)
        XCTAssertEqual(Panel.LimitType.allCases, [.none, .size, .date])
    }

    // MARK: limitType

    func testLimitTypeMapping() {
        XCTAssertEqual(Panel.limitType(.none), .none)
        XCTAssertEqual(Panel.limitType(.bytes(100)), .size)
        XCTAssertEqual(Panel.limitType(.bytes(0)), .size)
        XCTAssertEqual(Panel.limitType(.fromDate(0)), .date)
        XCTAssertEqual(Panel.limitType(.fromDate(-5)), .date)
        XCTAssertEqual(Panel.limitType(.fromDate(Int32.max)), .date)
    }

    // MARK: backfillState

    func testBackfillStateNotFullIsNotApplicable() {
        let statuses: [Status?] = [nil, status(.idle), status(.running), status(.paused, reason: .network), status(.complete), status(.failed, error: "x")]
        for mode in [SoftgramChatLocalCopyMode.off] {
            for s in statuses {
                XCTAssertEqual(Panel.backfillState(mode: mode, status: s), .notApplicable)
            }
        }
    }

    func testBackfillStateFull() {
        XCTAssertEqual(Panel.backfillState(mode: .full, status: nil), .waiting)
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.idle)), .waiting)
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.running)), .running)
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.complete)), .complete)
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.failed, error: "boom")), .failed(lastError: "boom"))
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.failed)), .failed(lastError: nil))
    }

    func testBackfillStatePausedCarriesReasonAndUntil() {
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.paused, reason: .floodWait, until: 1234)), .paused(reason: .floodWait, until: 1234))
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.paused)), .paused(reason: nil, until: nil))
        for r in [Status.PauseReason.floodWait, .lowSpace, .limitReached, .network] {
            XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.paused, reason: r, until: 7)), .paused(reason: r, until: 7))
        }
    }

    func testBackfillStateIgnoresStalePauseReasonOnOtherPhases() {
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.running, reason: .lowSpace, until: 5)), .running)
        XCTAssertEqual(Panel.backfillState(mode: .full, status: status(.complete, reason: .network)), .complete)
    }

    // MARK: notice

    private func referenceNotice(mode: SoftgramChatLocalCopyMode, limit: SoftgramChatLocalCopyLimit, space: SoftgramChatLocalCopySpaceStatus.Reason?, backfill: Status?) -> Panel.Notice? {
        if mode == .off { return nil }
        var pause: Status.PauseReason?
        if mode == .full, let backfill, backfill.phase == .paused { pause = backfill.pauseReason }
        if space == .lowDeviceSpace || pause == .lowSpace { return .lowDeviceSpace }
        if case .bytes = limit, space == .sizeLimitReached || pause == .limitReached { return .sizeLimitReached }
        return nil
    }

    func testNoticeExhaustiveMatrixAgainstContractRules() {
        let limits: [SoftgramChatLocalCopyLimit] = [.none, .bytes(0), .bytes(1000), .fromDate(100)]
        let spaces: [SoftgramChatLocalCopySpaceStatus.Reason?] = [nil, .lowDeviceSpace, .sizeLimitReached]
        let phases: [Status.Phase] = [.idle, .running, .paused, .complete, .failed]
        let reasons: [Status.PauseReason?] = [nil, .floodWait, .lowSpace, .limitReached, .network]
        var backfills: [Status?] = [nil]
        for ph in phases { for r in reasons { backfills.append(status(ph, reason: r)) } }
        var count = 0
        for mode in allModes { for limit in limits { for sp in spaces { for b in backfills {
            let got = Panel.notice(policy: policy(mode, limit), spaceStatus: SoftgramChatLocalCopySpaceStatus(reason: sp), backfill: b)
            let want = referenceNotice(mode: mode, limit: limit, space: sp, backfill: b)
            XCTAssertEqual(got, want, "mode \(mode) limit \(limit) space \(String(describing: sp)) backfill \(String(describing: b?.phase)) \(String(describing: b?.pauseReason))")
            count += 1
        } } } }
        XCTAssertEqual(count, 2 * 4 * 3 * 26)
    }

    func testNoticeOffIsNilWhateverStatusesSay() {
        let b = status(.paused, reason: .lowSpace)
        XCTAssertNil(Panel.notice(policy: policy(.off, .bytes(10)), spaceStatus: SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace), backfill: b))
        XCTAssertNil(Panel.notice(policy: policy(.off, .bytes(10)), spaceStatus: SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached), backfill: status(.paused, reason: .limitReached)))
    }

    func testNoticeLowSpaceWinsOverSizeLimit() {
        XCTAssertEqual(Panel.notice(policy: policy(.full, .bytes(10)), spaceStatus: SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace), backfill: status(.paused, reason: .limitReached)), .lowDeviceSpace)
        XCTAssertEqual(Panel.notice(policy: policy(.full, .bytes(10)), spaceStatus: SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached), backfill: status(.paused, reason: .lowSpace)), .lowDeviceSpace)
    }

    func testNoticeSizeLimitOnlyWithSizeLimit() {
        let s = SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached)
        XCTAssertEqual(Panel.notice(policy: policy(.full, .bytes(1)), spaceStatus: s, backfill: nil), .sizeLimitReached)
        XCTAssertEqual(Panel.notice(policy: policy(.full, .bytes(0)), spaceStatus: s, backfill: nil), .sizeLimitReached)
        XCTAssertNil(Panel.notice(policy: policy(.full, .none), spaceStatus: s, backfill: nil))
        XCTAssertNil(Panel.notice(policy: policy(.full, .fromDate(5)), spaceStatus: s, backfill: nil))
        XCTAssertNil(Panel.notice(policy: policy(.full, .none), spaceStatus: .none, backfill: status(.paused, reason: .limitReached)))
        XCTAssertNil(Panel.notice(policy: policy(.full, .fromDate(5)), spaceStatus: .none, backfill: status(.paused, reason: .limitReached)))
    }

    func testNoticeLowSpaceIndependentOfLimitType() {
        for l in [SoftgramChatLocalCopyLimit.none, .bytes(5), .fromDate(5)] {
            XCTAssertEqual(Panel.notice(policy: policy(.full, l), spaceStatus: SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace), backfill: nil), .lowDeviceSpace)
        }
    }

    func testNoticePauseReasonIgnoredWhenOffAndNonPausedPhase() {
        XCTAssertNil(Panel.notice(policy: policy(.off, .bytes(5)), spaceStatus: .none, backfill: status(.paused, reason: .lowSpace)))
        XCTAssertNil(Panel.notice(policy: policy(.off, .bytes(5)), spaceStatus: .none, backfill: status(.paused, reason: .limitReached)))
        XCTAssertNil(Panel.notice(policy: policy(.full, .bytes(5)), spaceStatus: .none, backfill: status(.running, reason: .lowSpace)))
        XCTAssertNil(Panel.notice(policy: policy(.full, .bytes(5)), spaceStatus: .none, backfill: status(.failed, reason: .limitReached)))
    }

    func testNoticeFloodWaitAndNetworkNeverProduceNotice() {
        for r in [Status.PauseReason.floodWait, .network] {
            XCTAssertNil(Panel.notice(policy: policy(.full, .bytes(5)), spaceStatus: .none, backfill: status(.paused, reason: r, until: 99)))
        }
        XCTAssertNil(Panel.notice(policy: policy(.full, .bytes(5)), spaceStatus: .none, backfill: nil))
    }

    func testNoticeFullPausedByPauseReasonsAlone() {
        XCTAssertEqual(Panel.notice(policy: policy(.full, .none), spaceStatus: .none, backfill: status(.paused, reason: .lowSpace)), .lowDeviceSpace)
        XCTAssertEqual(Panel.notice(policy: policy(.full, .bytes(9)), spaceStatus: .none, backfill: status(.paused, reason: .limitReached)), .sizeLimitReached)
    }

    // MARK: viewData

    func testViewDataModeMapping() {
        for m in allModes { XCTAssertEqual(vd(policy(m)).mode, m) }
    }

    func testViewDataLimitMapping() {
        let none = vd(policy(.full, .none))
        XCTAssertEqual(none.limitType, .none); XCTAssertNil(none.limitBytes); XCTAssertNil(none.limitDate); XCTAssertNil(none.limitUsage)
        let size = vd(policy(.full, .bytes(1000)))
        XCTAssertEqual(size.limitType, .size); XCTAssertEqual(size.limitBytes, 1000); XCTAssertNil(size.limitDate)
        let zero = vd(policy(.full, .bytes(0)))
        XCTAssertEqual(zero.limitType, .size); XCTAssertEqual(zero.limitBytes, 0); XCTAssertNil(zero.limitUsage)
        for d in [Int32(0), -7, 1_700_000_000, Int32.max, Int32.min] {
            let date = vd(policy(.full, .fromDate(d)))
            XCTAssertEqual(date.limitType, .date); XCTAssertEqual(date.limitDate, d); XCTAssertNil(date.limitBytes); XCTAssertNil(date.limitUsage)
        }
    }

    func testViewDataLimitUsage() {
        let ledger = SoftgramChatLocalCopyLedger(textBytes: 100, attachmentBytes: [.photo: 150], revision: 1)
        XCTAssertEqual(vd(policy(.full, .bytes(1000)), ledger: ledger).limitUsage ?? -1, 0.25, accuracy: 1e-12)
        XCTAssertEqual(vd(policy(.full, .bytes(250)), ledger: ledger).limitUsage, 1.0)
        XCTAssertEqual(vd(policy(.full, .bytes(100)), ledger: ledger).limitUsage, 1.0)
        XCTAssertEqual(vd(policy(.full, .bytes(1)), ledger: ledger).limitUsage, 1.0)
        XCTAssertEqual(vd(policy(.full, .bytes(1000)), ledger: SoftgramChatLocalCopyLedger()).limitUsage, 0.0)
        XCTAssertNil(vd(policy(.full, .bytes(0)), ledger: ledger).limitUsage)
        XCTAssertNil(vd(policy(.full, .none), ledger: ledger).limitUsage)
        XCTAssertNil(vd(policy(.full, .fromDate(1)), ledger: ledger).limitUsage)
        XCTAssertEqual(vd(policy(.off, .bytes(500)), ledger: ledger).limitUsage ?? -1, 0.5, accuracy: 1e-12)
    }

    func testViewDataKindsOrderAndValues() {
        var p = policy(.full)
        p.savePhotos = false; p.saveVideos = true; p.saveFiles = false; p.saveVoiceAndRoundVideo = true
        p.saveAudio = false; p.saveStickersAndGifs = true; p.saveOther = false
        let ledger = SoftgramChatLocalCopyLedger(textBytes: 11, attachmentBytes: [.photo: 100, .audio: 7, .other: 3], revision: 2)
        let d = vd(p, ledger: ledger)
        XCTAssertEqual(d.kinds.count, 7)
        XCTAssertEqual(d.kinds.map { $0.kind }, Kind.allCases)
        XCTAssertEqual(Kind.allCases, [.photo, .video, .file, .voiceOrRoundVideo, .audio, .stickerOrGif, .other])
        for row in d.kinds {
            XCTAssertEqual(row.isSaved, p.saves(kind: row.kind))
            XCTAssertEqual(row.storedBytes, ledger.bytes(for: row.kind))
        }
        XCTAssertEqual(d.kinds.map { $0.isSaved }, [false, true, false, true, false, true, false])
        XCTAssertEqual(d.kinds.map { $0.storedBytes }, [100, 0, 0, 0, 7, 0, 3])
        XCTAssertEqual(d.totalBytes, 121)
        XCTAssertEqual(d.textBytes, 11)
    }

    func testViewDataKindsForEmptyLedgerAndDefaults() {
        let d = vd(.defaultValue)
        XCTAssertEqual(d.kinds.count, 7)
        XCTAssertTrue(d.kinds.allSatisfy { $0.storedBytes == 0 })
        XCTAssertEqual(d.totalBytes, 0); XCTAssertEqual(d.textBytes, 0)
        XCTAssertEqual(d.mode, .off)
        XCTAssertEqual(d.backfill, .notApplicable)
    }

    func testViewDataPinnedOverride() {
        var p = policy(.full)
        XCTAssertFalse(vd(p).pinnedOverride)
        p.pinnedOverride = true
        XCTAssertTrue(vd(p).pinnedOverride)
    }

    func testViewDataBackfillAndStatsFields() {
        let s = status(.running, captured: 42, oldest: 1_600_000_000)
        let d = vd(policy(.full), backfill: s)
        XCTAssertEqual(d.backfill, .running)
        XCTAssertEqual(d.messagesCaptured, 42)
        XCTAssertEqual(d.oldestTimestamp, 1_600_000_000)
        XCTAssertFalse(d.canRestartBackfill)

        let noOldest = vd(policy(.full), backfill: status(.running, captured: 3))
        XCTAssertEqual(noOldest.messagesCaptured, 3)
        XCTAssertNil(noOldest.oldestTimestamp)

        let nilStatus = vd(policy(.full), backfill: nil)
        XCTAssertEqual(nilStatus.backfill, .waiting)
        XCTAssertNil(nilStatus.messagesCaptured)
        XCTAssertNil(nilStatus.oldestTimestamp)
        XCTAssertTrue(nilStatus.canRestartBackfill)
    }

    func testViewDataNotApplicableHidesStatusStats() {
        for m in [SoftgramChatLocalCopyMode.off] {
            let d = vd(policy(m), backfill: status(.running, captured: 42, oldest: 5))
            XCTAssertEqual(d.backfill, .notApplicable)
            XCTAssertNil(d.messagesCaptured)
            XCTAssertNil(d.oldestTimestamp)
            XCTAssertFalse(d.canRestartBackfill)
        }
    }

    func testViewDataCanRestartBackfillPerState() {
        let cases: [(Status?, Bool)] = [
            (nil, true), (status(.idle), true), (status(.running), false), (status(.paused, reason: .network), true),
            (status(.paused), true), (status(.complete), true), (status(.failed), true)
        ]
        for (s, want) in cases {
            XCTAssertEqual(vd(policy(.full), backfill: s).canRestartBackfill, want, "\(String(describing: s?.phase))")
        }
        XCTAssertFalse(vd(policy(.off)).canRestartBackfill)
    }

    func testViewDataStatsForEachPhase() {
        for ph in [Status.Phase.idle, .paused, .complete, .failed] {
            let d = vd(policy(.full), backfill: status(ph, captured: 9, oldest: 77))
            XCTAssertEqual(d.messagesCaptured, 9)
            XCTAssertEqual(d.oldestTimestamp, 77)
        }
    }

    func testViewDataNoticeMatchesNoticeFunction() {
        let space = SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached)
        for m in allModes {
            for l in [SoftgramChatLocalCopyLimit.none, .bytes(10), .fromDate(1)] {
                for b in [nil, status(.paused, reason: .lowSpace), status(.paused, reason: .limitReached)] {
                    let p = policy(m, l)
                    XCTAssertEqual(vd(p, space: space, backfill: b).notice, Panel.notice(policy: p, spaceStatus: space, backfill: b))
                }
            }
        }
    }

    func testViewDataDeterministic() {
        let p = policy(.full, .bytes(500))
        let ledger = SoftgramChatLocalCopyLedger(textBytes: 5, attachmentBytes: [.video: 50], revision: 3)
        let s = status(.paused, reason: .floodWait, until: 10, captured: 4, oldest: 9)
        XCTAssertEqual(vd(p, ledger: ledger, backfill: s), vd(p, ledger: ledger, backfill: s))
        XCTAssertNotEqual(vd(p, ledger: ledger, backfill: s), vd(policy(.off, .bytes(500)), ledger: ledger, backfill: s))
    }

    // MARK: apply

    private func variants() -> [SoftgramChatLocalCopyPolicy] {
        var out: [SoftgramChatLocalCopyPolicy] = []
        for m in allModes { for l in [SoftgramChatLocalCopyLimit.none, .bytes(7), .fromDate(1234)] {
            var p = policy(m, l)
            p.saveVideos = false; p.pinnedOverride = true
            out.append(p)
            out.append(policy(m, l))
        } }
        return out
    }

    private func kindFlag(_ p: SoftgramChatLocalCopyPolicy, _ k: Kind) -> Bool { return p.saves(kind: k) }

    func testApplyModeMapsFlagsAndKeepsEverythingElse() {
        for base in variants() {
            for m in allModes {
                let r = Panel.apply(.mode(m), to: base)
                XCTAssertEqual(r.mode, m)
                XCTAssertEqual(r.enabled, m != .off)
                        XCTAssertEqual(r.limit, base.limit)
                XCTAssertEqual(r.pinnedOverride, base.pinnedOverride)
                for k in Kind.allCases { XCTAssertEqual(r.saves(kind: k), base.saves(kind: k)) }
            }
        }
    }

    func testApplyModeOffThenOnKeepsSettings() {
        var p = policy(.full, .bytes(99)); p.savePhotos = false; p.pinnedOverride = true
        let off = Panel.apply(.mode(.off), to: p)
        let back = Panel.apply(.mode(.full), to: off)
        XCTAssertEqual(back, p)
    }

    func testApplyLimitTypeSameTypeUnchanged() {
        let p1 = policy(.full, .bytes(777))
        XCTAssertEqual(Panel.apply(.limitType(.size, fallbackBytes: 5, fallbackDate: 9), to: p1), p1)
        let p2 = policy(.full, .fromDate(321))
        XCTAssertEqual(Panel.apply(.limitType(.date, fallbackBytes: 5, fallbackDate: 9), to: p2), p2)
        let p3 = policy(.full, .none)
        XCTAssertEqual(Panel.apply(.limitType(.none, fallbackBytes: 5, fallbackDate: 9), to: p3), p3)
        let p4 = policy(.full, .bytes(0))
        XCTAssertEqual(Panel.apply(.limitType(.size, fallbackBytes: 5, fallbackDate: 9), to: p4), p4)
    }

    func testApplyLimitTypeSwitches() {
        for base in [policy(.full, .none), policy(.full, .bytes(5)), policy(.full, .fromDate(5))] {
            let toNone = Panel.apply(.limitType(.none, fallbackBytes: 100, fallbackDate: 200), to: base)
            if Panel.limitType(base.limit) == .none { XCTAssertEqual(toNone, base) } else { XCTAssertEqual(toNone.limit, .none) }
            let toDate = Panel.apply(.limitType(.date, fallbackBytes: 100, fallbackDate: 200), to: base)
            if Panel.limitType(base.limit) == .date { XCTAssertEqual(toDate, base) } else { XCTAssertEqual(toDate.limit, .fromDate(200)) }
            let toSize = Panel.apply(.limitType(.size, fallbackBytes: 100, fallbackDate: 200), to: base)
            if Panel.limitType(base.limit) == .size { XCTAssertEqual(toSize, base) } else { XCTAssertEqual(toSize.limit, .bytes(100)) }
        }
    }

    func testApplyLimitTypeSizeFallbackNonPositiveUsesDefault() {
        for fb in [Int64(0), -1, Int64.min] {
            let r = Panel.apply(.limitType(.size, fallbackBytes: fb, fallbackDate: 1), to: policy(.full, .none))
            XCTAssertEqual(r.limit, .bytes(Panel.defaultLimitBytes))
        }
    }

    func testApplyLimitTypeDateAcceptsAnyFallback() {
        for d in [Int32(0), -3, Int32.max, Int32.min] {
            XCTAssertEqual(Panel.apply(.limitType(.date, fallbackBytes: 1, fallbackDate: d), to: policy(.full, .none)).limit, .fromDate(d))
        }
    }

    func testApplyLimitTypeKeepsOtherFields() {
        var base = policy(.full, .bytes(5)); base.saveOther = false; base.pinnedOverride = true
        let r = Panel.apply(.limitType(.date, fallbackBytes: 1, fallbackDate: 2), to: base)
        var expected = base; expected.limit = .fromDate(2)
        XCTAssertEqual(r, expected)
    }

    func testApplyLimitBytes() {
        XCTAssertEqual(Panel.apply(.limitBytes(123), to: policy(.full, .none)).limit, .bytes(123))
        XCTAssertEqual(Panel.apply(.limitBytes(123), to: policy(.full, .fromDate(4))).limit, .bytes(123))
        XCTAssertEqual(Panel.apply(.limitBytes(123), to: policy(.full, .bytes(9))).limit, .bytes(123))
        XCTAssertEqual(Panel.apply(.limitBytes(Int64.max), to: policy(.full, .none)).limit, .bytes(Int64.max))
        for b in [Int64(0), -1, Int64.min] {
            for base in [policy(.full, .none), policy(.full, .bytes(9)), policy(.full, .fromDate(4))] {
                XCTAssertEqual(Panel.apply(.limitBytes(b), to: base), base)
            }
        }
    }

    func testApplyLimitDate() {
        for d in [Int32(0), -5, 1_700_000_000, Int32.max] {
            XCTAssertEqual(Panel.apply(.limitDate(d), to: policy(.full, .none)).limit, .fromDate(d))
            XCTAssertEqual(Panel.apply(.limitDate(d), to: policy(.full, .bytes(5))).limit, .fromDate(d))
            XCTAssertEqual(Panel.apply(.limitDate(d), to: policy(.full, .fromDate(1))).limit, .fromDate(d))
        }
    }

    func testApplyKindToggleEveryKind() {
        for base in variants() {
            for k in Kind.allCases {
                for v in [true, false] {
                    let r = Panel.apply(.kind(k, v), to: base)
                    XCTAssertEqual(r.saves(kind: k), v)
                    for other in Kind.allCases where other != k { XCTAssertEqual(r.saves(kind: other), base.saves(kind: other)) }
                    XCTAssertEqual(r.mode, base.mode); XCTAssertEqual(r.limit, base.limit); XCTAssertEqual(r.pinnedOverride, base.pinnedOverride)
                }
            }
        }
    }

    func testApplyKindFieldMapping() {
        let base = SoftgramChatLocalCopyPolicy(enabled: true, limit: .none, savePhotos: false, saveVideos: false, saveFiles: false, saveVoiceAndRoundVideo: false, saveAudio: false, saveStickersAndGifs: false, saveOther: false, pinnedOverride: false)
        XCTAssertTrue(Panel.apply(.kind(.photo, true), to: base).savePhotos)
        XCTAssertTrue(Panel.apply(.kind(.video, true), to: base).saveVideos)
        XCTAssertTrue(Panel.apply(.kind(.file, true), to: base).saveFiles)
        XCTAssertTrue(Panel.apply(.kind(.voiceOrRoundVideo, true), to: base).saveVoiceAndRoundVideo)
        XCTAssertTrue(Panel.apply(.kind(.audio, true), to: base).saveAudio)
        XCTAssertTrue(Panel.apply(.kind(.stickerOrGif, true), to: base).saveStickersAndGifs)
        XCTAssertTrue(Panel.apply(.kind(.other, true), to: base).saveOther)
    }

    func testApplyPinnedOverride() {
        for base in variants() {
            for v in [true, false] {
                let r = Panel.apply(.pinnedOverride(v), to: base)
                XCTAssertEqual(r.pinnedOverride, v)
                var expected = base; expected.pinnedOverride = v
                XCTAssertEqual(r, expected)
            }
        }
    }

    func testApplyIdempotentForEveryEdit() {
        var edits: [Panel.Edit] = []
        for m in allModes { edits.append(.mode(m)) }
        for t in Panel.LimitType.allCases { edits.append(.limitType(t, fallbackBytes: 1000, fallbackDate: 500)); edits.append(.limitType(t, fallbackBytes: 0, fallbackDate: 0)) }
        edits += [.limitBytes(42), .limitBytes(0), .limitBytes(-3), .limitDate(77), .limitDate(0), .pinnedOverride(true), .pinnedOverride(false)]
        for k in Kind.allCases { edits.append(.kind(k, true)); edits.append(.kind(k, false)) }
        for base in variants() { for e in edits {
            let once = Panel.apply(e, to: base)
            XCTAssertEqual(Panel.apply(e, to: once), once, "\(e)")
        } }
    }

    func testApplyOnlyTouchesDescribedFields() {
        let base = variants()[3]
        func changedFields(_ r: SoftgramChatLocalCopyPolicy) -> Set<String> {
            var s = Set<String>()
            if r.enabled != base.enabled { s.insert("enabled") }
            if r.limit != base.limit { s.insert("limit") }
            if r.pinnedOverride != base.pinnedOverride { s.insert("pinned") }
            for k in Kind.allCases where r.saves(kind: k) != base.saves(kind: k) { s.insert("kind") }
            return s
        }
        XCTAssertTrue(changedFields(Panel.apply(.pinnedOverride(!base.pinnedOverride), to: base)).isSubset(of: ["pinned"]))
        XCTAssertTrue(changedFields(Panel.apply(.limitDate(5), to: base)).isSubset(of: ["limit"]))
        XCTAssertTrue(changedFields(Panel.apply(.limitBytes(5), to: base)).isSubset(of: ["limit"]))
        XCTAssertTrue(changedFields(Panel.apply(.kind(.audio, !base.saveAudio), to: base)).isSubset(of: ["kind"]))
        XCTAssertTrue(changedFields(Panel.apply(.mode(.off), to: base)).isSubset(of: ["enabled"]))
    }

    // MARK: formatBytes

    func testFormatBytesBasics() {
        XCTAssertEqual(Panel.formatBytes(0), "0 B")
        XCTAssertEqual(Panel.formatBytes(-1), "0 B")
        XCTAssertEqual(Panel.formatBytes(Int64.min), "0 B")
        XCTAssertEqual(Panel.formatBytes(1), "1 B")
        XCTAssertEqual(Panel.formatBytes(1023), "1023 B")
        XCTAssertEqual(Panel.formatBytes(1024), "1 KB")
        XCTAssertEqual(Panel.formatBytes(1536), "1.5 KB")
        XCTAssertEqual(Panel.formatBytes(1_048_576), "1 MB")
        XCTAssertEqual(Panel.formatBytes(5 * gb), "5 GB")
        XCTAssertEqual(Panel.formatBytes(1_610_612_736), "1.5 GB")
        XCTAssertEqual(Panel.formatBytes(1 << 40), "1 TB")
    }

    func testFormatBytesRounding() {
        XCTAssertEqual(Panel.formatBytes(10_230), "10 KB")
        XCTAssertEqual(Panel.formatBytes(10_240), "10 KB")
        XCTAssertEqual(Panel.formatBytes(15 * 1_048_576), "15 MB")
        XCTAssertEqual(Panel.formatBytes(1_024_000), "1000 KB")
        XCTAssertEqual(Panel.formatBytes(10_752), "11 KB")   // 10.5 KB, halves away from zero
        XCTAssertEqual(Panel.formatBytes(Int64(9.9 * 1_048_576)), "9.9 MB")
        XCTAssertEqual(Panel.formatBytes(2048), "2 KB")
        XCTAssertEqual(Panel.formatBytes(3 * 1024 + 512), "3.5 KB")
    }

    func testFormatBytesCarriesToNextUnit() {
        XCTAssertEqual(Panel.formatBytes(1_048_575), "1 MB")
        XCTAssertEqual(Panel.formatBytes(1_048_064), "1 MB")   // 1023.5 KB rounds to 1024
        XCTAssertEqual(Panel.formatBytes(1_048_063), "1023 KB")
        XCTAssertEqual(Panel.formatBytes(1_047_552), "1023 KB")
        XCTAssertEqual(Panel.formatBytes(gb - 1), "1 GB")
    }

    func testFormatBytesTerabytesAreLastUnit() {
        XCTAssertEqual(Panel.formatBytes(1 << 51), "2048 TB")
        XCTAssertEqual(Panel.formatBytes(Int64.max), "8388608 TB")
        XCTAssertEqual(Panel.formatBytes(5 << 40), "5 TB")
    }

    func testFormatBytesNeverEmitsOutOfRangeNumbers() {
        var b: Int64 = 1
        while b < Int64.max / 3 {
            for delta in [Int64(-1), 0, 1] {
                let s = Panel.formatBytes(b + delta)
                let parts = s.split(separator: " ")
                XCTAssertEqual(parts.count, 2, s)
                if parts.count == 2, let n = Double(parts[0]), parts[1] != "TB" { XCTAssertLessThan(n, 1024, s) }
                XCTAssertFalse(s.contains(","), s)
                XCTAssertFalse(s.hasSuffix(".0 \(parts.last ?? "")"), s)
            }
            b = b * 3 + 1
        }
    }

    // MARK: formatLimitGigabytes

    func testFormatLimitGigabytes() {
        XCTAssertEqual(Panel.formatLimitGigabytes(5 * gb), "5 GB")
        XCTAssertEqual(Panel.formatLimitGigabytes(gb), "1 GB")
        XCTAssertEqual(Panel.formatLimitGigabytes(gb + gb / 2), "1.5 GB")
        XCTAssertEqual(Panel.formatLimitGigabytes(gb / 4), "0.25 GB")
        XCTAssertEqual(Panel.formatLimitGigabytes(10 * gb + gb / 2), "10.5 GB")
        XCTAssertEqual(Panel.formatLimitGigabytes(0), "0 GB")
        XCTAssertEqual(Panel.formatLimitGigabytes(-5 * gb), "0 GB")
        XCTAssertEqual(Panel.formatLimitGigabytes(1), "0 GB")
        XCTAssertEqual(Panel.formatLimitGigabytes(100 * gb), "100 GB")
    }

    func testFormatLimitGigabytesPresets() {
        for g in Panel.limitPresetGigabytes {
            XCTAssertEqual(Panel.formatLimitGigabytes(g * gb), "\(g) GB")
        }
    }

    func testFormatLimitGigabytesDefault() {
        XCTAssertEqual(Panel.formatLimitGigabytes(Panel.defaultLimitBytes), "5 GB")
    }

    // MARK: parseLimitGigabytes

    func testParseLimitGigabytesExamples() {
        XCTAssertEqual(Panel.parseLimitGigabytes("5"), 5_368_709_120)
        XCTAssertEqual(Panel.parseLimitGigabytes(" 1,5 gb "), 1_610_612_736)
        XCTAssertEqual(Panel.parseLimitGigabytes("10GB"), 10 * gb)
        XCTAssertNil(Panel.parseLimitGigabytes("0"))
        XCTAssertNil(Panel.parseLimitGigabytes("1000001"))
    }

    func testParseLimitGigabytesAccepted() {
        XCTAssertEqual(Panel.parseLimitGigabytes("1."), gb)
        XCTAssertEqual(Panel.parseLimitGigabytes(".5"), gb / 2)
        XCTAssertEqual(Panel.parseLimitGigabytes("1,"), gb)
        XCTAssertEqual(Panel.parseLimitGigabytes(",5"), gb / 2)
        XCTAssertEqual(Panel.parseLimitGigabytes("5 GB"), 5 * gb)
        XCTAssertEqual(Panel.parseLimitGigabytes("5Gb"), 5 * gb)
        XCTAssertEqual(Panel.parseLimitGigabytes("5gB"), 5 * gb)
        XCTAssertEqual(Panel.parseLimitGigabytes("5 gb"), 5 * gb)
        XCTAssertEqual(Panel.parseLimitGigabytes("\n 2.5GB\t"), 2 * gb + gb / 2)
        XCTAssertEqual(Panel.parseLimitGigabytes("0.25"), gb / 4)
        XCTAssertEqual(Panel.parseLimitGigabytes("007"), 7 * gb)
        XCTAssertEqual(Panel.parseLimitGigabytes("1000000"), Int64(1_000_000) * gb)
        XCTAssertEqual(Panel.parseLimitGigabytes("1000000.0"), Int64(1_000_000) * gb)
        XCTAssertEqual(Panel.parseLimitGigabytes("1"), gb)
    }

    func testParseLimitGigabytesRejects() {
        let bad = ["", "   ", "gb", "GB", " gb ", "abc", "1e3", "1E3", "-1", "+2", "1.2.3", "1,2,3", "1.2,3", "1..2", ".", ",", ". gb",
                   "0.0", "0.", ".0", "-0", "1000000.5", "1000001", "5 MB", "5 g", "5 gbb", "gb5", "1 000", "5\u{0663}", "\u{0665}", "1_000", "0x10", "NaN", "inf", "5 GB GB", "5 b"]
        for s in bad { XCTAssertNil(Panel.parseLimitGigabytes(s), "'\(s)'") }
    }

    func testParseLimitGigabytesRoundsToZeroIsNil() {
        XCTAssertNil(Panel.parseLimitGigabytes("0.0000000001"))
    }

    func testParseLimitGigabytesRoundsToNearestByte() {
        // 0.000000001 GB = 1.0737... bytes -> 1
        XCTAssertEqual(Panel.parseLimitGigabytes("0.000000001"), 1)
    }

    func testParseFormatRoundTripForPresets() {
        for g in Panel.limitPresetGigabytes {
            XCTAssertEqual(Panel.parseLimitGigabytes(Panel.formatLimitGigabytes(g * gb)), g * gb)
        }
    }

    func testParseLimitResultAlwaysPositiveAndAtMost() {
        for s in ["0.5", "1", "999999.99", "1000000"] {
            let v = Panel.parseLimitGigabytes(s)
            XCTAssertNotNil(v, s)
            XCTAssertGreaterThan(v ?? 0, 0)
            XCTAssertLessThanOrEqual(v ?? Int64.max, Int64(1_000_000) * gb)
        }
    }
}
