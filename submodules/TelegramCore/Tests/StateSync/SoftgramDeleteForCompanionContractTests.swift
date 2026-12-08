import Foundation
import XCTest
import Postbox
import SwiftSignalKit
@testable import TelegramCore

/// Black-box tests of docs/contracts/step-e-delete-for-companion.md.

private typealias DFC = SoftgramDeleteForCompanion
private typealias Policy = SoftgramChatLocalCopyPolicy
private typealias Kind = SoftgramChatLocalCopyAttachmentKind

private func userPeer(_ n: Int64) -> PeerId {
    return PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(n))
}

private func peer(_ ns: PeerId.Namespace, _ n: Int64) -> PeerId {
    return PeerId(namespace: ns, id: PeerId.Id._internalFromInt64Value(n))
}

private func mid(_ p: PeerId, _ id: Int32, ns: Int32 = Namespaces.Message.Cloud) -> MessageId {
    return MessageId(peerId: p, namespace: ns, id: id)
}

private let gb: Int64 = 1_073_741_824

private func cand(_ id: MessageId, ts: Int32 = 1000, pinned: Bool = false, protected: Bool = false, _ atts: [DFC.AttachmentCandidate] = [], snap: Int64 = 0, unknown: Bool = false) -> DFC.MessageCandidate {
    return DFC.MessageCandidate(id: id, timestamp: ts, isPinned: pinned, isProtected: protected, attachments: atts, snapshotBytes: snap, snapshotHasUnknownSizes: unknown)
}

private func att(_ kind: Kind = .file, _ size: Int64?, saved: Bool = false) -> DFC.AttachmentCandidate {
    return DFC.AttachmentCandidate(kind: kind, byteSize: size, isSavedInCopy: saved)
}

private func enabledPolicy(_ limit: SoftgramChatLocalCopyLimit = .none, pinnedOverride: Bool = false) -> Policy {
    return Policy(enabled: true, limit: limit, pinnedOverride: pinnedOverride)
}

// MARK: - Pure functions

final class SoftgramDeleteForCompanionPureContractTests: XCTestCase {
    // MARK: switch

    // The user switched the shipped value to `.on` on 2026-12-07 to test on a second account.
    func testShippedSwitchIsOn() {
        XCTAssertEqual(softgramDeleteForCompanionAvailability, .on)
        XCTAssertTrue(softgramDeleteForCompanionEnabled)
        XCTAssertEqual(softgramDeleteForCompanionEnabled, softgramDeleteForCompanionAvailability == .on)
    }

    func testAvailabilityValuesAreDistinct() {
        let all: [SoftgramDeleteForCompanionAvailability] = [.off, .previewWithoutServerDelete, .on]
        for (i, a) in all.enumerated() {
            for (j, b) in all.enumerated() {
                XCTAssertEqual(a == b, i == j)
            }
        }
    }

    func testDisabledReasonText() {
        XCTAssertEqual(DFC.disabledReason, "Delete for companion is disabled. Nothing was deleted.")
    }

    // MARK: canOffer

    func testCanOfferHappyPaths() {
        let me = userPeer(1)
        for ns in [Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel] {
            let p = peer(ns, 7)
            XCTAssertTrue(DFC.canOffer(peerId: p, accountPeerId: me, messageIds: [mid(p, 1)]), "ns \(ns)")
            XCTAssertTrue(DFC.canOffer(peerId: p, accountPeerId: me, messageIds: [mid(p, 3), mid(p, 1), mid(p, 2)]))
        }
    }

    func testCanOfferRejectsEmpty() {
        XCTAssertFalse(DFC.canOffer(peerId: userPeer(2), accountPeerId: userPeer(1), messageIds: []))
    }

    func testCanOfferRejectsDuplicates() {
        let p = userPeer(2)
        XCTAssertFalse(DFC.canOffer(peerId: p, accountPeerId: userPeer(1), messageIds: [mid(p, 1), mid(p, 2), mid(p, 1)]))
    }

    func testCanOfferRejectsSavedMessages() {
        let me = userPeer(1)
        XCTAssertFalse(DFC.canOffer(peerId: me, accountPeerId: me, messageIds: [mid(me, 1)]))
    }

    func testCanOfferSameNumericIdOtherNamespaceIsNotSavedMessages() {
        let me = userPeer(1)
        let group = peer(Namespaces.Peer.CloudGroup, 1)
        XCTAssertTrue(DFC.canOffer(peerId: group, accountPeerId: me, messageIds: [mid(group, 1)]))
    }

    func testCanOfferRejectsSecretAndOtherPeerNamespaces() {
        let me = userPeer(1)
        for ns in [Namespaces.Peer.SecretChat, Namespaces.Peer.Empty] {
            let p = peer(ns, 9)
            XCTAssertFalse(DFC.canOffer(peerId: p, accountPeerId: me, messageIds: [mid(p, 1)]), "ns \(ns)")
            // Step G: a secret chat accepts SecretIncoming/Local ids (see step-g contract); other namespaces stay rejected.
            XCTAssertEqual(DFC.canOffer(peerId: p, accountPeerId: me, messageIds: [mid(p, 1, ns: Namespaces.Message.SecretIncoming)]), ns == Namespaces.Peer.SecretChat)
        }
    }

    func testCanOfferRejectsForeignPeerIds() {
        let p = userPeer(2)
        let other = userPeer(3)
        XCTAssertFalse(DFC.canOffer(peerId: p, accountPeerId: userPeer(1), messageIds: [mid(p, 1), mid(other, 2)]))
        XCTAssertFalse(DFC.canOffer(peerId: p, accountPeerId: userPeer(1), messageIds: [mid(other, 2)]))
    }

    func testCanOfferRejectsNonCloudMessageNamespaces() {
        let p = userPeer(2)
        for ns in [Namespaces.Message.Local, Namespaces.Message.ScheduledCloud, Namespaces.Message.SecretIncoming] {
            XCTAssertFalse(DFC.canOffer(peerId: p, accountPeerId: userPeer(1), messageIds: [mid(p, 1, ns: ns)]), "ns \(ns)")
            XCTAssertFalse(DFC.canOffer(peerId: p, accountPeerId: userPeer(1), messageIds: [mid(p, 1), mid(p, 2, ns: ns)]), "mixed ns \(ns)")
        }
    }

    func testCanOfferSameIdInDifferentNamespacesIsNotADuplicate() {
        let p = userPeer(2)
        // Second one is non-cloud so still false, but for the namespace reason; make sure no crash.
        XCTAssertFalse(DFC.canOffer(peerId: p, accountPeerId: userPeer(1), messageIds: [mid(p, 1), mid(p, 1, ns: Namespaces.Message.Local)]))
    }

    // MARK: effectivePolicy

    func testEffectivePolicyTurnsOffIntoOn() {
        let result = DFC.effectivePolicy(Policy.defaultValue)
        XCTAssertTrue(result.enabled)
        XCTAssertEqual(result.mode, .full)
    }

    func testEffectivePolicyOffWithLegacyBackfillFlagStillBecomesOn() {
        let p = Policy(enabled: false)
        let result = DFC.effectivePolicy(p)
        XCTAssertEqual(result.mode, .full)
        XCTAssertTrue(result.enabled)
    }

    func testEffectivePolicyKeepsOn() {
        var f = Policy(); f.mode = .full
        XCTAssertEqual(DFC.effectivePolicy(f), f)
        XCTAssertEqual(DFC.effectivePolicy(f).mode, .full)
    }

    func testEffectivePolicyKeepsEveryOtherField() {
        let original = Policy(enabled: false, limit: .bytes(12345), savePhotos: false, saveVideos: false, saveFiles: false, saveVoiceAndRoundVideo: false, saveAudio: false, saveStickersAndGifs: true, saveOther: false, pinnedOverride: true)
        let result = DFC.effectivePolicy(original)
        var expected = original
        expected.mode = .full
        XCTAssertEqual(result, expected)
        XCTAssertEqual(result.limit, .bytes(12345))
        XCTAssertFalse(result.savePhotos)
        XCTAssertTrue(result.saveStickersAndGifs)
        XCTAssertTrue(result.pinnedOverride)
        for limit in [SoftgramChatLocalCopyLimit.none, .bytes(0), .fromDate(77)] {
            var p = Policy(); p.limit = limit
            XCTAssertEqual(DFC.effectivePolicy(p).limit, limit)
        }
    }

    func testEffectivePolicyIsIdempotent() {
        for mode in [SoftgramChatLocalCopyMode.off, .full] {
            var p = Policy(limit: .fromDate(5)); p.mode = mode
            let once = DFC.effectivePolicy(p)
            XCTAssertEqual(DFC.effectivePolicy(once), once)
        }
    }

    func testEffectivePolicyNeverReturnsOff() {
        for mode in [SoftgramChatLocalCopyMode.off, .full] {
            var p = Policy(); p.mode = mode
            XCTAssertNotEqual(DFC.effectivePolicy(p).mode, .off)
        }
    }

    // MARK: growth estimate

    private func est(_ messages: [DFC.MessageCandidate], _ policy: Policy = enabledPolicy(), stored: Int64 = 0) -> DFC.GrowthEstimate {
        return DFC.growthEstimate(messages: messages, policy: policy, storedBytes: stored)
    }

    func testEstimateEmpty() {
        let e = est([])
        XCTAssertEqual(e, DFC.GrowthEstimate(localCopyBytes: 0, snapshotBytes: 0, totalBytes: 0, attachmentsToSave: 0, attachmentsWithUnknownSize: 0, attachmentsAlreadySaved: 0, attachmentsSkippedByPolicy: 0, messagesSkippedByPolicy: 0, protectedMessages: 0, snapshotHasUnknownSizes: false))
    }

    func testEstimateInputTypes() {
        let p = userPeer(2)
        let m = cand(mid(p, 1))
        let input = DFC.EstimateInput(messages: [m], storedBytes: 5)
        XCTAssertEqual(input.messages, [m])
        XCTAssertEqual(input.storedBytes, 5)
        XCTAssertEqual(att(.photo, 3), DFC.AttachmentCandidate(kind: .photo, byteSize: 3, isSavedInCopy: false))
    }

    func testEstimateSimpleSaveAndSnapshot() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.photo, 100), att(.file, 50)], snap: 400), cand(mid(p, 2), [], snap: 25)])
        XCTAssertEqual(e.localCopyBytes, 150)
        XCTAssertEqual(e.snapshotBytes, 425)
        XCTAssertEqual(e.totalBytes, 575)
        XCTAssertEqual(e.attachmentsToSave, 2)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 0)
        XCTAssertEqual(e.attachmentsWithUnknownSize, 0)
        XCTAssertEqual(e.attachmentsAlreadySaved, 0)
        XCTAssertEqual(e.messagesSkippedByPolicy, 0)
        XCTAssertEqual(e.protectedMessages, 0)
        XCTAssertFalse(e.snapshotHasUnknownSizes)
    }

    func testEstimateDisabledPolicyEstimatesAsAppendOnly() {
        let p = userPeer(2)
        let messages = [cand(mid(p, 1), [att(.photo, 100)])]
        let off = est(messages, Policy.defaultValue)
        XCTAssertEqual(off.attachmentsToSave, 1)
        XCTAssertEqual(off.localCopyBytes, 100)
        XCTAssertEqual(off, est(messages, enabledPolicy()))
    }

    func testEstimateKindDisabledIsSkipped() {
        let p = userPeer(2)
        var policy = enabledPolicy()
        policy.saveVideos = false
        let e = est([cand(mid(p, 1), [att(.video, 500), att(.photo, 10)])], policy)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 1)
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.localCopyBytes, 10)
        // Default: stickers/GIFs are off.
        let s = est([cand(mid(p, 1), [att(.stickerOrGif, 5)])])
        XCTAssertEqual(s.attachmentsSkippedByPolicy, 1)
        XCTAssertEqual(s.localCopyBytes, 0)
    }

    func testEstimateSizeLimitIsCumulativeAndExactFitIsAllowed() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, 60), att(.file, 40), att(.file, 1)])], enabledPolicy(.bytes(100)))
        XCTAssertEqual(e.attachmentsToSave, 2)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 1)
        XCTAssertEqual(e.localCopyBytes, 100)
    }

    func testEstimateSkippedAttachmentDoesNotMoveRunningTotal() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, 60), att(.file, 50), att(.file, 30)])], enabledPolicy(.bytes(100)))
        XCTAssertEqual(e.attachmentsToSave, 2)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 1)
        XCTAssertEqual(e.localCopyBytes, 90)
    }

    func testEstimateSizeLimitAcrossMessagesFollowsGivenOrder() {
        let p = userPeer(2)
        let a = cand(mid(p, 1), [att(.file, 70)])
        let b = cand(mid(p, 2), [att(.file, 70)])
        let first = est([a, b], enabledPolicy(.bytes(100)))
        XCTAssertEqual(first.attachmentsToSave, 1)
        XCTAssertEqual(first.attachmentsSkippedByPolicy, 1)
        XCTAssertEqual(first.localCopyBytes, 70)
    }

    func testEstimateStoredBytesCountTowardLimit() {
        let p = userPeer(2)
        let policy = enabledPolicy(.bytes(100))
        XCTAssertEqual(est([cand(mid(p, 1), [att(.file, 60)])], policy, stored: 50).attachmentsSkippedByPolicy, 1)
        XCTAssertEqual(est([cand(mid(p, 1), [att(.file, 50)])], policy, stored: 50).attachmentsToSave, 1)
    }

    func testEstimateNegativeStoredBytesTreatedAsZero() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, 100)])], enabledPolicy(.bytes(100)), stored: -500)
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.localCopyBytes, 100)
    }

    func testEstimateUnknownSizeSavedBelowLimit() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, nil), att(.file, 10)])], enabledPolicy(.bytes(100)), stored: 50)
        XCTAssertEqual(e.attachmentsToSave, 2)
        XCTAssertEqual(e.attachmentsWithUnknownSize, 1)
        XCTAssertEqual(e.localCopyBytes, 10)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 0)
    }

    func testEstimateUnknownSizeSkippedWhenLimitReached() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, nil)])], enabledPolicy(.bytes(100)), stored: 100)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 1)
        XCTAssertEqual(e.attachmentsWithUnknownSize, 0)
        XCTAssertEqual(e.attachmentsToSave, 0)
    }

    func testEstimateUnknownSizeWithoutLimitIsSavedAndCounted() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, nil)])])
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.attachmentsWithUnknownSize, 1)
        XCTAssertEqual(e.localCopyBytes, 0)
    }

    func testEstimateNegativeSizeCountsAsUnknown() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, -5)])])
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.attachmentsWithUnknownSize, 1)
        XCTAssertEqual(e.localCopyBytes, 0)
    }

    func testEstimateAlreadySavedAddsNothingAndDoesNotMoveRunningTotal() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, 90, saved: true), att(.file, 100)])], enabledPolicy(.bytes(100)))
        XCTAssertEqual(e.attachmentsAlreadySaved, 1)
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.localCopyBytes, 100)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 0)
    }

    func testEstimateAlreadySavedIgnoresKindToggle() {
        let p = userPeer(2)
        var policy = enabledPolicy()
        policy.saveFiles = false
        let e = est([cand(mid(p, 1), [att(.file, 10, saved: true)])], policy)
        XCTAssertEqual(e.attachmentsAlreadySaved, 1)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 0)
    }

    func testEstimatePinnedOverrideSavesRegardless() {
        let p = userPeer(2)
        var policy = enabledPolicy(.bytes(10), pinnedOverride: true)
        policy.saveFiles = false
        let pinned = cand(mid(p, 1), pinned: true, [att(.file, 1000)])
        let e = est([pinned], policy)
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.localCopyBytes, 1000)
        let notPinned = cand(mid(p, 2), [att(.file, 1000)])
        XCTAssertEqual(est([notPinned], policy).attachmentsSkippedByPolicy, 1)
        // pinned without the override toggle is treated as unpinned
        policy.pinnedOverride = false
        XCTAssertEqual(est([pinned], policy).attachmentsSkippedByPolicy, 1)
    }

    func testEstimatePinnedOverrideBeatsDateLimit() {
        let p = userPeer(2)
        let policy = enabledPolicy(.fromDate(5000), pinnedOverride: true)
        let e = est([cand(mid(p, 1), ts: 10, pinned: true, [att(.file, 7)])], policy)
        XCTAssertEqual(e.messagesSkippedByPolicy, 0)
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.localCopyBytes, 7)
    }

    func testEstimateDateLimitSkipsWholeMessageButSnapshotStillCounts() {
        let p = userPeer(2)
        let policy = enabledPolicy(.fromDate(1000))
        let old = cand(mid(p, 1), ts: 999, [att(.file, 100), att(.photo, nil)], snap: 300, unknown: true)
        let boundary = cand(mid(p, 2), ts: 1000, [att(.file, 5)], snap: 1)
        let e = est([old, boundary], policy)
        XCTAssertEqual(e.messagesSkippedByPolicy, 1)
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 0)
        XCTAssertEqual(e.attachmentsWithUnknownSize, 0)
        XCTAssertEqual(e.localCopyBytes, 5)
        XCTAssertEqual(e.snapshotBytes, 301)
        XCTAssertTrue(e.snapshotHasUnknownSizes)
        XCTAssertEqual(e.totalBytes, 306)
    }

    func testEstimateProtectedMessage() {
        let p = userPeer(2)
        let prot = cand(mid(p, 1), protected: true, [att(.file, 100), att(.file, nil, saved: true)], snap: 40, unknown: true)
        let e = est([prot, cand(mid(p, 2), [att(.file, 1)])])
        XCTAssertEqual(e.protectedMessages, 1)
        XCTAssertEqual(e.attachmentsToSave, 1)
        XCTAssertEqual(e.attachmentsAlreadySaved, 0)
        XCTAssertEqual(e.localCopyBytes, 1)
        XCTAssertEqual(e.snapshotBytes, 40)
        XCTAssertTrue(e.snapshotHasUnknownSizes)
        XCTAssertEqual(e.messagesSkippedByPolicy, 0)
    }

    func testEstimateProtectedAndOldCountsOnlyAsProtected() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), ts: 1, protected: true)], enabledPolicy(.fromDate(1000)))
        XCTAssertEqual(e.protectedMessages, 1)
        XCTAssertEqual(e.messagesSkippedByPolicy, 0)
    }

    func testEstimateSnapshotNegativeTreatedAsZeroAndSaturates() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), snap: -50), cand(mid(p, 2), snap: Int64.max), cand(mid(p, 3), snap: 10)])
        XCTAssertEqual(e.snapshotBytes, Int64.max)
        XCTAssertEqual(e.totalBytes, Int64.max)
        let n = est([cand(mid(p, 1), snap: -50)])
        XCTAssertEqual(n.snapshotBytes, 0)
        XCTAssertEqual(n.totalBytes, 0)
    }

    func testEstimateLocalCopySaturatesAndTotalSaturates() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, Int64.max), att(.file, Int64.max)], snap: 5)])
        XCTAssertEqual(e.localCopyBytes, Int64.max)
        XCTAssertEqual(e.totalBytes, Int64.max)
        XCTAssertEqual(e.attachmentsToSave, 2)
    }

    func testEstimateHugeSizeWithLimitIsSkipped() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.file, Int64.max)])], enabledPolicy(.bytes(100)), stored: 5)
        XCTAssertEqual(e.attachmentsSkippedByPolicy, 1)
        XCTAssertEqual(e.localCopyBytes, 0)
    }

    func testEstimateSnapshotUnknownFlagFromAnyMessage() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1)), cand(mid(p, 2), unknown: true), cand(mid(p, 3))])
        XCTAssertTrue(e.snapshotHasUnknownSizes)
        XCTAssertFalse(est([cand(mid(p, 1)), cand(mid(p, 2))]).snapshotHasUnknownSizes)
    }

    func testEstimateTotalIsLocalPlusSnapshot() {
        let p = userPeer(2)
        let e = est([cand(mid(p, 1), [att(.photo, 11)], snap: 22)])
        XCTAssertEqual(e.totalBytes, e.localCopyBytes + e.snapshotBytes)
        XCTAssertEqual(e.totalBytes, 33)
    }

    // MARK: growth text

    private func base(_ e: DFC.GrowthEstimate) -> String {
        let f = SoftgramChatLocalCopyPanel.formatBytes
        return "Shadow Storage will grow by about \(f(e.totalBytes)): \(f(e.localCopyBytes)) of attachments for this chat's local copy and \(f(e.snapshotBytes)) for the deleted messages shown in the chat."
    }

    private let tail = "The messages are saved on this device first, then deleted for everyone."

    private func estimate(local: Int64 = 0, snapshot: Int64 = 0, toSave: Int = 0, unknown: Int = 0, already: Int = 0, skipped: Int = 0, messagesSkipped: Int = 0, prot: Int = 0, snapUnknown: Bool = false) -> DFC.GrowthEstimate {
        return DFC.GrowthEstimate(localCopyBytes: local, snapshotBytes: snapshot, totalBytes: local + snapshot, attachmentsToSave: toSave, attachmentsWithUnknownSize: unknown, attachmentsAlreadySaved: already, attachmentsSkippedByPolicy: skipped, messagesSkippedByPolicy: messagesSkipped, protectedMessages: prot, snapshotHasUnknownSizes: snapUnknown)
    }

    func testGrowthTextPlain() {
        let e = estimate(local: 1536, snapshot: 1_048_576)
        XCTAssertEqual(DFC.growthText(e), base(e) + " " + tail)
        XCTAssertTrue(DFC.growthText(e).hasPrefix("Shadow Storage will grow by about "))
    }

    func testGrowthTextZero() {
        let e = estimate()
        XCTAssertEqual(DFC.growthText(e), base(e) + " " + tail)
        XCTAssertTrue(DFC.growthText(e).contains("0 B"))
    }

    func testGrowthTextUnknownFromAttachmentsOrSnapshot() {
        let a = estimate(local: 5, snapshot: 5, unknown: 2)
        XCTAssertEqual(DFC.growthText(a), base(a) + " Some attachment sizes are unknown and not included. " + tail)
        let b = estimate(local: 5, snapshot: 5, snapUnknown: true)
        XCTAssertEqual(DFC.growthText(b), base(b) + " Some attachment sizes are unknown and not included. " + tail)
        let both = estimate(unknown: 1, snapUnknown: true)
        XCTAssertEqual(DFC.growthText(both).components(separatedBy: "Some attachment sizes are unknown").count, 2)
    }

    func testGrowthTextOutsideDateLimit() {
        let e = estimate(local: 1, snapshot: 2, messagesSkipped: 3)
        XCTAssertEqual(DFC.growthText(e), base(e) + " 3 of the selected messages are outside the date limit and are kept only as deleted messages in the chat. " + tail)
    }

    func testGrowthTextProtected() {
        let e = estimate(prot: 1)
        XCTAssertEqual(DFC.growthText(e), base(e) + " Protected messages cannot be saved; nothing will be deleted while they are selected. " + tail)
    }

    func testGrowthTextAllPartsInOrder() {
        let e = estimate(local: 2048, snapshot: 3 * 1024 * 1024, unknown: 1, messagesSkipped: 4, prot: 2, snapUnknown: true)
        let expected = base(e) + " Some attachment sizes are unknown and not included. 4 of the selected messages are outside the date limit and are kept only as deleted messages in the chat. Protected messages cannot be saved; nothing will be deleted while they are selected. " + tail
        XCTAssertEqual(DFC.growthText(e), expected)
    }

    func testGrowthTextIgnoresCountsThatHaveNoSentence() {
        let e = estimate(toSave: 5, already: 3, skipped: 2)
        XCTAssertEqual(DFC.growthText(e), base(e) + " " + tail)
    }

    func testGrowthTextIsDeterministic() {
        let e = estimate(local: 99, snapshot: 100, unknown: 1)
        XCTAssertEqual(DFC.growthText(e), DFC.growthText(e))
    }

    // MARK: phases

    func testIsTerminal() {
        let all: [(DFC.Phase, Bool)] = [
            (.applyingPolicy, false), (.preservingCopy, false), (.copyDurable, false),
            (.preparingDeletion(completed: 1, total: 2), false), (.committing, false),
            (.deleting(operationId: "a", confirmed: 0, total: 1), false),
            (.completed(operationId: "a"), true), (.previewFinished, true),
            (.failed(.notEligible), true), (.failed(.copyNotDurable(.timedOut)), true),
            (.failed(.preparationFailed(reason: "x")), true),
            (.failed(.deletionFailed(operationId: "a", confirmed: 1, total: 2)), true)
        ]
        for (phase, terminal) in all {
            XCTAssertEqual(phase.isTerminal, terminal, "\(phase)")
        }
    }

    func testPhaseFromPreparationState() {
        XCTAssertEqual(DFC.phase(preparation: .preparing(completed: 1, total: 4), total: 9), .preparingDeletion(completed: 1, total: 4))
        XCTAssertEqual(DFC.phase(preparation: .committing, total: 9), .committing)
        XCTAssertEqual(DFC.phase(preparation: .queued(operationId: "op"), total: 9), .deleting(operationId: "op", confirmed: 0, total: 9))
        XCTAssertEqual(DFC.phase(preparation: .failed(reason: "boom"), total: 9), .failed(.preparationFailed(reason: "boom")))
    }

    private func status(_ state: ShadowDeletionStatus.State, completed: Int, ids: Int, op: String = "op") -> ShadowDeletionStatus {
        let p = userPeer(2)
        return ShadowDeletionStatus(operationId: op, peerId: p, messageIds: (0 ..< ids).map { mid(p, Int32($0 + 1)) }, completedCount: completed, state: state)
    }

    func testPhaseFromStatus() {
        XCTAssertEqual(DFC.phase(status: nil, operationId: "x", total: 3), .deleting(operationId: "x", confirmed: 0, total: 3))
        XCTAssertEqual(DFC.phase(status: status(.pending, completed: 1, ids: 3), operationId: "ignored", total: 99), .deleting(operationId: "op", confirmed: 1, total: 3))
        XCTAssertEqual(DFC.phase(status: status(.confirmed, completed: 3, ids: 3), operationId: "ignored", total: 99), .completed(operationId: "op"))
        XCTAssertEqual(DFC.phase(status: status(.failed, completed: 2, ids: 3), operationId: "ignored", total: 99), .failed(.deletionFailed(operationId: "op", confirmed: 2, total: 3)))
    }

    func testPhaseFromStatusClampsProgress() {
        XCTAssertEqual(DFC.phase(status: status(.pending, completed: -4, ids: 3), operationId: "x", total: 3), .deleting(operationId: "op", confirmed: 0, total: 3))
        XCTAssertEqual(DFC.phase(status: status(.pending, completed: 50, ids: 3), operationId: "x", total: 3), .deleting(operationId: "op", confirmed: 3, total: 3))
        XCTAssertEqual(DFC.phase(status: status(.failed, completed: 50, ids: 2), operationId: "x", total: 2), .failed(.deletionFailed(operationId: "op", confirmed: 2, total: 2)))
        XCTAssertEqual(DFC.phase(status: status(.failed, completed: -1, ids: 2), operationId: "x", total: 2), .failed(.deletionFailed(operationId: "op", confirmed: 0, total: 2)))
    }

    // MARK: resumeState

    func testResumeStateTable() {
        XCTAssertEqual(DFC.resumeState(journalHasOperation: false, status: nil), .nothingQueued)
        XCTAssertEqual(DFC.resumeState(journalHasOperation: true, status: nil), .preparationInterrupted)
        for journal in [false, true] {
            XCTAssertEqual(DFC.resumeState(journalHasOperation: journal, status: status(.pending, completed: 1, ids: 4)), .deletionPending(confirmed: 1, total: 4))
            XCTAssertEqual(DFC.resumeState(journalHasOperation: journal, status: status(.confirmed, completed: 4, ids: 4)), .deletionConfirmed)
            XCTAssertEqual(DFC.resumeState(journalHasOperation: journal, status: status(.failed, completed: 2, ids: 4)), .deletionFailed(confirmed: 2, total: 4))
        }
    }

    func testResumeStateClampsCounts() {
        XCTAssertEqual(DFC.resumeState(journalHasOperation: false, status: status(.pending, completed: 99, ids: 2)), .deletionPending(confirmed: 2, total: 2))
        XCTAssertEqual(DFC.resumeState(journalHasOperation: false, status: status(.failed, completed: -3, ids: 2)), .deletionFailed(confirmed: 0, total: 2))
    }
}

// MARK: - Verdict (needs a real archived message for the copy fixtures)

final class SoftgramDeleteForCompanionVerdictContractTests: StateSyncTestCase {
    private typealias Status = SoftgramChatLocalCopyAttachment.Status

    private var peerId: PeerId!
    private var archived: SoftgramArchivedMessage!

    override func setUpWithError() throws {
        try super.setUpWithError()
        self.peerId = StateSyncFixture.userPeerId(7001)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: self.peerId, firstName: "P")])
        let id = SoftgramChatLocalCopySupport.store(self.fixture, peerId: self.peerId, id: 900, timestamp: 1000, authorId: self.peerId, text: "fixture")
        self.archived = self.fixture.transaction { transaction -> SoftgramArchivedMessage? in
            return transaction.getMessage(id).flatMap { SoftgramArchivedMessage(message: $0) }
        } ?? nil
        XCTAssertNotNil(self.archived)
    }

    private func id(_ n: Int32) -> MessageId {
        return mid(self.peerId, n)
    }

    private func copy(_ n: Int32, _ statuses: [Status] = []) -> SoftgramChatLocalCopyMessage {
        let atts = statuses.enumerated().map { (i, s) in
            SoftgramChatLocalCopyAttachment(kind: .file, status: s, byteSize: s == .saved ? 10 : 0, mediaIndex: Int32(i))
        }
        return SoftgramChatLocalCopyMessage(id: self.id(n), timestamp: 1000, text: "t", isIncoming: true, authorId: nil, threadId: nil, attachments: atts, textBytes: 1, hasIncompleteAttachments: false, archivedMessage: self.archived)
    }

    private func verdict(_ selected: [Int32], candidates: [DFC.MessageCandidate]? = nil, policy: Policy = enabledPolicy(), copies: [SoftgramChatLocalCopyMessage] = [], missing: [Int32] = []) -> DFC.CopyVerdict {
        let cands = candidates ?? selected.map { cand(self.id($0)) }
        var map: [MessageId: SoftgramChatLocalCopyMessage] = [:]
        for c in copies { map[c.id] = c }
        return DFC.copyVerdict(selected: selected.map { self.id($0) }, messages: cands, policy: policy, copies: map, missingFiles: Set(missing.map { self.id($0) }))
    }

    func testEmptySelectionIsDurable() {
        XCTAssertEqual(self.verdict([]), .durable)
    }

    func testMessageWithRecordAndNoAttachmentsIsDurable() {
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1)]), .durable)
    }

    func testMissingCandidate() {
        XCTAssertEqual(self.verdict([1, 2], candidates: [cand(self.id(1))], copies: [self.copy(1), self.copy(2)]), .notDurable(.messageMissing(self.id(2))))
    }

    func testFirstCandidateWinsOnDuplicateIds() {
        let protectedFirst = [cand(self.id(1), protected: true), cand(self.id(1))]
        XCTAssertEqual(self.verdict([1], candidates: protectedFirst, copies: [self.copy(1)]), .notDurable(.protectedContent(self.id(1))))
        let normalFirst = [cand(self.id(1)), cand(self.id(1), protected: true)]
        XCTAssertEqual(self.verdict([1], candidates: normalFirst, copies: [self.copy(1)]), .durable)
    }

    func testProtectedBeatsMissingCopy() {
        XCTAssertEqual(self.verdict([1], candidates: [cand(self.id(1), protected: true)]), .notDurable(.protectedContent(self.id(1))))
    }

    func testProtectedBeatsDateSkip() {
        let policy = enabledPolicy(.fromDate(5000))
        XCTAssertEqual(self.verdict([1], candidates: [cand(self.id(1), ts: 1, protected: true)], policy: policy), .notDurable(.protectedContent(self.id(1))))
    }

    func testMessageNotCopied() {
        XCTAssertEqual(self.verdict([1]), .notDurable(.messageNotCopied(self.id(1))))
    }

    func testDateSkippedMessageWithoutRecordIsFine() {
        let policy = enabledPolicy(.fromDate(5000))
        XCTAssertEqual(self.verdict([1], candidates: [cand(self.id(1), ts: 10)], policy: policy), .durable)
    }

    func testDateSkippedMessageIgnoresRecordProblemsAndMissingFiles() {
        let policy = enabledPolicy(.fromDate(5000))
        XCTAssertEqual(self.verdict([1], candidates: [cand(self.id(1), ts: 10)], policy: policy, copies: [self.copy(1, [.unavailable])], missing: [1]), .durable)
    }

    func testPinnedOverrideMakesOldMessageExpected() {
        let policy = enabledPolicy(.fromDate(5000), pinnedOverride: true)
        XCTAssertEqual(self.verdict([1], candidates: [cand(self.id(1), ts: 10, pinned: true)], policy: policy), .notDurable(.messageNotCopied(self.id(1))))
    }

    func testDisabledPolicyIsEvaluatedAsAppendOnly() {
        XCTAssertEqual(self.verdict([1], policy: Policy.defaultValue), .notDurable(.messageNotCopied(self.id(1))))
        XCTAssertEqual(self.verdict([1], policy: Policy.defaultValue, copies: [self.copy(1)]), .durable)
    }

    func testMissingFileForKeptMessageWithRecord() {
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1, [.saved])], missing: [1]), .notDurable(.fileMissing(self.id(1))))
    }

    func testMissingFilesWithoutRecordReportsNotCopiedFirst() {
        XCTAssertEqual(self.verdict([1], missing: [1]), .notDurable(.messageNotCopied(self.id(1))))
    }

    func testMissingFilesOfUnselectedIdIsIgnored() {
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1, [.saved]), self.copy(2, [.saved])], missing: [2]), .durable)
    }

    func testFileMissingBeatsAttachmentStatuses() {
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1, [.unavailable])], missing: [1]), .notDurable(.fileMissing(self.id(1))))
    }

    func testPolicyOutcomeStatusesAreDurable() {
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1, [.saved, .skippedKindDisabled, .skippedSizeLimit])]), .durable)
    }

    func testPendingGivesPending() {
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1, [.saved, .pending])]), .pending)
    }

    func testUnavailableAndLowSpace() {
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1, [.unavailable])]), .notDurable(.attachmentUnavailable(self.id(1))))
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1, [.skippedLowSpace])]), .notDurable(.lowDeviceSpace(self.id(1))))
    }

    func testProblemInSameMessageBeatsEarlierPending() {
        XCTAssertEqual(self.verdict([1], copies: [self.copy(1, [.pending, .unavailable])]), .notDurable(.attachmentUnavailable(self.id(1))))
    }

    func testProblemInLaterMessageBeatsEarlierPending() {
        XCTAssertEqual(self.verdict([1, 2], copies: [self.copy(1, [.pending]), self.copy(2, [.skippedLowSpace])]), .notDurable(.lowDeviceSpace(self.id(2))))
        XCTAssertEqual(self.verdict([1, 2], copies: [self.copy(1, [.pending])]), .notDurable(.messageNotCopied(self.id(2))))
    }

    func testFirstProblemInSelectedOrderWins() {
        let copies = [self.copy(1, [.unavailable]), self.copy(2, [.skippedLowSpace])]
        XCTAssertEqual(self.verdict([1, 2], copies: copies), .notDurable(.attachmentUnavailable(self.id(1))))
        XCTAssertEqual(self.verdict([2, 1], copies: copies), .notDurable(.lowDeviceSpace(self.id(2))))
    }

    func testOrderFollowsSelectedNotCandidates() {
        let cands = [cand(self.id(2), protected: true), cand(self.id(1))]
        XCTAssertEqual(self.verdict([1, 2], candidates: cands, copies: [self.copy(1)]), .notDurable(.protectedContent(self.id(2))))
    }

    func testPendingOnlyWhenNoProblem() {
        XCTAssertEqual(self.verdict([1, 2], copies: [self.copy(1, [.pending]), self.copy(2, [.saved])]), .pending)
        XCTAssertEqual(self.verdict([1, 2], copies: [self.copy(1, [.saved]), self.copy(2, [.saved])]), .durable)
    }

    func testMessageMissingBeatsEarlierPending() {
        XCTAssertEqual(self.verdict([1, 2], candidates: [cand(self.id(1))], copies: [self.copy(1, [.pending])]), .notDurable(.messageMissing(self.id(2))))
    }
}

// MARK: - State machine

private final class Manual<T> {
    private(set) var subscribers: [Subscriber<T, NoError>] = []
    private(set) var disposedCount = 0
    var subscriptionCount: Int { return self.subscribers.count }
    var signal: Signal<T, NoError> {
        return Signal { subscriber in
            self.subscribers.append(subscriber)
            return ActionDisposable {
                self.disposedCount += 1
            }
        }
    }
    func next(_ value: T) { self.subscribers.last?.putNext(value) }
    func complete() { self.subscribers.last?.putCompletion() }
}

private final class FakeDeleteExecutor: SoftgramDeleteForCompanionExecutor {
    var log: (String) -> Void = { _ in }
    var applyCalls: [(PeerId, Policy)] = []
    var preserveCalls: [(PeerId, [MessageId], Policy)] = []
    var prepareCalls: [(PeerId, [MessageId])] = []
    var statusCalls: [String] = []

    var applyResult: () -> Signal<Never, NoError> = { .complete() }
    var preserveResult: () -> Signal<DFC.CopyVerdict, NoError> = { .single(.durable) }
    var prepareResult: () -> Signal<SoftgramShadowDeletionPreparationState, NoError> = { .single(.queued(operationId: "op")) }
    var statusResult: (String) -> Signal<ShadowDeletionStatus?, NoError> = { _ in .never() }

    var totalCalls: Int { return self.applyCalls.count + self.preserveCalls.count + self.prepareCalls.count + self.statusCalls.count }

    /// Calls are recorded when the returned signal is SUBSCRIBED (a cold signal may be created earlier).
    private func deferred<T>(_ record: @escaping () -> Void, _ make: @escaping () -> Signal<T, NoError>) -> Signal<T, NoError> {
        return Signal { subscriber in
            record()
            return make().start(next: { subscriber.putNext($0) }, completed: { subscriber.putCompletion() })
        }
    }

    func applyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError> {
        return self.deferred({ self.log("call:apply"); self.applyCalls.append((peerId, policy)) }, { self.applyResult() })
    }

    func preserveCopy(peerId: PeerId, messageIds: [MessageId], policy: SoftgramChatLocalCopyPolicy) -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> {
        return self.deferred({ self.log("call:preserve"); self.preserveCalls.append((peerId, messageIds, policy)) }, { self.preserveResult() })
    }

    func prepareDeletion(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError> {
        return self.deferred({ self.log("call:prepare"); self.prepareCalls.append((peerId, messageIds)) }, { self.prepareResult() })
    }

    func deletionStatus(operationId: String) -> Signal<ShadowDeletionStatus?, NoError> {
        return self.deferred({ self.log("call:status"); self.statusCalls.append(operationId) }, { self.statusResult(operationId) })
    }
}

private final class PhaseRecorder {
    var phases: [DFC.Phase] = []
    var completed = false
    var disposable: Disposable?
    init(_ signal: Signal<DFC.Phase, NoError>, onPhase: ((DFC.Phase) -> Void)? = nil) {
        self.disposable = signal.start(next: { [self] phase in
            self.phases.append(phase)
            onPhase?(phase)
        }, completed: { [self] in
            self.completed = true
        })
    }
    deinit { self.disposable?.dispose() }
}

final class SoftgramDeleteForCompanionStateMachineContractTests: XCTestCase {
    private let p = userPeer(31)

    private func ids(_ numbers: [Int32]) -> [MessageId] {
        return numbers.map { mid(self.p, $0) }
    }

    private func run(_ fake: FakeDeleteExecutor, ids numbers: [Int32] = [1, 2], policy: Policy = enabledPolicy(), peer: PeerId? = nil, rawIds: [MessageId]? = nil, enabled: Bool = true, onPhase: ((DFC.Phase) -> Void)? = nil) -> PhaseRecorder {
        let signal = softgramRunDeleteForCompanion(executor: fake, peerId: peer ?? self.p, messageIds: rawIds ?? self.ids(numbers), policy: policy, serverDeleteEnabled: enabled)
        return PhaseRecorder(signal, onPhase: onPhase)
    }

    private func pending(_ completed: Int, of total: Int = 2, op: String = "op") -> ShadowDeletionStatus {
        return ShadowDeletionStatus(operationId: op, peerId: self.p, messageIds: self.ids((0 ..< total).map { Int32($0 + 1) }), completedCount: completed, state: .pending)
    }

    private func final(_ state: ShadowDeletionStatus.State, _ completed: Int, of total: Int = 2, op: String = "op") -> ShadowDeletionStatus {
        return ShadowDeletionStatus(operationId: op, peerId: self.p, messageIds: self.ids((0 ..< total).map { Int32($0 + 1) }), completedCount: completed, state: state)
    }

    private let head: [DFC.Phase] = [.applyingPolicy, .preservingCopy]

    // MARK: eligibility

    private func assertNotEligible(_ fake: FakeDeleteExecutor, _ r: PhaseRecorder, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(r.phases, [.failed(.notEligible)], file: file, line: line)
        XCTAssertTrue(r.completed, file: file, line: line)
        XCTAssertEqual(fake.totalCalls, 0, file: file, line: line)
    }

    func testEmptySelectionIsNotEligible() {
        let fake = FakeDeleteExecutor()
        self.assertNotEligible(fake, self.run(fake, rawIds: []))
    }

    func testDuplicatesAreNotEligible() {
        let fake = FakeDeleteExecutor()
        self.assertNotEligible(fake, self.run(fake, rawIds: self.ids([1, 2, 1])))
    }

    func testForeignPeerIdIsNotEligible() {
        let fake = FakeDeleteExecutor()
        self.assertNotEligible(fake, self.run(fake, rawIds: [mid(self.p, 1), mid(userPeer(32), 2)]))
    }

    func testNonCloudNamespaceIsNotEligible() {
        for ns in [Namespaces.Message.Local, Namespaces.Message.ScheduledCloud, Namespaces.Message.SecretIncoming] {
            let fake = FakeDeleteExecutor()
            self.assertNotEligible(fake, self.run(fake, rawIds: [mid(self.p, 1), mid(self.p, 2, ns: ns)]))
        }
    }

    func testSecretAndOtherPeerNamespacesAreNotEligible() {
        for ns in [Namespaces.Peer.SecretChat, Namespaces.Peer.Empty] {
            let sp = peer(ns, 5)
            let fake = FakeDeleteExecutor()
            self.assertNotEligible(fake, self.run(fake, peer: sp, rawIds: [mid(sp, 1)]))
        }
    }

    func testAllCloudPeerKindsAreEligible() {
        for ns in [Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel] {
            let cp = peer(ns, 5)
            let fake = FakeDeleteExecutor()
            let r = self.run(fake, peer: cp, rawIds: [mid(cp, 1)], enabled: false)
            XCTAssertEqual(r.phases.last, .previewFinished, "ns \(ns)")
        }
    }

    func testAccountPeerCheckIsNotTheStateMachinesJob() {
        // Saved Messages style peer (the account's own user) passes the machine; only canOffer rejects it.
        let fake = FakeDeleteExecutor()
        let me = userPeer(1)
        let r = self.run(fake, peer: me, rawIds: [mid(me, 1)], enabled: false)
        XCTAssertEqual(r.phases, self.head + [.copyDurable, .previewFinished])
    }

    // MARK: happy path

    func testFullFlowPhasesAndArguments() {
        let fake = FakeDeleteExecutor()
        fake.prepareResult = { .single(.queued(operationId: "op")) }
        fake.statusResult = { _ in
            return Signal { subscriber in
                subscriber.putNext(self.pending(1))
                subscriber.putNext(self.final(.confirmed, 2))
                return EmptyDisposable
            }
        }
        let r = self.run(fake)
        XCTAssertEqual(r.phases, self.head + [.copyDurable, .deleting(operationId: "op", confirmed: 0, total: 2), .deleting(operationId: "op", confirmed: 1, total: 2), .completed(operationId: "op")])
        XCTAssertTrue(r.completed)
        XCTAssertEqual(fake.statusCalls, ["op"])
        XCTAssertEqual(fake.prepareCalls.count, 1)
    }

    func testOrderingPrepareDurableDeleteAck() {
        var events: [String] = []
        let fake = FakeDeleteExecutor()
        fake.log = { events.append($0) }
        fake.prepareResult = { .single(.queued(operationId: "op")) }
        fake.statusResult = { _ in .single(self.final(.confirmed, 2)) }
        let r = self.run(fake) { events.append("phase:\($0)") }
        XCTAssertTrue(r.completed)
        func idx(_ s: String) -> Int { return events.firstIndex(where: { $0.contains(s) }) ?? -1 }
        let apply = idx("call:apply"), preserve = idx("call:preserve"), durable = idx("copyDurable"), prepare = idx("call:prepare"), deleting = idx("phase:deleting"), status = idx("call:status"), done = idx("phase:completed")
        XCTAssertTrue(apply >= 0 && apply < preserve, "\(events)")
        XCTAssertLessThan(preserve, durable)
        XCTAssertLessThan(durable, prepare, "preparation only after the copy is durable: \(events)")
        XCTAssertLessThan(prepare, deleting)
        XCTAssertLessThan(deleting, status)
        XCTAssertLessThan(status, done)
        XCTAssertLessThan(idx("phase:applyingPolicy"), apply)
        XCTAssertLessThan(idx("phase:preservingCopy"), preserve)
    }

    func testIdsAreSortedAndEffectivePolicyIsPassed() {
        let fake = FakeDeleteExecutor()
        var policy = Policy(enabled: false, limit: .bytes(77), saveFiles: false, pinnedOverride: true)
        policy.mode = .off
        let r = self.run(fake, ids: [5, 3, 4], policy: policy)
        XCTAssertFalse(r.phases.isEmpty)
        let sorted = self.ids([3, 4, 5])
        let effective = DFC.effectivePolicy(policy)
        XCTAssertEqual(fake.applyCalls.count, 1)
        XCTAssertEqual(fake.applyCalls[0].0, self.p)
        XCTAssertEqual(fake.applyCalls[0].1, effective)
        XCTAssertEqual(fake.applyCalls[0].1.mode, .full)
        XCTAssertEqual(fake.preserveCalls.count, 1)
        XCTAssertEqual(fake.preserveCalls[0].1, sorted)
        XCTAssertEqual(fake.preserveCalls[0].2, effective)
        XCTAssertEqual(fake.prepareCalls.first?.1, sorted)
        XCTAssertEqual(r.phases[3], .deleting(operationId: "op", confirmed: 0, total: 3))
    }

    func testFullModePolicyPassedUnchanged() {
        let fake = FakeDeleteExecutor()
        var policy = Policy(); policy.mode = .full
        _ = self.run(fake, policy: policy, enabled: false)
        XCTAssertEqual(fake.applyCalls.first?.1, policy)
        XCTAssertEqual(fake.preserveCalls.first?.2, policy)
    }

    // MARK: preview

    func testPreviewPathNeverPreparesOrDeletes() {
        let fake = FakeDeleteExecutor()
        let r = self.run(fake, enabled: false)
        XCTAssertEqual(r.phases, self.head + [.copyDurable, .previewFinished])
        XCTAssertTrue(r.completed)
        XCTAssertTrue(fake.prepareCalls.isEmpty)
        XCTAssertTrue(fake.statusCalls.isEmpty)
        XCTAssertEqual(fake.applyCalls.count, 1)
        XCTAssertEqual(fake.preserveCalls.count, 1)
    }

    func testPreviewDoesNotPreviewWhenCopyNotDurable() {
        let fake = FakeDeleteExecutor()
        fake.preserveResult = { .single(.notDurable(.fileMissing(mid(self.p, 1)))) }
        let r = self.run(fake, enabled: false)
        XCTAssertEqual(r.phases, self.head + [.failed(.copyNotDurable(.fileMissing(mid(self.p, 1))))])
        XCTAssertTrue(fake.prepareCalls.isEmpty)
    }

    // MARK: durability failures: nothing is deleted

    func testEveryNotDurableProblemStopsBeforePrepare() {
        let m = mid(self.p, 1)
        let problems: [DFC.CopyProblem] = [.messageMissing(m), .protectedContent(m), .messageNotCopied(m), .attachmentUnavailable(m), .lowDeviceSpace(m), .fileMissing(m), .timedOut]
        for problem in problems {
            for enabled in [true, false] {
                let fake = FakeDeleteExecutor()
                fake.preserveResult = { .single(.notDurable(problem)) }
                let r = self.run(fake, enabled: enabled)
                XCTAssertEqual(r.phases, self.head + [.failed(.copyNotDurable(problem))], "\(problem)")
                XCTAssertTrue(r.completed)
                XCTAssertTrue(fake.prepareCalls.isEmpty, "nothing may be deleted: \(problem)")
                XCTAssertTrue(fake.statusCalls.isEmpty)
            }
        }
    }

    func testPendingVerdictIsTimedOut() {
        let fake = FakeDeleteExecutor()
        fake.preserveResult = { .single(.pending) }
        let r = self.run(fake)
        XCTAssertEqual(r.phases, self.head + [.failed(.copyNotDurable(.timedOut))])
        XCTAssertTrue(r.completed)
        XCTAssertTrue(fake.prepareCalls.isEmpty)
    }

    func testCompletionWithoutVerdictIsTimedOut() {
        let fake = FakeDeleteExecutor()
        fake.preserveResult = { .complete() }
        let r = self.run(fake)
        XCTAssertEqual(r.phases, self.head + [.failed(.copyNotDurable(.timedOut))])
        XCTAssertTrue(r.completed)
        XCTAssertTrue(fake.prepareCalls.isEmpty)
    }

    func testOnlyTheFirstVerdictCounts() {
        let manual = Manual<DFC.CopyVerdict>()
        let fake = FakeDeleteExecutor()
        fake.preserveResult = { manual.signal }
        let r = self.run(fake, enabled: false)
        XCTAssertEqual(r.phases, self.head)
        manual.next(.durable)
        manual.next(.notDurable(.timedOut))
        XCTAssertEqual(r.phases, self.head + [.copyDurable, .previewFinished])
        XCTAssertTrue(r.completed)

        let pendingFirst = Manual<DFC.CopyVerdict>()
        let fake2 = FakeDeleteExecutor()
        fake2.preserveResult = { pendingFirst.signal }
        let r2 = self.run(fake2)
        pendingFirst.next(.pending)
        pendingFirst.next(.durable)
        XCTAssertEqual(r2.phases, self.head + [.failed(.copyNotDurable(.timedOut))])
        XCTAssertTrue(fake2.prepareCalls.isEmpty)
    }

    func testApplyPolicyMustCompleteBeforeCopyIsPreserved() {
        let manual = Manual<Never>()
        let fake = FakeDeleteExecutor()
        fake.applyResult = { manual.signal }
        let r = self.run(fake)
        XCTAssertEqual(r.phases, [.applyingPolicy])
        XCTAssertEqual(fake.preserveCalls.count, 0)
        XCTAssertFalse(r.completed)
        manual.complete()
        XCTAssertEqual(r.phases.prefix(2), [.applyingPolicy, .preservingCopy])
        XCTAssertEqual(fake.preserveCalls.count, 1)
    }

    // MARK: preparation

    func testPreparationProgressIsMappedWithSelectionTotal() {
        let fake = FakeDeleteExecutor()
        fake.prepareResult = {
            return Signal { subscriber in
                subscriber.putNext(.preparing(completed: 0, total: 2))
                subscriber.putNext(.preparing(completed: 1, total: 2))
                subscriber.putNext(.committing)
                subscriber.putNext(.queued(operationId: "op9"))
                return EmptyDisposable
            }
        }
        let status = Manual<ShadowDeletionStatus?>()
        fake.statusResult = { _ in status.signal }
        let r = self.run(fake)
        XCTAssertEqual(r.phases, self.head + [.copyDurable, .preparingDeletion(completed: 0, total: 2), .preparingDeletion(completed: 1, total: 2), .committing, .deleting(operationId: "op9", confirmed: 0, total: 2)])
        XCTAssertFalse(r.completed)
        XCTAssertEqual(fake.statusCalls, ["op9"])
    }

    func testPreparationFailureReportsReason() {
        let fake = FakeDeleteExecutor()
        fake.prepareResult = {
            return Signal { subscriber in
                subscriber.putNext(.preparing(completed: 0, total: 2))
                subscriber.putNext(.failed(reason: "not enough space"))
                return EmptyDisposable
            }
        }
        let r = self.run(fake)
        XCTAssertEqual(r.phases, self.head + [.copyDurable, .preparingDeletion(completed: 0, total: 2), .failed(.preparationFailed(reason: "not enough space"))])
        XCTAssertTrue(r.completed)
        XCTAssertTrue(fake.statusCalls.isEmpty)
    }

    func testPreparationCompletingWithoutQueuedFails() {
        let reason = "The preparation stopped before the deletion was queued. Nothing was deleted."
        for result in [{ Signal<SoftgramShadowDeletionPreparationState, NoError>.complete() }, { Signal<SoftgramShadowDeletionPreparationState, NoError>.single(.committing) }] {
            let fake = FakeDeleteExecutor()
            fake.prepareResult = result
            let r = self.run(fake)
            XCTAssertEqual(r.phases.last, .failed(.preparationFailed(reason: reason)))
            XCTAssertTrue(r.completed)
            XCTAssertTrue(fake.statusCalls.isEmpty)
        }
    }

    func testPreparationCompletingAfterQueuedDoesNotFailWhileStatusIsOpen() {
        let status = Manual<ShadowDeletionStatus?>()
        let fake = FakeDeleteExecutor()
        fake.prepareResult = { .single(.queued(operationId: "op")) }
        fake.statusResult = { _ in status.signal }
        let r = self.run(fake)
        XCTAssertEqual(r.phases, self.head + [.copyDurable, .deleting(operationId: "op", confirmed: 0, total: 2)])
        XCTAssertFalse(r.completed)
        status.next(nil)
        XCTAssertEqual(r.phases.last, .deleting(operationId: "op", confirmed: 0, total: 2))
        XCTAssertFalse(r.completed)
    }

    // MARK: status observation

    func testStatusProgressDuplicatesAreEmittedAsDelivered() {
        let status = Manual<ShadowDeletionStatus?>()
        let fake = FakeDeleteExecutor()
        fake.statusResult = { _ in status.signal }
        let r = self.run(fake)
        status.next(nil)
        status.next(self.pending(0))
        status.next(self.pending(1))
        status.next(self.pending(1))
        let deleting = r.phases.compactMap { phase -> (Int, Int)? in
            if case let .deleting(_, confirmed, total) = phase { return (confirmed, total) }
            return nil
        }
        XCTAssertEqual(deleting.map { $0.0 }, [0, 0, 0, 1, 1])
        XCTAssertTrue(deleting.allSatisfy { $0.1 == 2 })
        XCTAssertFalse(r.completed, "pending/nil statuses keep the signal open")
    }

    func testConfirmedCompletesAndNothingFollows() {
        let status = Manual<ShadowDeletionStatus?>()
        let fake = FakeDeleteExecutor()
        fake.statusResult = { _ in status.signal }
        let r = self.run(fake)
        status.next(self.final(.confirmed, 2))
        status.next(self.pending(0))
        status.next(self.final(.failed, 0))
        XCTAssertEqual(r.phases.last, .completed(operationId: "op"))
        XCTAssertEqual(r.phases.filter { $0.isTerminal }.count, 1)
        XCTAssertTrue(r.completed)
    }

    func testPartialDeletionFailureReportsCounts() {
        let status = Manual<ShadowDeletionStatus?>()
        let fake = FakeDeleteExecutor()
        fake.statusResult = { _ in status.signal }
        let r = self.run(fake, ids: [1, 2, 3])
        status.next(self.pending(1, of: 3))
        status.next(self.final(.failed, 1, of: 3))
        XCTAssertEqual(r.phases.last, .failed(.deletionFailed(operationId: "op", confirmed: 1, total: 3)))
        XCTAssertTrue(r.completed)
        XCTAssertEqual(r.phases.filter { $0.isTerminal }.count, 1)
    }

    func testStatusProgressIsClamped() {
        let status = Manual<ShadowDeletionStatus?>()
        let fake = FakeDeleteExecutor()
        fake.statusResult = { _ in status.signal }
        let r = self.run(fake)
        status.next(self.final(.pending, 99))
        XCTAssertEqual(r.phases.last, .deleting(operationId: "op", confirmed: 2, total: 2))
    }

    func testStatusRequestedForTheQueuedOperationId() {
        let fake = FakeDeleteExecutor()
        fake.prepareResult = { .single(.queued(operationId: "operation-xyz")) }
        fake.statusResult = { id in .single(self.final(.confirmed, 2, op: id)) }
        let r = self.run(fake)
        XCTAssertEqual(fake.statusCalls, ["operation-xyz"])
        XCTAssertEqual(r.phases.last, .completed(operationId: "operation-xyz"))
    }

    // MARK: invariants over many scenarios

    func testEverySequenceHasAtMostOneTerminalPhaseAndItIsLast() {
        var results: [[DFC.Phase]] = []
        func add(_ configure: (FakeDeleteExecutor) -> Void, enabled: Bool = true) {
            let fake = FakeDeleteExecutor()
            configure(fake)
            results.append(self.run(fake, enabled: enabled).phases)
        }
        add({ _ in })
        add({ $0.statusResult = { _ in .single(self.final(.confirmed, 2)) } })
        add({ $0.statusResult = { _ in .single(self.final(.failed, 1)) } })
        add({ $0.preserveResult = { .single(.pending) } })
        add({ $0.preserveResult = { .complete() } })
        add({ $0.prepareResult = { .complete() } })
        add({ $0.prepareResult = { .single(.failed(reason: "x")) } })
        add({ _ in }, enabled: false)
        for phases in results {
            let terminals = phases.enumerated().filter { $0.element.isTerminal }
            XCTAssertLessThanOrEqual(terminals.count, 1, "\(phases)")
            if let t = terminals.first {
                XCTAssertEqual(t.offset, phases.count - 1, "\(phases)")
            }
            XCTAssertEqual(Array(phases.prefix(2)), self.head)
        }
    }

    // MARK: disposal

    func testDisposalDuringApplyPolicy() {
        let manual = Manual<Never>()
        let fake = FakeDeleteExecutor()
        fake.applyResult = { manual.signal }
        let r = self.run(fake)
        r.disposable?.dispose()
        XCTAssertEqual(manual.disposedCount, 1)
        XCTAssertEqual(fake.preserveCalls.count, 0)
    }

    func testDisposalDuringPreserve() {
        let manual = Manual<DFC.CopyVerdict>()
        let fake = FakeDeleteExecutor()
        fake.preserveResult = { manual.signal }
        let r = self.run(fake)
        XCTAssertEqual(manual.subscriptionCount, 1)
        r.disposable?.dispose()
        XCTAssertEqual(manual.disposedCount, 1)
        manual.next(.durable)
        XCTAssertEqual(r.phases, self.head)
        XCTAssertTrue(fake.prepareCalls.isEmpty)
    }

    func testDisposalDuringPreparation() {
        let manual = Manual<SoftgramShadowDeletionPreparationState>()
        let fake = FakeDeleteExecutor()
        fake.prepareResult = { manual.signal }
        let r = self.run(fake)
        manual.next(.preparing(completed: 0, total: 2))
        r.disposable?.dispose()
        XCTAssertEqual(manual.disposedCount, 1)
        let count = r.phases.count
        manual.next(.queued(operationId: "op"))
        XCTAssertEqual(r.phases.count, count)
        XCTAssertTrue(fake.statusCalls.isEmpty)
    }

    func testDisposalDuringStatusObservation() {
        let status = Manual<ShadowDeletionStatus?>()
        let fake = FakeDeleteExecutor()
        fake.statusResult = { _ in status.signal }
        let r = self.run(fake)
        XCTAssertEqual(status.subscriptionCount, 1)
        r.disposable?.dispose()
        XCTAssertEqual(status.disposedCount, 1)
        let count = r.phases.count
        status.next(self.final(.confirmed, 2))
        XCTAssertEqual(r.phases.count, count)
    }

    func testEachExecutorSignalIsSubscribedOnce() {
        let fake = FakeDeleteExecutor()
        fake.statusResult = { _ in .single(self.final(.confirmed, 2)) }
        _ = self.run(fake)
        XCTAssertEqual(fake.applyCalls.count, 1)
        XCTAssertEqual(fake.preserveCalls.count, 1)
        XCTAssertEqual(fake.prepareCalls.count, 1)
        XCTAssertEqual(fake.statusCalls.count, 1)
    }
}

// MARK: - Production executor

final class SoftgramDeleteForCompanionExecutorContractTests: StateSyncTestCase {
    private typealias Support = SoftgramChatLocalCopySupport
    private var savedReserve: Int64 = 0
    private var peerId: PeerId!

    override func setUpWithError() throws {
        try super.setUpWithError()
        self.savedReserve = SoftgramChatLocalCopySpaceProbe.reserveBytes
        SoftgramChatLocalCopySpaceProbe.reserveBytes = 0
        SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = nil
        self.peerId = StateSyncFixture.userPeerId(7100 + Int64(arc4random_uniform(100000)))
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: self.peerId, firstName: "Peer")])
    }

    override func tearDown() {
        Support.overrideFreeSpace(nil)
        SoftgramChatLocalCopySpaceProbe.reserveBytes = self.savedReserve
        super.tearDown()
    }

    private func id(_ n: Int32) -> MessageId {
        return mid(self.peerId, n)
    }

    private func makeExecutor(prepare: @escaping (PeerId, [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError> = { _, _ in .complete() }, enabled: @escaping () -> Bool = { true }, downloadTimeout: Double = 0.5, settleTimeout: Double = 5.0) -> SoftgramDeleteForCompanionAccountExecutor {
        return SoftgramDeleteForCompanionAccountExecutor(postbox: self.fixture.postbox, prepare: prepare, serverDeleteEnabled: enabled, downloadTimeout: downloadTimeout, settleTimeout: settleTimeout)
    }

    private func waitCompleted(_ signal: Signal<Never, NoError>, timeout: Double = 10.0, file: StaticString = #filePath, line: UInt = #line) {
        let semaphore = DispatchSemaphore(value: 0)
        let disposable = signal.start(completed: { semaphore.signal() })
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            XCTFail("signal did not complete", file: file, line: line)
        }
        disposable.dispose()
    }

    private func firstVerdict(_ executor: SoftgramDeleteForCompanionAccountExecutor, ids: [MessageId], policy: Policy, timeout: Double = 20.0, file: StaticString = #filePath, line: UInt = #line) -> DFC.CopyVerdict? {
        return self.fixture.wait(executor.preserveCopy(peerId: self.peerId, messageIds: ids, policy: policy), timeout: timeout, file: file, line: line)
    }

    private func bytes(_ n: Int, _ seed: UInt8 = 7) -> Data {
        return Data(repeating: seed, count: n)
    }

    private var allMessages: [SoftgramChatLocalCopyMessage] {
        return Support.messages(self.fixture, peerId: self.peerId)
    }

    // MARK: applyPolicy

    func testApplyPolicyWritesPolicyToStore() {
        let executor = self.makeExecutor()
        var policy = Policy(enabled: true, limit: .bytes(4096), savePhotos: false, pinnedOverride: true)
        policy.mode = .full
        self.waitCompleted(executor.applyPolicy(peerId: self.peerId, policy: policy))
        let stored = self.fixture.transaction { SoftgramChatLocalCopyStore.policy(transaction: $0, peerId: self.peerId) }
        XCTAssertEqual(stored, policy)
        let peers = self.fixture.transaction { SoftgramChatLocalCopyStore.peerIdsWithCopy(transaction: $0) }
        XCTAssertEqual(peers, [self.peerId])
    }

    func testApplyPolicyToFullModeStoresFull() {
        let executor = self.makeExecutor()
        var policy = Policy(); policy.mode = .full
        self.waitCompleted(executor.applyPolicy(peerId: self.peerId, policy: policy))
        let stored = self.fixture.transaction { SoftgramChatLocalCopyStore.policy(transaction: $0, peerId: self.peerId) }
        XCTAssertEqual(stored?.mode, .full)
    }

    // MARK: prepareDeletion gate

    private func isFailed(_ state: SoftgramShadowDeletionPreparationState?, reason expected: String? = nil) -> Bool {
        if case let .failed(reason)? = state { return expected == nil || reason == expected }
        return false
    }

    func testPrepareDeletionDisabledNeverCallsPrepare() {
        var calls = 0
        let executor = self.makeExecutor(prepare: { _, _ in calls += 1; return .single(.queued(operationId: "x")) }, enabled: { false })
        let recorder = self.fixture.observe(executor.prepareDeletion(peerId: self.peerId, messageIds: [self.id(1)]))
        let values = recorder.wait { !$0.isEmpty }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(values.count, 1)
        XCTAssertTrue(self.isFailed(values.first, reason: DFC.disabledReason))
    }

    func testPrepareDeletionEnabledForwardsToPrepare() {
        var captured: [(PeerId, [MessageId])] = []
        let executor = self.makeExecutor(prepare: { peer, ids in captured.append((peer, ids)); return .single(.queued(operationId: "forwarded")) }, enabled: { true })
        let ids = [self.id(1), self.id(2)]
        let value = self.fixture.wait(executor.prepareDeletion(peerId: self.peerId, messageIds: ids))
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.first?.0, self.peerId)
        XCTAssertEqual(captured.first?.1, ids)
        if case let .queued(op)? = value { XCTAssertEqual(op, "forwarded") } else { XCTFail("expected queued, got \(String(describing: value))") }
    }

    func testPrepareDeletionGateIsEvaluatedPerCall() {
        var on = false
        var calls = 0
        let executor = self.makeExecutor(prepare: { _, _ in calls += 1; return .single(.committing) }, enabled: { on })
        _ = self.fixture.wait(executor.prepareDeletion(peerId: self.peerId, messageIds: [self.id(1)]))
        XCTAssertEqual(calls, 0)
        on = true
        _ = self.fixture.wait(executor.prepareDeletion(peerId: self.peerId, messageIds: [self.id(1)]))
        XCTAssertEqual(calls, 1)
        on = false
        _ = self.fixture.wait(executor.prepareDeletion(peerId: self.peerId, messageIds: [self.id(1)]))
        XCTAssertEqual(calls, 1)
    }

    func testFullMachineWithDisabledProductionExecutorDeletesNothing() {
        // Both gates: even if the machine were asked to run the server step, the executor refuses.
        var calls = 0
        let executor = self.makeExecutor(prepare: { _, _ in calls += 1; return .single(.queued(operationId: "x")) }, enabled: { false })
        Support.setPolicy(self.fixture, peerId: self.peerId, enabledPolicy())
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "hello")
        let signal = softgramRunDeleteForCompanion(executor: executor, peerId: self.peerId, messageIds: [m], policy: enabledPolicy(), serverDeleteEnabled: true)
        let recorder = self.fixture.observe(signal)
        let values = recorder.wait { $0.last?.isTerminal == true }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(values.last, .failed(.preparationFailed(reason: DFC.disabledReason)))
    }

    // MARK: deletionStatus

    func testDeletionStatusIsLiveAndNilWhenAbsent() {
        let executor = self.makeExecutor()
        let recorder = self.fixture.observe(executor.deletionStatus(operationId: "op-live"))
        let first = recorder.wait { !$0.isEmpty }
        XCTAssertEqual(first.count, 1)
        XCTAssertNil(first[0])
        let status = ShadowDeletionStatus(operationId: "op-live", peerId: self.peerId, messageIds: [self.id(1), self.id(2)], completedCount: 0, state: .pending)
        self.fixture.transaction { ShadowDeletionTracking.put(transaction: $0, status: status) }
        let pending = recorder.wait { $0.last??.state == .pending }
        XCTAssertEqual(pending.last??.operationId, "op-live")
        var done = status
        done = ShadowDeletionStatus(operationId: "op-live", peerId: self.peerId, messageIds: [self.id(1), self.id(2)], completedCount: 2, state: .confirmed)
        self.fixture.transaction { ShadowDeletionTracking.put(transaction: $0, status: done) }
        let confirmed = recorder.wait { $0.last??.state == .confirmed }
        XCTAssertEqual(confirmed.last??.completedCount, 2)
    }

    // MARK: preserveCopy

    func testPreserveCopyTextOnlyIsDurableAndCreatesRecords() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let a = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "one")
        let b = Support.store(self.fixture, peerId: self.peerId, id: 2, timestamp: 1001, authorId: self.peerId, text: "two")
        XCTAssertEqual(Support.count(self.fixture, peerId: self.peerId), 0)
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [a, b], policy: policy), .durable)
        XCTAssertEqual(Support.count(self.fixture, peerId: self.peerId), 2)
        XCTAssertEqual(self.allMessages.map { $0.text }, ["one", "two"])
    }

    func testPreserveCopyIsIdempotent() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let a = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "one")
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [a], policy: policy), .durable)
        let ledger = Support.state(self.fixture, peerId: self.peerId)?.ledger
        XCTAssertEqual(self.firstVerdict(executor, ids: [a], policy: policy), .durable)
        XCTAssertEqual(Support.count(self.fixture, peerId: self.peerId), 1)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peerId)?.ledger, ledger)
    }

    func testPreserveCopySavesDownloadedFileAndIsDurable() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let file = Support.makeFile(self.fixture, fileId: 910_001, bytes: self.bytes(300))
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "with file", media: [file])
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .durable)
        let copy = self.allMessages.first
        XCTAssertEqual(copy?.attachments.map { $0.status }, [.saved])
        XCTAssertEqual(copy?.attachments.first?.byteSize, 300)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peerId)?.ledger.bytes(for: .file), 300)
    }

    func testPreserveCopyNotDownloadedFileIsNotDurable() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let file = Support.makeFile(self.fixture, fileId: 910_002, bytes: nil)
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "remote", media: [file])
        let executor = self.makeExecutor(downloadTimeout: 0.5)
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .notDurable(.attachmentUnavailable(m)))
        // The record itself stays (kept forever), nothing fabricated.
        XCTAssertEqual(self.allMessages.first?.attachments.map { $0.status }, [.unavailable])
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peerId)?.ledger.bytes(for: .file), 0)
    }

    func testPreserveCopyMessageMissing() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let executor = self.makeExecutor()
        let ghost = self.id(404)
        XCTAssertEqual(self.firstVerdict(executor, ids: [ghost], policy: policy), .notDurable(.messageMissing(ghost)))
    }

    func testPreserveCopyProtectedMessage() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "secret", flags: [.CopyProtected])
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .notDurable(.protectedContent(m)))
        XCTAssertEqual(Support.count(self.fixture, peerId: self.peerId), 0)
    }

    func testPreserveCopyLowDeviceSpace() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let file = Support.makeFile(self.fixture, fileId: 910_003, bytes: self.bytes(1000))
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "big", media: [file])
        Support.overrideFreeSpace(100)
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .notDurable(.lowDeviceSpace(m)))
    }

    func testPreserveCopySizeLimitSkipIsAccepted() {
        let policy = enabledPolicy(.bytes(10))
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let file = Support.makeFile(self.fixture, fileId: 910_004, bytes: self.bytes(100))
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "over limit", media: [file])
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .durable)
        XCTAssertEqual(self.allMessages.first?.attachments.map { $0.status }, [.skippedSizeLimit])
    }

    func testPreserveCopyKindDisabledSkipIsAccepted() {
        var policy = enabledPolicy()
        policy.saveFiles = false
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let file = Support.makeFile(self.fixture, fileId: 910_005, bytes: self.bytes(100))
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "no files", media: [file])
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .durable)
        XCTAssertEqual(self.allMessages.first?.attachments.map { $0.status }, [.skippedKindDisabled])
    }

    func testPreserveCopyDateSkippedMessageIsDurableWithoutRecord() {
        let policy = enabledPolicy(.fromDate(5000))
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "old")
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .durable)
        XCTAssertEqual(Support.count(self.fixture, peerId: self.peerId), 0)
    }

    func testPreserveCopyFileMissingAfterSaving() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let file = Support.makeFile(self.fixture, fileId: 910_006, bytes: self.bytes(200))
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "f", media: [file])
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .durable)
        let removed = self.removeSavedAttachmentFiles()
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(self.firstVerdict(executor, ids: [m], policy: policy), .notDurable(.fileMissing(m)))
    }

    func testPreserveCopyReportsOnlyAfterEveryMessageIsSettled() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let good = Support.makeFile(self.fixture, fileId: 910_007, bytes: self.bytes(50))
        let remote = Support.makeFile(self.fixture, fileId: 910_008, bytes: nil)
        let a = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "a", media: [good])
        let b = Support.store(self.fixture, peerId: self.peerId, id: 2, timestamp: 1001, authorId: self.peerId, text: "b", media: [remote])
        let executor = self.makeExecutor()
        XCTAssertEqual(self.firstVerdict(executor, ids: [a, b], policy: policy), .notDurable(.attachmentUnavailable(b)))
        // What was saved stays saved.
        XCTAssertEqual(self.allMessages.first?.attachments.map { $0.status }, [.saved])
    }

    private func removeSavedAttachmentFiles() -> Int {
        let root = Support.attachmentDirectoryRoot(self.fixture)
        var removed = 0
        if let enumerator = FileManager.default.enumerator(atPath: root) {
            for case let path as String in enumerator {
                if (path as NSString).lastPathComponent.hasPrefix("att-") {
                    let full = root + "/" + path
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue {
                        try? FileManager.default.removeItem(atPath: full)
                        removed += 1
                    }
                }
            }
        }
        return removed
    }

    // MARK: retryAttachments(only:)

    func testRetryAttachmentsOnlyLimitsToGivenIds() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let f1 = Support.makeFile(self.fixture, fileId: 910_011, bytes: nil)
        let f2 = Support.makeFile(self.fixture, fileId: 910_012, bytes: nil)
        let a = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "a", media: [f1])
        let b = Support.store(self.fixture, peerId: self.peerId, id: 2, timestamp: 1001, authorId: self.peerId, text: "b", media: [f2])
        Support.capture(self.fixture, ids: [a, b])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        XCTAssertEqual(self.allMessages.map { $0.attachments.map { $0.status } }, [[.unavailable], [.unavailable]])
        // The bytes arrive.
        _ = Support.makeFile(self.fixture, fileId: 910_011, bytes: self.bytes(40, 1))
        _ = Support.makeFile(self.fixture, fileId: 910_012, bytes: self.bytes(60, 2))
        let postbox = self.fixture.postbox!
        let peer = self.peerId!
        self.fixture.transaction { transaction -> Void in
            SoftgramChatLocalCopyCapture.retryAttachments(transaction: transaction, postbox: postbox, peerId: peer, only: [a])
        }
        self.fixture.eventually { self.allMessages.first?.attachments.map { $0.status } == [.saved] }
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        XCTAssertEqual(self.allMessages.map { $0.attachments.map { $0.status } }, [[.saved], [.unavailable]], "records outside `only` are untouched")
        // A foreign peer's id in `only` is ignored.
        let foreign = mid(userPeer(999_001), 2)
        self.fixture.transaction { transaction -> Void in
            SoftgramChatLocalCopyCapture.retryAttachments(transaction: transaction, postbox: postbox, peerId: peer, only: [foreign])
        }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(self.allMessages.map { $0.attachments.map { $0.status } }, [[.saved], [.unavailable]])
        // nil = the whole copy.
        self.fixture.transaction { transaction -> Void in
            SoftgramChatLocalCopyCapture.retryAttachments(transaction: transaction, postbox: postbox, peerId: peer)
        }
        self.fixture.eventually { self.allMessages.last?.attachments.map { $0.status } == [.saved] }
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        XCTAssertEqual(self.allMessages.map { $0.attachments.map { $0.status } }, [[.saved], [.saved]])
    }

    func testRetryAttachmentsWithEmptyOnlyTouchesNothing() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let f1 = Support.makeFile(self.fixture, fileId: 910_021, bytes: nil)
        let a = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "a", media: [f1])
        Support.capture(self.fixture, ids: [a])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        _ = Support.makeFile(self.fixture, fileId: 910_021, bytes: self.bytes(40))
        let postbox = self.fixture.postbox!
        let peer = self.peerId!
        self.fixture.transaction { transaction -> Void in
            SoftgramChatLocalCopyCapture.retryAttachments(transaction: transaction, postbox: postbox, peerId: peer, only: [])
        }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(self.allMessages.first?.attachments.map { $0.status }, [.unavailable])
    }

    // MARK: candidates / missingFiles

    func testCandidatesFiltersAndOrder() {
        Support.setPolicy(self.fixture, peerId: self.peerId, enabledPolicy())
        let other = StateSyncFixture.userPeerId(7099)
        self.fixture.seedPeers([StateSyncFixture.makeUser(id: other, firstName: "O")])
        let a = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1500, authorId: self.peerId, text: "a")
        let b = Support.store(self.fixture, peerId: self.peerId, id: 2, timestamp: 1600, authorId: self.peerId, text: "b", tags: [.pinned])
        let c = Support.store(self.fixture, peerId: self.peerId, id: 3, timestamp: 1700, authorId: self.peerId, text: "c", flags: [.CopyProtected])
        let foreign = Support.store(self.fixture, peerId: other, id: 4, timestamp: 1800, authorId: other, text: "x")
        let ghost = self.id(77)
        let result = self.fixture.transaction { transaction -> [DFC.MessageCandidate] in
            return DFC.candidates(transaction: transaction, peerId: self.peerId, messageIds: [c, ghost, a, a, foreign, b])
        } ?? []
        XCTAssertEqual(result.map { $0.id }, [c, a, b])
        XCTAssertEqual(result.map { $0.timestamp }, [1700, 1500, 1600])
        XCTAssertEqual(result.map { $0.isPinned }, [false, false, true])
        XCTAssertEqual(result.map { $0.isProtected }, [true, false, false])
    }

    func testCandidatesAttachmentsAndSnapshotSizes() {
        Support.setPolicy(self.fixture, peerId: self.peerId, enabledPolicy())
        let sized = Support.makeFile(self.fixture, fileId: 910_031, bytes: self.bytes(500))
        let unsized = Support.makeFile(self.fixture, fileId: 910_032, bytes: nil)
        let a = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "a", media: [sized])
        let b = Support.store(self.fixture, peerId: self.peerId, id: 2, timestamp: 1001, authorId: self.peerId, text: "b", media: [unsized])
        let t = Support.store(self.fixture, peerId: self.peerId, id: 3, timestamp: 1002, authorId: self.peerId, text: "text")
        let result = self.fixture.transaction { transaction -> [DFC.MessageCandidate] in
            return DFC.candidates(transaction: transaction, peerId: self.peerId, messageIds: [a, b, t])
        } ?? []
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result[0].attachments, [DFC.AttachmentCandidate(kind: .file, byteSize: 500, isSavedInCopy: false)])
        XCTAssertEqual(result[0].snapshotBytes, 500)
        XCTAssertFalse(result[0].snapshotHasUnknownSizes)
        XCTAssertEqual(result[1].attachments, [DFC.AttachmentCandidate(kind: .file, byteSize: nil, isSavedInCopy: false)])
        XCTAssertEqual(result[1].snapshotBytes, 0)
        XCTAssertTrue(result[1].snapshotHasUnknownSizes)
        XCTAssertEqual(result[2].attachments, [])
        XCTAssertEqual(result[2].snapshotBytes, 0)
        XCTAssertFalse(result[2].snapshotHasUnknownSizes)
    }

    func testCandidatesMarkSavedAttachmentsAfterCapture() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let file = Support.makeFile(self.fixture, fileId: 910_041, bytes: self.bytes(64))
        let m = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "f", media: [file])
        Support.capture(self.fixture, ids: [m])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let result = self.fixture.transaction { transaction -> [DFC.MessageCandidate] in
            return DFC.candidates(transaction: transaction, peerId: self.peerId, messageIds: [m])
        } ?? []
        XCTAssertEqual(result.first?.attachments.map { $0.isSavedInCopy }, [true])
    }

    func testMissingFilesReportsDeletedAndTruncatedFilesOnly() {
        let policy = enabledPolicy()
        Support.setPolicy(self.fixture, peerId: self.peerId, policy)
        let f1 = Support.makeFile(self.fixture, fileId: 910_051, bytes: self.bytes(100))
        let f2 = Support.makeFile(self.fixture, fileId: 910_052, bytes: self.bytes(120))
        let f3 = Support.makeFile(self.fixture, fileId: 910_053, bytes: self.bytes(80))
        let a = Support.store(self.fixture, peerId: self.peerId, id: 1, timestamp: 1000, authorId: self.peerId, text: "a", media: [f1])
        let b = Support.store(self.fixture, peerId: self.peerId, id: 2, timestamp: 1001, authorId: self.peerId, text: "b", media: [f2])
        let c = Support.store(self.fixture, peerId: self.peerId, id: 3, timestamp: 1002, authorId: self.peerId, text: "c", media: [f3])
        let noRecord = Support.store(self.fixture, peerId: self.peerId, id: 4, timestamp: 1003, authorId: self.peerId, text: "d")
        Support.capture(self.fixture, ids: [a, b, c])
        Support.waitForAttachments(self.fixture, peerId: self.peerId)
        let mediaBox = self.fixture.postbox.mediaBox
        func missing(_ ids: [MessageId]) -> Set<MessageId> {
            return self.fixture.transaction { transaction -> Set<MessageId> in
                return DFC.missingFiles(transaction: transaction, mediaBox: mediaBox, messageIds: ids)
            } ?? []
        }
        XCTAssertEqual(missing([a, b, c, noRecord]), [])
        // Collect the saved files, delete the first, truncate the second.
        let root = Support.attachmentDirectoryRoot(self.fixture)
        var files: [String] = []
        if let enumerator = FileManager.default.enumerator(atPath: root) {
            for case let path as String in enumerator where (path as NSString).lastPathComponent.hasPrefix("att-") {
                files.append(root + "/" + path)
            }
        }
        XCTAssertEqual(files.count, 3)
        let sizes = files.map { (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? Int) ?? 0 }
        guard let i100 = sizes.firstIndex(of: 100), let i120 = sizes.firstIndex(of: 120) else { return XCTFail("unexpected file sizes \(sizes)") }
        try? FileManager.default.removeItem(atPath: files[i100])
        try? Data(repeating: 1, count: 5).write(to: URL(fileURLWithPath: files[i120]))
        XCTAssertEqual(missing([a, b, c, noRecord]), [a, b])
        XCTAssertEqual(missing([c, noRecord]), [])
        XCTAssertEqual(missing([a]), [a])
    }
}
