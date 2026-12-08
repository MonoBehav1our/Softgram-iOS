import Foundation
import XCTest
import SwiftSignalKit
import Postbox
@testable import TelegramCore

/// Black-box tests of docs/contracts/step-a-chat-local-copy-policy.md. Written from the contract alone.
final class SoftgramChatLocalCopyPolicyContractTests: StateSyncTestCase {
    typealias Policy = SoftgramChatLocalCopyPolicy
    typealias Kind = SoftgramChatLocalCopyAttachmentKind
    typealias Limit = SoftgramChatLocalCopyLimit
    typealias Ledger = SoftgramChatLocalCopyLedger
    typealias Store = SoftgramChatLocalCopyStore

    // MARK: - Helpers

    private func enabledPolicy(limit: Limit = .none, pinnedOverride: Bool = false) -> Policy {
        return Policy(enabled: true, limit: limit, pinnedOverride: pinnedOverride)
    }

    private func attachment(_ policy: Policy, kind: Kind = .photo, size: Int64? = 1, date: Int32 = 1000, pinned: Bool = false, stored: Int64 = 0) -> SoftgramChatLocalCopyDecision {
        return policy.decideAttachment(kind: kind, byteSize: size, messageDate: date, isPinned: pinned, storedBytes: stored)
    }

    private func decodePolicy(_ json: String) throws -> Policy {
        return try JSONDecoder().decode(Policy.self, from: Data(json.utf8))
    }

    private func decodeLedger(_ json: String) throws -> Ledger {
        return try JSONDecoder().decode(Ledger.self, from: Data(json.utf8))
    }

    private func decodeLimit(_ json: String) throws -> Limit {
        return try JSONDecoder().decode(Limit.self, from: Data(json.utf8))
    }

    private func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        return try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
    }

    private func user(_ id: Int64) -> PeerId {
        return StateSyncFixture.userPeerId(id)
    }

    private func entryId(_ key: String) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: -3, key: ValueBoxKey(key))
    }

    /// Runs a signal to its completion; returns the values and whether it completed.
    private func runToCompletion<T>(_ signal: Signal<T, NoError>, timeout: Double = 10.0) -> (values: [T], completed: Bool) {
        let recorder = SignalRecorder<T>()
        let done = DispatchSemaphore(value: 0)
        let completedFlag = Atomic<Bool>(value: false)
        let disposable = signal.start(next: { value in
            recorder.record(value)
        }, completed: {
            let _ = completedFlag.swap(true)
            done.signal()
        })
        let _ = done.wait(timeout: .now() + timeout)
        disposable.dispose()
        return (recorder.values, completedFlag.with { $0 })
    }

    // MARK: - Defaults

    func testDefaultPolicyIsDisabledWithNoLimit() {
        let p = Policy()
        XCTAssertFalse(p.enabled)
        XCTAssertEqual(p.limit, Limit.none)
        XCTAssertFalse(p.pinnedOverride)
    }

    func testDefaultKindToggles() {
        let p = Policy.defaultValue
        XCTAssertTrue(p.savePhotos)
        XCTAssertTrue(p.saveVideos)
        XCTAssertTrue(p.saveFiles)
        XCTAssertTrue(p.saveVoiceAndRoundVideo)
        XCTAssertTrue(p.saveAudio)
        XCTAssertFalse(p.saveStickersAndGifs)
        XCTAssertTrue(p.saveOther)
    }

    func testDefaultValueEqualsEmptyInitializer() {
        XCTAssertEqual(Policy(), Policy.defaultValue)
    }

    func testStickersAndGifsIsTheOnlyKindOffByDefault() {
        let off = Kind.allCases.filter { !Policy.defaultValue.saves(kind: $0) }
        XCTAssertEqual(off, [.stickerOrGif])
    }

    func testKindRawValues() {
        XCTAssertEqual(Kind.photo.rawValue, "photo")
        XCTAssertEqual(Kind.video.rawValue, "video")
        XCTAssertEqual(Kind.file.rawValue, "file")
        XCTAssertEqual(Kind.voiceOrRoundVideo.rawValue, "voiceOrRoundVideo")
        XCTAssertEqual(Kind.audio.rawValue, "audio")
        XCTAssertEqual(Kind.stickerOrGif.rawValue, "stickerOrGif")
        XCTAssertEqual(Kind.other.rawValue, "other")
        XCTAssertEqual(Kind.allCases.count, 7)
    }

    func testEmptyLedgerIsAllZeros() {
        let l = Ledger()
        XCTAssertEqual(l.textBytes, 0)
        XCTAssertEqual(l.revision, 0)
        XCTAssertEqual(l.totalBytes, 0)
        XCTAssertEqual(l.breakdown, [:])
        XCTAssertTrue(l.attachmentBytes.isEmpty)
        for kind in Kind.allCases {
            XCTAssertEqual(l.bytes(for: kind), 0)
        }
    }

    // MARK: - saves(kind:)

    func testSavesKindMapsEachToggle() {
        var p = Policy(savePhotos: false, saveVideos: false, saveFiles: false, saveVoiceAndRoundVideo: false, saveAudio: false, saveStickersAndGifs: false, saveOther: false)
        for kind in Kind.allCases {
            XCTAssertFalse(p.saves(kind: kind))
        }
        p.savePhotos = true
        XCTAssertEqual(Kind.allCases.filter { p.saves(kind: $0) }, [.photo])
        p.savePhotos = false
        p.saveVideos = true
        XCTAssertEqual(Kind.allCases.filter { p.saves(kind: $0) }, [.video])
        p.saveVideos = false
        p.saveFiles = true
        XCTAssertEqual(Kind.allCases.filter { p.saves(kind: $0) }, [.file])
        p.saveFiles = false
        p.saveVoiceAndRoundVideo = true
        XCTAssertEqual(Kind.allCases.filter { p.saves(kind: $0) }, [.voiceOrRoundVideo])
        p.saveVoiceAndRoundVideo = false
        p.saveAudio = true
        XCTAssertEqual(Kind.allCases.filter { p.saves(kind: $0) }, [.audio])
        p.saveAudio = false
        p.saveStickersAndGifs = true
        XCTAssertEqual(Kind.allCases.filter { p.saves(kind: $0) }, [.stickerOrGif])
        p.saveStickersAndGifs = false
        p.saveOther = true
        XCTAssertEqual(Kind.allCases.filter { p.saves(kind: $0) }, [.other])
    }

    func testSavesKindWhenAllOnExceptOne() {
        for kind in Kind.allCases {
            var p = Policy(savePhotos: true, saveVideos: true, saveFiles: true, saveVoiceAndRoundVideo: true, saveAudio: true, saveStickersAndGifs: true, saveOther: true)
            switch kind {
            case .photo: p.savePhotos = false
            case .video: p.saveVideos = false
            case .file: p.saveFiles = false
            case .voiceOrRoundVideo: p.saveVoiceAndRoundVideo = false
            case .audio: p.saveAudio = false
            case .stickerOrGif: p.saveStickersAndGifs = false
            case .other: p.saveOther = false
            }
            XCTAssertEqual(Kind.allCases.filter { !p.saves(kind: $0) }, [kind])
        }
    }

    func testSavesKindIgnoresEnabledAndLimit() {
        let p = Policy(enabled: false, limit: .bytes(0))
        XCTAssertTrue(p.saves(kind: .photo))
    }

    // MARK: - decideMessage

    func testMessageDisabledSkipsWithDisabled() {
        XCTAssertEqual(Policy().decideMessage(messageDate: 100, isPinned: false), .skip(.disabled))
    }

    func testMessageDisabledSkipsEvenWhenPinnedWithOverride() {
        let p = Policy(enabled: false, pinnedOverride: true)
        XCTAssertEqual(p.decideMessage(messageDate: 100, isPinned: true), .skip(.disabled))
    }

    func testMessageDisabledBeatsDateLimit() {
        let p = Policy(enabled: false, limit: .fromDate(500))
        XCTAssertEqual(p.decideMessage(messageDate: 100, isPinned: false), .skip(.disabled))
    }

    func testMessageEnabledNoLimitSaves() {
        XCTAssertEqual(enabledPolicy().decideMessage(messageDate: 100, isPinned: false), .save)
        XCTAssertEqual(enabledPolicy().decideMessage(messageDate: Int32.min, isPinned: false), .save)
    }

    func testMessageDateBoundaryIsInclusive() {
        let p = enabledPolicy(limit: .fromDate(1000))
        XCTAssertEqual(p.decideMessage(messageDate: 999, isPinned: false), .skip(.olderThanDate))
        XCTAssertEqual(p.decideMessage(messageDate: 1000, isPinned: false), .save)
        XCTAssertEqual(p.decideMessage(messageDate: 1001, isPinned: false), .save)
    }

    func testMessageFromDateZeroSavesNonNegativeAndSkipsNegative() {
        let p = enabledPolicy(limit: .fromDate(0))
        XCTAssertEqual(p.decideMessage(messageDate: 0, isPinned: false), .save)
        XCTAssertEqual(p.decideMessage(messageDate: Int32.max, isPinned: false), .save)
        XCTAssertEqual(p.decideMessage(messageDate: -1, isPinned: false), .skip(.olderThanDate))
        XCTAssertEqual(p.decideMessage(messageDate: Int32.min, isPinned: false), .skip(.olderThanDate))
    }

    func testMessageDateLimitInt32Extremes() {
        let top = enabledPolicy(limit: .fromDate(Int32.max))
        XCTAssertEqual(top.decideMessage(messageDate: Int32.max, isPinned: false), .save)
        XCTAssertEqual(top.decideMessage(messageDate: Int32.max - 1, isPinned: false), .skip(.olderThanDate))
        let bottom = enabledPolicy(limit: .fromDate(Int32.min))
        XCTAssertEqual(bottom.decideMessage(messageDate: Int32.min, isPinned: false), .save)
    }

    func testMessagePinnedWithOverrideIgnoresDateLimit() {
        let p = enabledPolicy(limit: .fromDate(1000), pinnedOverride: true)
        XCTAssertEqual(p.decideMessage(messageDate: 1, isPinned: true), .save)
    }

    func testMessagePinnedWithoutOverrideGetsNoSpecialTreatment() {
        let p = enabledPolicy(limit: .fromDate(1000), pinnedOverride: false)
        XCTAssertEqual(p.decideMessage(messageDate: 1, isPinned: true), .skip(.olderThanDate))
    }

    func testMessageUnpinnedWithOverrideOnBehavesAsUnpinned() {
        let p = enabledPolicy(limit: .fromDate(1000), pinnedOverride: true)
        XCTAssertEqual(p.decideMessage(messageDate: 1, isPinned: false), .skip(.olderThanDate))
        XCTAssertEqual(p.decideMessage(messageDate: 1000, isPinned: false), .save)
    }

    func testMessageSavedUnderEveryBytesLimitIncludingZero() {
        for limit: Int64 in [0, 1, 100, Int64.max] {
            let p = enabledPolicy(limit: .bytes(limit))
            XCTAssertEqual(p.decideMessage(messageDate: 5, isPinned: false), .save, "limit \(limit)")
        }
    }

    func testMessageIgnoresKindToggles() {
        let p = Policy(enabled: true, savePhotos: false, saveVideos: false, saveFiles: false, saveVoiceAndRoundVideo: false, saveAudio: false, saveStickersAndGifs: false, saveOther: false)
        XCTAssertEqual(p.decideMessage(messageDate: 5, isPinned: false), .save)
    }

    func testMessageNeverReturnsKindOrSizeReasons() {
        let limits: [Limit] = [.none, .bytes(0), .bytes(10), .fromDate(0), .fromDate(500)]
        for limit in limits {
            for enabled in [false, true] {
                for pinned in [false, true] {
                    for override in [false, true] {
                        let p = Policy(enabled: enabled, limit: limit, saveStickersAndGifs: false, pinnedOverride: override)
                        for date: Int32 in [-1, 0, 499, 500, 501] {
                            let d = p.decideMessage(messageDate: date, isPinned: pinned)
                            XCTAssertNotEqual(d, .skip(.kindDisabled))
                            XCTAssertNotEqual(d, .skip(.sizeLimitReached))
                        }
                    }
                }
            }
        }
    }

    func testOldMessageTextSkippedUnderDateLimitUserDecision10() {
        let p = enabledPolicy(limit: .fromDate(2000))
        XCTAssertEqual(p.decideMessage(messageDate: 1999, isPinned: false), .skip(.olderThanDate))
    }

    // MARK: - decideAttachment: precedence

    func testAttachmentDisabledReportsDisabled() {
        XCTAssertEqual(attachment(Policy()), .skip(.disabled))
    }

    func testAttachmentDisabledBeatsEverythingEvenPinnedOverrideOldKindOffOversized() {
        let p = Policy(enabled: false, limit: .bytes(1), savePhotos: false, pinnedOverride: true)
        XCTAssertEqual(attachment(p, kind: .photo, size: 1000, date: -5, pinned: true, stored: 100), .skip(.disabled))
    }

    func testAttachmentOldMessageReportsOlderThanDate() {
        let p = enabledPolicy(limit: .fromDate(1000))
        XCTAssertEqual(attachment(p, date: 999), .skip(.olderThanDate))
    }

    func testAttachmentOldMessageWithDisabledKindReportsOlderThanDateNotKindDisabled() {
        let p = Policy(enabled: true, limit: .fromDate(1000), saveStickersAndGifs: false)
        XCTAssertEqual(attachment(p, kind: .stickerOrGif, date: 999), .skip(.olderThanDate))
    }

    func testAttachmentDateBoundaryInclusive() {
        let p = enabledPolicy(limit: .fromDate(1000))
        XCTAssertEqual(attachment(p, date: 999), .skip(.olderThanDate))
        XCTAssertEqual(attachment(p, date: 1000), .save)
        XCTAssertEqual(attachment(p, date: 1001), .save)
    }

    func testAttachmentDateLimitDoesNotCheckSize() {
        let p = enabledPolicy(limit: .fromDate(1000))
        XCTAssertEqual(attachment(p, size: Int64.max, date: 1000, stored: Int64.max), .save)
        XCTAssertEqual(attachment(p, size: nil, date: 1000), .save)
    }

    func testAttachmentKindDisabledOnCurrentMessage() {
        let p = Policy(enabled: true)
        XCTAssertEqual(attachment(p, kind: .stickerOrGif), .skip(.kindDisabled))
        XCTAssertEqual(attachment(p, kind: .photo), .save)
    }

    func testAttachmentEachKindToggleOffSkipsOnlyThatKind() {
        for kind in Kind.allCases {
            var p = Policy(enabled: true, savePhotos: true, saveVideos: true, saveFiles: true, saveVoiceAndRoundVideo: true, saveAudio: true, saveStickersAndGifs: true, saveOther: true)
            switch kind {
            case .photo: p.savePhotos = false
            case .video: p.saveVideos = false
            case .file: p.saveFiles = false
            case .voiceOrRoundVideo: p.saveVoiceAndRoundVideo = false
            case .audio: p.saveAudio = false
            case .stickerOrGif: p.saveStickersAndGifs = false
            case .other: p.saveOther = false
            }
            for other in Kind.allCases {
                XCTAssertEqual(attachment(p, kind: other), other == kind ? .skip(.kindDisabled) : .save, "off \(kind), checking \(other)")
            }
        }
    }

    func testAttachmentKindDisabledBeatsSizeLimit() {
        let p = Policy(enabled: true, limit: .bytes(10), saveStickersAndGifs: false)
        XCTAssertEqual(attachment(p, kind: .stickerOrGif, size: 1000, stored: 0), .skip(.kindDisabled))
    }

    func testAttachmentKindOffSkippedForEnabledStickersToggle() {
        let p = Policy(enabled: true, saveStickersAndGifs: true)
        XCTAssertEqual(attachment(p, kind: .stickerOrGif), .save)
    }

    // MARK: - decideAttachment: pinned override

    func testPinnedOverrideSavesDisabledKind() {
        let p = Policy(enabled: true, saveStickersAndGifs: false, pinnedOverride: true)
        XCTAssertEqual(attachment(p, kind: .stickerOrGif, pinned: true), .save)
    }

    func testPinnedOverrideSavesOldMessageAttachment() {
        let p = enabledPolicy(limit: .fromDate(1000), pinnedOverride: true)
        XCTAssertEqual(attachment(p, date: 1, pinned: true), .save)
    }

    func testPinnedOverrideSavesOversizedAttachment() {
        let p = enabledPolicy(limit: .bytes(10), pinnedOverride: true)
        XCTAssertEqual(attachment(p, size: 1_000_000, pinned: true, stored: 10), .save)
        XCTAssertEqual(attachment(p, size: Int64.max, pinned: true, stored: Int64.max), .save)
    }

    func testPinnedOverrideSavesUnknownSizeAtLimit() {
        let p = enabledPolicy(limit: .bytes(10), pinnedOverride: true)
        XCTAssertEqual(attachment(p, size: nil, pinned: true, stored: 10), .save)
    }

    func testPinnedOverrideSavesUnderBytesZero() {
        let p = enabledPolicy(limit: .bytes(0), pinnedOverride: true)
        XCTAssertEqual(attachment(p, size: 5, pinned: true), .save)
    }

    func testPinnedOverrideSavesAllLimitsAndKindsCombined() {
        let p = Policy(enabled: true, limit: .fromDate(5000), savePhotos: false, pinnedOverride: true)
        XCTAssertEqual(attachment(p, kind: .photo, size: Int64.max, date: 1, pinned: true, stored: Int64.max), .save)
    }

    func testPinnedWithoutOverrideBehavesAsUnpinnedForEachLimit() {
        let bytes = enabledPolicy(limit: .bytes(10), pinnedOverride: false)
        XCTAssertEqual(attachment(bytes, size: 11, pinned: true), .skip(.sizeLimitReached))
        let date = enabledPolicy(limit: .fromDate(1000), pinnedOverride: false)
        XCTAssertEqual(attachment(date, date: 1, pinned: true), .skip(.olderThanDate))
        let kind = Policy(enabled: true, saveStickersAndGifs: false, pinnedOverride: false)
        XCTAssertEqual(attachment(kind, kind: .stickerOrGif, pinned: true), .skip(.kindDisabled))
    }

    func testUnpinnedWithOverrideBehavesAsUnpinnedForEachLimit() {
        let bytes = enabledPolicy(limit: .bytes(10), pinnedOverride: true)
        XCTAssertEqual(attachment(bytes, size: 11, pinned: false), .skip(.sizeLimitReached))
        let date = enabledPolicy(limit: .fromDate(1000), pinnedOverride: true)
        XCTAssertEqual(attachment(date, date: 1, pinned: false), .skip(.olderThanDate))
        let kind = Policy(enabled: true, saveStickersAndGifs: false, pinnedOverride: true)
        XCTAssertEqual(attachment(kind, kind: .stickerOrGif, pinned: false), .skip(.kindDisabled))
    }

    // MARK: - decideAttachment: size limit

    func testBytesNoneLimitAlwaysSavesAnySize() {
        let p = enabledPolicy(limit: .none)
        XCTAssertEqual(attachment(p, size: Int64.max, stored: Int64.max), .save)
        XCTAssertEqual(attachment(p, size: nil, stored: Int64.max), .save)
    }

    func testBytesExactFitSaves() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 60, stored: 40), .save)
    }

    func testBytesOneOverSkips() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 61, stored: 40), .skip(.sizeLimitReached))
    }

    func testBytesOneUnderSaves() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 59, stored: 40), .save)
    }

    func testBytesSizeEqualToLimitOnEmptyCopySaves() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 100, stored: 0), .save)
        XCTAssertEqual(attachment(p, size: 101, stored: 0), .skip(.sizeLimitReached))
    }

    func testBytesZeroSizeAtLimitSaves() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 0, stored: 100), .save)
    }

    func testBytesOneByteWhenStoredEqualsLimitSkips() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 1, stored: 100), .skip(.sizeLimitReached))
    }

    func testBytesStoredAlreadyAboveLimitSkipsKnownSize() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 1, stored: 500), .skip(.sizeLimitReached))
    }

    func testBytesStoredAboveLimitZeroSizeSkips() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 0, stored: 101), .skip(.sizeLimitReached))
    }

    func testBytesUnknownSizeSavesBelowLimit() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: nil, stored: 99), .save)
        XCTAssertEqual(attachment(p, size: nil, stored: 0), .save)
    }

    func testBytesUnknownSizeSkipsAtAndAboveLimit() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: nil, stored: 100), .skip(.sizeLimitReached))
        XCTAssertEqual(attachment(p, size: nil, stored: 101), .skip(.sizeLimitReached))
    }

    func testBytesZeroLimitSizes() {
        let p = enabledPolicy(limit: .bytes(0))
        XCTAssertEqual(attachment(p, size: 0, stored: 0), .save)
        XCTAssertEqual(attachment(p, size: 1, stored: 0), .skip(.sizeLimitReached))
        XCTAssertEqual(attachment(p, size: nil, stored: 0), .skip(.sizeLimitReached))
    }

    func testBytesNegativeSizeTreatedAsZero() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: -50, stored: 100), .save)
        XCTAssertEqual(attachment(p, size: Int64.min, stored: 100), .save)
        let zero = enabledPolicy(limit: .bytes(0))
        XCTAssertEqual(attachment(zero, size: -1, stored: 0), .save)
    }

    func testBytesNegativeStoredTreatedAsZero() {
        let p = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(p, size: 100, stored: -1000), .save)
        XCTAssertEqual(attachment(p, size: 101, stored: -1000), .skip(.sizeLimitReached))
        XCTAssertEqual(attachment(p, size: nil, stored: -5), .save)
        XCTAssertEqual(attachment(p, size: nil, stored: Int64.min), .save)
    }

    func testBytesOverflowSkips() {
        let p = enabledPolicy(limit: .bytes(Int64.max))
        XCTAssertEqual(attachment(p, size: 1, stored: Int64.max), .skip(.sizeLimitReached))
        XCTAssertEqual(attachment(p, size: Int64.max, stored: 1), .skip(.sizeLimitReached))
        XCTAssertEqual(attachment(p, size: Int64.max, stored: Int64.max), .skip(.sizeLimitReached))
    }

    func testBytesInt64MaxSizeWithAnyPositiveStoredSkips() {
        let p = enabledPolicy(limit: .bytes(Int64.max))
        for stored: Int64 in [1, 2, 1000, Int64.max - 1] {
            XCTAssertEqual(attachment(p, size: Int64.max, stored: stored), .skip(.sizeLimitReached), "stored \(stored)")
        }
        let small = enabledPolicy(limit: .bytes(100))
        XCTAssertEqual(attachment(small, size: Int64.max, stored: 1), .skip(.sizeLimitReached))
    }

    func testBytesInt64MaxSizeOnEmptyCopyWithMaxLimitSaves() {
        let p = enabledPolicy(limit: .bytes(Int64.max))
        XCTAssertEqual(attachment(p, size: Int64.max, stored: 0), .save)
    }

    func testBytesLimitDoesNotAffectDateOrDisabledPrecedence() {
        let p = Policy(enabled: true, limit: .bytes(10))
        XCTAssertEqual(attachment(p, size: 1_000, date: Int32.min), .skip(.sizeLimitReached))
    }

    func testBytesDoesNotEvictOrChangeDecisionOfMessage() {
        let p = enabledPolicy(limit: .bytes(10))
        XCTAssertEqual(p.decideMessage(messageDate: 1, isPinned: false), .save)
        XCTAssertEqual(attachment(p, size: 5, stored: 10), .skip(.sizeLimitReached))
        XCTAssertEqual(p.decideMessage(messageDate: 1, isPinned: false), .save)
    }

    func testUnknownLimitDecodedBytesZeroRefusesAttachmentsButSavesMessages() throws {
        let p = try decodePolicy("{\"enabled\":true,\"limit\":{\"type\":\"hologram\",\"value\":77}}")
        XCTAssertEqual(p.decideMessage(messageDate: 5, isPinned: false), .save)
        XCTAssertEqual(attachment(p, size: 1, stored: 0), .skip(.sizeLimitReached))
        XCTAssertEqual(attachment(p, size: nil, stored: 0), .skip(.sizeLimitReached))
        XCTAssertEqual(attachment(p, size: 0, stored: 0), .save)
    }

    func testUnknownLimitDecodedStillSavesPinnedOverrideAttachments() throws {
        let p = try decodePolicy("{\"enabled\":true,\"pinnedOverride\":true,\"limit\":{\"type\":\"hologram\"}}")
        XCTAssertEqual(attachment(p, size: 100, pinned: true), .save)
        XCTAssertEqual(attachment(p, size: 100, pinned: false), .skip(.sizeLimitReached))
    }

    // MARK: - Coding: policy

    func testPolicyRoundTripsEveryLimitVariant() throws {
        let limits: [Limit] = [.none, .bytes(0), .bytes(1), .bytes(Int64.max), .fromDate(0), .fromDate(1_700_000_000), .fromDate(Int32.max)]
        for limit in limits {
            let p = Policy(enabled: true, limit: limit)
            XCTAssertEqual(try roundTrip(p), p, "limit \(limit)")
        }
    }

    func testPolicyRoundTripsAllToggleCombinations() throws {
        for mask in 0..<(1 << 9) {
            func bit(_ i: Int) -> Bool { return (mask >> i) & 1 == 1 }
            let p = Policy(enabled: bit(0), limit: bit(8) ? .bytes(Int64(mask)) : .fromDate(Int32(mask)), savePhotos: bit(1), saveVideos: bit(2), saveFiles: bit(3), saveVoiceAndRoundVideo: bit(4), saveAudio: bit(5), saveStickersAndGifs: bit(6), saveOther: bit(7), pinnedOverride: bit(0) != bit(3))
            XCTAssertEqual(try roundTrip(p), p, "mask \(mask)")
        }
    }

    func testPolicyEncodesDocumentedKeys() throws {
        let object = try jsonObject(Policy(enabled: true, limit: .bytes(42), pinnedOverride: true))
        for key in ["enabled", "limit", "savePhotos", "saveVideos", "saveFiles", "saveVoiceAndRoundVideo", "saveAudio", "saveStickersAndGifs", "saveOther", "pinnedOverride"] {
            XCTAssertNotNil(object[key], "missing key \(key)")
        }
        XCTAssertEqual(object["enabled"] as? Bool, true)
        XCTAssertEqual(object["pinnedOverride"] as? Bool, true)
        XCTAssertEqual(object["saveStickersAndGifs"] as? Bool, false)
        XCTAssertEqual(object["savePhotos"] as? Bool, true)
    }

    func testLimitEncodingShape() throws {
        let none = try jsonObject(Limit.none)
        XCTAssertEqual(none["type"] as? String, "none")
        XCTAssertNil(none["value"])
        let bytes = try jsonObject(Limit.bytes(123))
        XCTAssertEqual(bytes["type"] as? String, "bytes")
        XCTAssertEqual((bytes["value"] as? NSNumber)?.int64Value, 123)
        let date = try jsonObject(Limit.fromDate(456))
        XCTAssertEqual(date["type"] as? String, "fromDate")
        XCTAssertEqual((date["value"] as? NSNumber)?.int64Value, 456)
    }

    func testPolicyLimitIsNestedObject() throws {
        let object = try jsonObject(Policy(enabled: true, limit: .fromDate(9)))
        let limit = try XCTUnwrap(object["limit"] as? [String: Any])
        XCTAssertEqual(limit["type"] as? String, "fromDate")
    }

    func testEmptyObjectDecodesToDefaultValue() throws {
        XCTAssertEqual(try decodePolicy("{}"), Policy.defaultValue)
        XCTAssertFalse(try decodePolicy("{}").enabled)
    }

    func testMissingFieldsTakeDefaults() throws {
        let p = try decodePolicy("{\"enabled\":true}")
        XCTAssertEqual(p, Policy(enabled: true))
        let q = try decodePolicy("{\"saveStickersAndGifs\":true,\"pinnedOverride\":true}")
        XCTAssertEqual(q, Policy(enabled: false, saveStickersAndGifs: true, pinnedOverride: true))
        let r = try decodePolicy("{\"savePhotos\":false}")
        XCTAssertEqual(r, Policy(savePhotos: false))
    }

    func testEachSingleFieldDecodesIndependently() throws {
        XCTAssertEqual(try decodePolicy("{\"saveVideos\":false}"), Policy(saveVideos: false))
        XCTAssertEqual(try decodePolicy("{\"saveFiles\":false}"), Policy(saveFiles: false))
        XCTAssertEqual(try decodePolicy("{\"saveVoiceAndRoundVideo\":false}"), Policy(saveVoiceAndRoundVideo: false))
        XCTAssertEqual(try decodePolicy("{\"saveAudio\":false}"), Policy(saveAudio: false))
        XCTAssertEqual(try decodePolicy("{\"saveOther\":false}"), Policy(saveOther: false))
        XCTAssertEqual(try decodePolicy("{\"limit\":{\"type\":\"bytes\",\"value\":5}}"), Policy(limit: .bytes(5)))
    }

    func testUnknownExtraFieldsAreIgnored() throws {
        let p = try decodePolicy("{\"enabled\":true,\"future\":[1,2],\"other\":{\"a\":{\"b\":null}},\"str\":\"x\",\"num\":1.5}")
        XCTAssertEqual(p, Policy(enabled: true))
    }

    func testLimitMissingTypeIsNone() throws {
        XCTAssertEqual(try decodeLimit("{}"), Limit.none)
        XCTAssertEqual(try decodeLimit("{\"value\":5}"), Limit.none)
    }

    func testLimitNoneIgnoresValue() throws {
        XCTAssertEqual(try decodeLimit("{\"type\":\"none\",\"value\":9}"), Limit.none)
    }

    func testLimitBytesMissingValueIsZero() throws {
        XCTAssertEqual(try decodeLimit("{\"type\":\"bytes\"}"), Limit.bytes(0))
    }

    func testLimitBytesNegativeValueClampedToZero() throws {
        XCTAssertEqual(try decodeLimit("{\"type\":\"bytes\",\"value\":-5}"), Limit.bytes(0))
        XCTAssertEqual(try decodeLimit("{\"type\":\"bytes\",\"value\":-9223372036854775808}"), Limit.bytes(0))
    }

    func testLimitBytesPositiveKept() throws {
        XCTAssertEqual(try decodeLimit("{\"type\":\"bytes\",\"value\":9223372036854775807}"), Limit.bytes(Int64.max))
    }

    func testLimitFromDateMissingValueIsZero() throws {
        XCTAssertEqual(try decodeLimit("{\"type\":\"fromDate\"}"), Limit.fromDate(0))
    }

    func testLimitFromDateValueKept() throws {
        XCTAssertEqual(try decodeLimit("{\"type\":\"fromDate\",\"value\":1700000000}"), Limit.fromDate(1_700_000_000))
    }

    func testLimitUnknownTypeBecomesBytesZeroNeverNone() throws {
        let decoded = try decodeLimit("{\"type\":\"fromRevision\",\"value\":10}")
        XCTAssertEqual(decoded, Limit.bytes(0))
        XCTAssertNotEqual(decoded, Limit.none)
        XCTAssertEqual(try decodeLimit("{\"type\":\"\"}"), Limit.bytes(0))
        XCTAssertEqual(try decodeLimit("{\"type\":\"NONE\"}"), Limit.bytes(0))
    }

    func testWrongTypeFieldThrows() {
        XCTAssertThrowsError(try decodePolicy("{\"enabled\":\"yes\"}"))
        XCTAssertThrowsError(try decodePolicy("{\"savePhotos\":\"false\"}"))
        XCTAssertThrowsError(try decodePolicy("{\"pinnedOverride\":[true]}"))
        XCTAssertThrowsError(try decodePolicy("{\"saveOther\":{\"a\":1}}"))
        XCTAssertThrowsError(try decodePolicy("{\"enabled\":1}"))
    }

    func testWrongTypeLimitThrows() {
        XCTAssertThrowsError(try decodePolicy("{\"limit\":\"none\"}"))
        XCTAssertThrowsError(try decodePolicy("{\"limit\":{\"type\":\"bytes\",\"value\":\"10\"}}"))
    }

    func testNonObjectPolicyPayloadThrows() {
        XCTAssertThrowsError(try decodePolicy("[1,2,3]"))
        XCTAssertThrowsError(try decodePolicy("\"hello\""))
    }

    // MARK: - Coding: ledger

    func testLedgerEncodesFlatKeys() throws {
        var l = Ledger()
        l.adjust(textBytes: 7)
        l.adjust(kind: .photo, bytes: 10)
        l.adjust(kind: .voiceOrRoundVideo, bytes: 20)
        let object = try jsonObject(l)
        XCTAssertEqual((object["textBytes"] as? NSNumber)?.int64Value, 7)
        XCTAssertEqual((object["revision"] as? NSNumber)?.int64Value, 3)
        XCTAssertEqual((object["kind.photo"] as? NSNumber)?.int64Value, 10)
        XCTAssertEqual((object["kind.voiceOrRoundVideo"] as? NSNumber)?.int64Value, 20)
        XCTAssertNil(object["kind.video"])
    }

    func testLedgerZeroKindIsNotEncoded() throws {
        var l = Ledger()
        l.adjust(kind: .photo, bytes: 10)
        l.adjust(kind: .photo, bytes: -10)
        let object = try jsonObject(l)
        XCTAssertNil(object["kind.photo"])
    }

    func testLedgerRoundTripLosslessIncludingRevision() throws {
        var l = Ledger()
        l.adjust(textBytes: 123)
        for kind in Kind.allCases {
            l.adjust(kind: kind, bytes: 1000 + Int64(kind.rawValue.count))
        }
        l.adjust(kind: .audio, bytes: 0)
        let decoded = try roundTrip(l)
        XCTAssertEqual(decoded, l)
        XCTAssertEqual(decoded.revision, 9)
        XCTAssertEqual(decoded.totalBytes, l.totalBytes)
        XCTAssertEqual(decoded.breakdown, l.breakdown)
    }

    func testLedgerEmptyObjectDecodesToEmptyLedger() throws {
        XCTAssertEqual(try decodeLedger("{}"), Ledger())
    }

    func testLedgerMissingFieldsAreZero() throws {
        let l = try decodeLedger("{\"kind.video\":4}")
        XCTAssertEqual(l.textBytes, 0)
        XCTAssertEqual(l.revision, 0)
        XCTAssertEqual(l.bytes(for: .video), 4)
        let m = try decodeLedger("{\"revision\":9}")
        XCTAssertEqual(m.revision, 9)
        XCTAssertEqual(m.totalBytes, 0)
    }

    func testLedgerDecodingIgnoresNegativeAndUnknown() throws {
        let l = try decodeLedger("{\"kind.photo\":10,\"kind.hologram\":5,\"kind.video\":-3,\"textBytes\":-1}")
        XCTAssertEqual(l.totalBytes, 10)
        XCTAssertEqual(l.breakdown, [.photo: 10])
        XCTAssertEqual(l.textBytes, 0)
    }

    func testLedgerDecodingDropsZeroKindValues() throws {
        let l = try decodeLedger("{\"kind.photo\":0,\"kind.audio\":3}")
        XCTAssertEqual(l.breakdown, [.audio: 3])
        XCTAssertNil(l.attachmentBytes["kind.photo"])
        XCTAssertNil(l.attachmentBytes["photo"] )
    }

    func testLedgerDecodingIgnoresUnknownNonKindKeys() throws {
        let l = try decodeLedger("{\"textBytes\":5,\"future\":[1,2],\"kind\":3,\"photo\":4}")
        XCTAssertEqual(l.totalBytes, 5)
        XCTAssertEqual(l.breakdown, [:])
    }

    func testLedgerAttachmentBytesIsKeyedByRawValue() {
        let l = Ledger(attachmentBytes: [.photo: 5, .stickerOrGif: 6])
        XCTAssertEqual(l.attachmentBytes["photo"], 5)
        XCTAssertEqual(l.attachmentBytes["stickerOrGif"], 6)
        XCTAssertEqual(l.attachmentBytes.count, 2)
    }

    func testLedgerEquatableComparesRevision() {
        var a = Ledger()
        let b = Ledger()
        XCTAssertEqual(a, b)
        a.adjust(textBytes: 0)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.totalBytes, b.totalBytes)
    }

    func testLedgerEquatableComparesBuckets() {
        XCTAssertNotEqual(Ledger(textBytes: 1), Ledger(textBytes: 2))
        XCTAssertNotEqual(Ledger(attachmentBytes: [.photo: 1]), Ledger(attachmentBytes: [.video: 1]))
        XCTAssertEqual(Ledger(textBytes: 1, attachmentBytes: [.photo: 1], revision: 3), Ledger(textBytes: 1, attachmentBytes: [.photo: 1], revision: 3))
    }

    // MARK: - Ledger arithmetic

    func testLedgerInitializerClampsAndDrops() {
        let l = Ledger(textBytes: -5, attachmentBytes: [.photo: 0, .video: -1, .audio: 3], revision: 7)
        XCTAssertEqual(l.textBytes, 0)
        XCTAssertEqual(l.breakdown, [.audio: 3])
        XCTAssertEqual(l.revision, 7)
        XCTAssertEqual(l.totalBytes, 3)
    }

    func testLedgerInitializerKeepsPositives() {
        let l = Ledger(textBytes: 10, attachmentBytes: [.photo: 1, .file: 2], revision: 0)
        XCTAssertEqual(l.totalBytes, 13)
        XCTAssertEqual(l.bytes(for: .photo), 1)
        XCTAssertEqual(l.bytes(for: .file), 2)
        XCTAssertEqual(l.bytes(for: .video), 0)
    }

    func testLedgerContractExampleSequence() {
        var l = Ledger()
        l.adjust(textBytes: 5)
        l.adjust(kind: .photo, bytes: 100)
        l.adjust(kind: .photo, bytes: 20)
        l.adjust(kind: .video, bytes: 1000)
        XCTAssertEqual(l.totalBytes, 1125)
        XCTAssertEqual(l.breakdown, [.photo: 120, .video: 1000])
        XCTAssertEqual(l.revision, 4)

        l.adjust(kind: .photo, bytes: -500)
        XCTAssertEqual(l.bytes(for: .photo), 0)
        XCTAssertNil(l.breakdown[.photo])
        XCTAssertEqual(l.totalBytes, 1005)
        XCTAssertEqual(l.revision, 5)

        l.adjust(kind: .video, bytes: Int64.max)
        XCTAssertEqual(l.bytes(for: .video), Int64.max)
        XCTAssertEqual(l.totalBytes, Int64.max)
    }

    func testLedgerSignedDeltasAccumulate() {
        var l = Ledger()
        l.adjust(textBytes: 100)
        l.adjust(textBytes: -30)
        XCTAssertEqual(l.textBytes, 70)
        l.adjust(kind: .file, bytes: 50)
        l.adjust(kind: .file, bytes: -20)
        XCTAssertEqual(l.bytes(for: .file), 30)
    }

    func testLedgerTextClampsAtZero() {
        var l = Ledger(textBytes: 10)
        l.adjust(textBytes: -100)
        XCTAssertEqual(l.textBytes, 0)
        l.adjust(textBytes: Int64.min)
        XCTAssertEqual(l.textBytes, 0)
    }

    func testLedgerKindClampsAtZeroAndIsRemoved() {
        var l = Ledger()
        l.adjust(kind: .audio, bytes: 10)
        l.adjust(kind: .audio, bytes: -100)
        XCTAssertEqual(l.bytes(for: .audio), 0)
        XCTAssertNil(l.breakdown[.audio])
        XCTAssertTrue(l.attachmentBytes.isEmpty)
    }

    func testLedgerNegativeDeltaOnEmptyBucketStaysAbsent() {
        var l = Ledger()
        l.adjust(kind: .other, bytes: -5)
        XCTAssertEqual(l.bytes(for: .other), 0)
        XCTAssertEqual(l.breakdown, [:])
        XCTAssertTrue(l.attachmentBytes.isEmpty)
        XCTAssertEqual(l.revision, 1)
    }

    func testLedgerKindReachingExactlyZeroIsRemoved() {
        var l = Ledger(attachmentBytes: [.video: 7])
        l.adjust(kind: .video, bytes: -7)
        XCTAssertEqual(l.breakdown, [:])
        XCTAssertNil(l.attachmentBytes["video"])
        XCTAssertEqual(l.totalBytes, 0)
    }

    func testLedgerSaturatesTextAtInt64Max() {
        var l = Ledger(textBytes: Int64.max - 1)
        l.adjust(textBytes: 100)
        XCTAssertEqual(l.textBytes, Int64.max)
        l.adjust(textBytes: Int64.max)
        XCTAssertEqual(l.textBytes, Int64.max)
        l.adjust(textBytes: -1)
        XCTAssertEqual(l.textBytes, Int64.max - 1)
    }

    func testLedgerSaturatesKindAtInt64Max() {
        var l = Ledger(attachmentBytes: [.photo: Int64.max - 5])
        l.adjust(kind: .photo, bytes: 6)
        XCTAssertEqual(l.bytes(for: .photo), Int64.max)
        l.adjust(kind: .photo, bytes: Int64.max)
        XCTAssertEqual(l.bytes(for: .photo), Int64.max)
    }

    func testLedgerTotalSaturatesAcrossBuckets() {
        let l = Ledger(textBytes: Int64.max, attachmentBytes: [.photo: 5, .video: Int64.max])
        XCTAssertEqual(l.totalBytes, Int64.max)
        let m = Ledger(textBytes: Int64.max - 1, attachmentBytes: [.photo: 1, .video: 1, .file: 1])
        XCTAssertEqual(m.totalBytes, Int64.max)
    }

    func testLedgerTotalIsTextPlusAllKinds() {
        var l = Ledger()
        l.adjust(textBytes: 1)
        var expected: Int64 = 1
        for (i, kind) in Kind.allCases.enumerated() {
            let value = Int64(10 * (i + 1))
            l.adjust(kind: kind, bytes: value)
            expected += value
        }
        XCTAssertEqual(l.totalBytes, expected)
        XCTAssertEqual(l.breakdown.count, 7)
    }

    func testLedgerRevisionBumpsByOnePerAdjustIncludingZeroAndClamped() {
        var l = Ledger()
        l.adjust(textBytes: 0)
        XCTAssertEqual(l.revision, 1)
        l.adjust(kind: .photo, bytes: 0)
        XCTAssertEqual(l.revision, 2)
        l.adjust(textBytes: -10)
        XCTAssertEqual(l.revision, 3)
        l.adjust(kind: .photo, bytes: -10)
        XCTAssertEqual(l.revision, 4)
        XCTAssertEqual(l.totalBytes, 0)
    }

    func testLedgerRevisionWraps() {
        var l = Ledger(revision: Int64.max)
        l.adjust(textBytes: 1)
        XCTAssertEqual(l.revision, Int64.min)
    }

    func testLedgerZeroDeltaDoesNotCreateKindEntry() {
        var l = Ledger()
        l.adjust(kind: .stickerOrGif, bytes: 0)
        XCTAssertEqual(l.breakdown, [:])
        XCTAssertTrue(l.attachmentBytes.isEmpty)
    }

    func testLedgerKindsAreIndependent() {
        var l = Ledger()
        l.adjust(kind: .photo, bytes: 1)
        l.adjust(kind: .video, bytes: 2)
        l.adjust(kind: .photo, bytes: -1)
        XCTAssertEqual(l.breakdown, [.video: 2])
        XCTAssertEqual(l.textBytes, 0)
    }

    func testLedgerBreakdownContainsOnlyPositiveKinds() {
        var l = Ledger()
        l.adjust(kind: .photo, bytes: 3)
        l.adjust(kind: .video, bytes: 3)
        l.adjust(kind: .video, bytes: -3)
        XCTAssertEqual(Set(l.breakdown.keys), [.photo])
    }

    // MARK: - classify

    private func file(_ attributes: [TelegramMediaFileAttribute], id: Int64 = 1) -> TelegramMediaFile {
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: id), partialReference: nil, resource: LocalFileMediaResource(fileId: id, size: 10), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: 10, attributes: attributes, alternativeRepresentations: [])
    }

    private func image() -> TelegramMediaImage {
        return TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: 5), representations: [], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
    }

    private func videoAttribute(round: Bool) -> TelegramMediaFileAttribute {
        return .Video(duration: 2.0, size: PixelDimensions(width: 100, height: 100), flags: round ? [.instantRoundVideo] : [], preloadSize: nil, coverTime: nil, videoCodec: nil)
    }

    private func audioAttribute(voice: Bool) -> TelegramMediaFileAttribute {
        return .Audio(isVoice: voice, duration: 3, title: nil, performer: nil, waveform: nil)
    }

    private var stickerAttribute: TelegramMediaFileAttribute {
        return .Sticker(displayText: "x", packReference: nil, maskData: nil)
    }

    func testClassifyImageIsPhoto() {
        XCTAssertEqual(Kind.classify(image()), .photo)
    }

    func testClassifyPlainFileIsFile() {
        XCTAssertEqual(Kind.classify(file([])), .file)
        XCTAssertEqual(Kind.classify(file([.FileName(fileName: "a.pdf")])), .file)
    }

    func testClassifyVoiceIsVoiceOrRoundVideo() {
        XCTAssertEqual(Kind.classify(file([audioAttribute(voice: true)])), .voiceOrRoundVideo)
    }

    func testClassifyRoundVideoIsVoiceOrRoundVideo() {
        XCTAssertEqual(Kind.classify(file([videoAttribute(round: true)])), .voiceOrRoundVideo)
    }

    func testClassifyStickerIsStickerOrGif() {
        XCTAssertEqual(Kind.classify(file([stickerAttribute])), .stickerOrGif)
    }

    func testClassifyAnimatedIsStickerOrGif() {
        XCTAssertEqual(Kind.classify(file([.Animated])), .stickerOrGif)
    }

    func testClassifyAnimatedVideoIsGifNotVideo() {
        XCTAssertEqual(Kind.classify(file([.Animated, videoAttribute(round: false)])), .stickerOrGif)
    }

    func testClassifyPlainVideoIsVideo() {
        XCTAssertEqual(Kind.classify(file([videoAttribute(round: false)])), .video)
    }

    func testClassifyMusicIsAudio() {
        XCTAssertEqual(Kind.classify(file([audioAttribute(voice: false)])), .audio)
    }

    func testClassifyPrecedenceVoiceBeatsSticker() {
        XCTAssertEqual(Kind.classify(file([stickerAttribute, audioAttribute(voice: true)])), .voiceOrRoundVideo)
    }

    func testClassifyPrecedenceRoundVideoBeatsStickerAndAnimated() {
        XCTAssertEqual(Kind.classify(file([.Animated, stickerAttribute, videoAttribute(round: true)])), .voiceOrRoundVideo)
    }

    func testClassifyPrecedenceStickerBeatsVideo() {
        XCTAssertEqual(Kind.classify(file([videoAttribute(round: false), stickerAttribute])), .stickerOrGif)
    }

    func testClassifyPrecedenceVideoBeatsMusic() {
        XCTAssertEqual(Kind.classify(file([audioAttribute(voice: false), videoAttribute(round: false)])), .video)
    }

    func testClassifyAttributeOrderDoesNotMatter() {
        let a = Kind.classify(file([audioAttribute(voice: true), videoAttribute(round: false)]))
        let b = Kind.classify(file([videoAttribute(round: false), audioAttribute(voice: true)]))
        XCTAssertEqual(a, .voiceOrRoundVideo)
        XCTAssertEqual(b, .voiceOrRoundVideo)
    }

    func testClassifyNonAttachmentMediaIsNil() {
        XCTAssertNil(Kind.classify(TelegramMediaAction(action: .historyCleared)))
    }

    func testClassifyNeverReturnsOther() {
        let samples: [Media] = [image(), file([]), file([.Animated]), file([audioAttribute(voice: false)]), file([videoAttribute(round: false)]), TelegramMediaAction(action: .historyCleared)]
        for sample in samples {
            XCTAssertNotEqual(Kind.classify(sample), .other)
        }
    }

    // MARK: - Store: defaults and round trip

    func testStoreAbsentPolicyIsDefault() {
        let result = fixture.transaction { t in Store.policy(transaction: t, peerId: self.user(2101)) }
        XCTAssertEqual(result, Policy.defaultValue)
    }

    func testStoreAbsentLedgerIsEmpty() {
        let result = fixture.transaction { t in Store.ledger(transaction: t, peerId: self.user(2101)) }
        XCTAssertEqual(result, Ledger())
    }

    func testStoreFreshCatalogIsEmpty() {
        let result = fixture.transaction { t in (Store.peerIdsWithCopy(transaction: t), Store.enabledPeerIds(transaction: t)) }
        XCTAssertEqual(result?.0, [])
        XCTAssertEqual(result?.1, [])
    }

    func testStoreAbsentStateCombinesDefaults() {
        let peer = user(2102)
        let state = fixture.transaction { t in Store.state(transaction: t, peerId: peer) }
        XCTAssertEqual(state, SoftgramChatLocalCopyState(peerId: peer, policy: .defaultValue, ledger: Ledger()))
    }

    func testStoreSetPolicyRoundTrip() {
        let peer = user(2103)
        let policy = Policy(enabled: true, limit: .fromDate(1234), savePhotos: false, saveStickersAndGifs: true, pinnedOverride: true)
        let read = fixture.transaction { t -> Policy in
            Store.setPolicy(transaction: t, peerId: peer, policy: policy)
            return Store.policy(transaction: t, peerId: peer)
        }
        XCTAssertEqual(read, policy)
    }

    func testStoreSetPolicyReplacesPreviousValue() {
        let peer = user(2104)
        let first = Policy(enabled: true, limit: .bytes(5))
        let second = Policy(enabled: false, limit: .none, saveFiles: false)
        let read = fixture.transaction { t -> Policy in
            Store.setPolicy(transaction: t, peerId: peer, policy: first)
            Store.setPolicy(transaction: t, peerId: peer, policy: second)
            return Store.policy(transaction: t, peerId: peer)
        }
        XCTAssertEqual(read, second)
    }

    func testStoreSetPolicyPersistsAcrossTransactions() {
        let peer = user(2105)
        let policy = Policy(enabled: true, limit: .bytes(77))
        fixture.transaction { t in Store.setPolicy(transaction: t, peerId: peer, policy: policy) }
        let read = fixture.transaction { t in Store.policy(transaction: t, peerId: peer) }
        XCTAssertEqual(read, policy)
    }

    func testStoreSetPolicyEqualValueStillWritesAndKeepsValue() {
        let peer = user(2106)
        let policy = Policy(enabled: true)
        let read = fixture.transaction { t -> Policy in
            Store.setPolicy(transaction: t, peerId: peer, policy: policy)
            Store.setPolicy(transaction: t, peerId: peer, policy: policy)
            return Store.policy(transaction: t, peerId: peer)
        }
        XCTAssertEqual(read, policy)
    }

    func testStoreAdjustLedgerReturnsAndPersistsNewLedger() {
        let peer = user(2107)
        let result = fixture.transaction { t -> (Ledger, Ledger) in
            let returned = Store.adjustLedger(transaction: t, peerId: peer) { ledger in
                ledger.adjust(textBytes: 5)
                ledger.adjust(kind: .photo, bytes: 100)
            }
            return (returned, Store.ledger(transaction: t, peerId: peer))
        }
        XCTAssertEqual(result?.0, result?.1)
        XCTAssertEqual(result?.1.totalBytes, 105)
        XCTAssertEqual(result?.1.revision, 2)
        XCTAssertEqual(result?.1.breakdown, [.photo: 100])
    }

    func testStoreAdjustLedgerAccumulatesAcrossCalls() {
        let peer = user(2108)
        let result = fixture.transaction { t -> Ledger in
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .video, bytes: 10) }
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .video, bytes: 5) }
            return Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 1) }
        }
        XCTAssertEqual(result?.bytes(for: .video), 15)
        XCTAssertEqual(result?.textBytes, 1)
        XCTAssertEqual(result?.revision, 3)
    }

    func testStoreAdjustLedgerClampsViaClosure() {
        let peer = user(2109)
        let result = fixture.transaction { t -> Ledger in
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .file, bytes: -50) }
        }
        XCTAssertEqual(result?.totalBytes, 0)
        XCTAssertEqual(result?.revision, 1)
    }

    func testStoreAdjustLedgerDoesNotTouchPolicy() {
        let peer = user(2110)
        let result = fixture.transaction { t -> Policy in
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 9) }
            return Store.policy(transaction: t, peerId: peer)
        }
        XCTAssertEqual(result, Policy.defaultValue)
        XCTAssertEqual(result?.enabled, false)
    }

    func testStoreSetPolicyDoesNotTouchLedger() {
        let peer = user(2111)
        let result = fixture.transaction { t -> Ledger in
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .photo, bytes: 42) }
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true, limit: .bytes(1)))
            return Store.ledger(transaction: t, peerId: peer)
        }
        XCTAssertEqual(result?.bytes(for: .photo), 42)
        XCTAssertEqual(result?.revision, 1)
    }

    func testStoreNothingErasedByDisablingOrTighteningOrRemovingLimit() {
        let peer = user(2112)
        let result = fixture.transaction { t -> Ledger in
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true, limit: .none))
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .video, bytes: 1_000) }
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true, limit: .bytes(1)))
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true, limit: .fromDate(Int32.max)))
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: false, limit: .none))
            return Store.ledger(transaction: t, peerId: peer)
        }
        XCTAssertEqual(result?.bytes(for: .video), 1_000)
    }

    func testStoreStateCombinesPolicyAndLedger() {
        let peer = user(2113)
        let policy = Policy(enabled: true, limit: .bytes(9))
        let state = fixture.transaction { t -> SoftgramChatLocalCopyState in
            Store.setPolicy(transaction: t, peerId: peer, policy: policy)
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 3) }
            return Store.state(transaction: t, peerId: peer)
        }
        XCTAssertEqual(state?.peerId, peer)
        XCTAssertEqual(state?.policy, policy)
        XCTAssertEqual(state?.ledger.textBytes, 3)
        XCTAssertEqual(state?.ledger.revision, 1)
    }

    // MARK: - Store: peers independent

    func testStorePoliciesOfDifferentPeersAreIndependent() {
        let a = user(2120)
        let b = user(2121)
        let result = fixture.transaction { t -> (Policy, Policy) in
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: true, limit: .bytes(1)))
            return (Store.policy(transaction: t, peerId: a), Store.policy(transaction: t, peerId: b))
        }
        XCTAssertEqual(result?.0, Policy(enabled: true, limit: .bytes(1)))
        XCTAssertEqual(result?.1, Policy.defaultValue)
    }

    func testStoreLedgersOfDifferentPeersAreIndependent() {
        let a = user(2122)
        let b = user(2123)
        let result = fixture.transaction { t -> (Ledger, Ledger) in
            Store.adjustLedger(transaction: t, peerId: a) { $0.adjust(textBytes: 11) }
            Store.adjustLedger(transaction: t, peerId: b) { $0.adjust(kind: .audio, bytes: 22) }
            return (Store.ledger(transaction: t, peerId: a), Store.ledger(transaction: t, peerId: b))
        }
        XCTAssertEqual(result?.0.totalBytes, 11)
        XCTAssertEqual(result?.0.breakdown, [:])
        XCTAssertEqual(result?.1.totalBytes, 22)
        XCTAssertEqual(result?.1.textBytes, 0)
    }

    func testStoreAllPeerKindsAreKeyedAndIndependent() {
        let peers: [PeerId] = [
            user(2130),
            PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(2130)),
            StateSyncFixture.channelPeerId(2130),
            PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(2130))
        ]
        XCTAssertEqual(Set(peers.map { $0.toInt64() }).count, 4)
        let result = fixture.transaction { t -> [Int64] in
            for (index, peer) in peers.enumerated() {
                Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true, limit: .bytes(Int64(index + 1))))
            }
            return peers.map { peer in
                if case let .bytes(value) = Store.policy(transaction: t, peerId: peer).limit { return value }
                return -1
            }
        }
        XCTAssertEqual(result, [1, 2, 3, 4])
        let listed = fixture.transaction { t in Store.peerIdsWithCopy(transaction: t) }
        XCTAssertEqual(listed, peers.sorted { $0.toInt64() < $1.toInt64() })
    }

    // MARK: - Store: catalog

    func testCatalogContainsPeerAfterDisabledPolicy() {
        let peer = user(2140)
        let result = fixture.transaction { t -> ([PeerId], [PeerId]) in
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: false))
            return (Store.peerIdsWithCopy(transaction: t), Store.enabledPeerIds(transaction: t))
        }
        XCTAssertEqual(result?.0, [peer])
        XCTAssertEqual(result?.1, [])
    }

    func testCatalogContainsPeerWithOnlyLedgerButNotEnabled() {
        let peer = user(2141)
        let result = fixture.transaction { t -> ([PeerId], [PeerId]) in
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 1) }
            return (Store.peerIdsWithCopy(transaction: t), Store.enabledPeerIds(transaction: t))
        }
        XCTAssertEqual(result?.0, [peer])
        XCTAssertEqual(result?.1, [])
    }

    func testCatalogIsSortedByInt64AndDeduplicated() {
        let peers: [PeerId] = [user(2155), StateSyncFixture.channelPeerId(2151), user(2153), user(2152), StateSyncFixture.channelPeerId(2150)]
        let result = fixture.transaction { t -> [PeerId] in
            for peer in peers {
                Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true))
            }
            for peer in peers + peers {
                Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: false))
                Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 1) }
            }
            return Store.peerIdsWithCopy(transaction: t)
        }
        XCTAssertEqual(result, peers.sorted { $0.toInt64() < $1.toInt64() })
        XCTAssertEqual(result?.count, 5)
    }

    func testEnabledPeerIdsFiltersByCurrentPolicyAndKeepsOrder() {
        let a = user(2161)
        let b = user(2162)
        let c = user(2163)
        let d = user(2164)
        let result = fixture.transaction { t -> [PeerId] in
            Store.setPolicy(transaction: t, peerId: c, policy: Policy(enabled: true))
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: true))
            Store.setPolicy(transaction: t, peerId: b, policy: Policy(enabled: false))
            Store.adjustLedger(transaction: t, peerId: d) { $0.adjust(textBytes: 1) }
            return Store.enabledPeerIds(transaction: t)
        }
        XCTAssertEqual(result, [a, c])
    }

    func testEnabledPeerIdsReflectsDisableAndReEnableImmediately() {
        let a = user(2171)
        let b = user(2172)
        let steps = fixture.transaction { t -> [[PeerId]] in
            var out: [[PeerId]] = []
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: true))
            Store.setPolicy(transaction: t, peerId: b, policy: Policy(enabled: true))
            out.append(Store.enabledPeerIds(transaction: t))
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: false))
            out.append(Store.enabledPeerIds(transaction: t))
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: true))
            out.append(Store.enabledPeerIds(transaction: t))
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: false))
            Store.setPolicy(transaction: t, peerId: b, policy: Policy(enabled: false))
            out.append(Store.enabledPeerIds(transaction: t))
            out.append(Store.peerIdsWithCopy(transaction: t))
            return out
        }
        XCTAssertEqual(steps, [[a, b], [b], [a, b], [], [a, b]])
    }

    func testCatalogPeersAreNeverRemovedByDisabling() {
        let a = user(2173)
        let result = fixture.transaction { t -> [PeerId] in
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: true))
            Store.setPolicy(transaction: t, peerId: a, policy: Policy.defaultValue)
            return Store.peerIdsWithCopy(transaction: t)
        }
        XCTAssertEqual(result, [a])
    }

    // MARK: - Store: raw layout (collection -3, keys, generation)

    private struct CatalogProbe: Decodable {
        let peerIds: [Int64]
        let generation: Int64?
    }

    private struct UndecodablePolicy: Encodable {
        let enabled: String
    }

    private struct PartialPolicy: Encodable {
        let enabled: Bool
    }

    private struct UndecodableLedger: Encodable {
        let textBytes: String
    }

    func testStoreHelpersExposeCollectionAndKeys() {
        let peer = user(2180)
        XCTAssertEqual(Store.collectionId, -3)
        XCTAssertEqual(Store.catalogKey, entryId("shadow.copy.v1.catalog"))
        XCTAssertEqual(Store.policyKey(peer), entryId("shadow.copy.v1.policy.\(peer.toInt64())"))
        XCTAssertEqual(Store.ledgerKey(peer), entryId("shadow.copy.v1.ledger.\(peer.toInt64())"))
    }

    func testStoreKeyForSmallPeerIsDecimalOfInt64() {
        let peer = user(5)
        XCTAssertEqual(peer.toInt64(), 5)
        XCTAssertEqual(Store.policyKey(peer), entryId("shadow.copy.v1.policy.5"))
    }

    func testStoreWritesPolicyUnderDocumentedKey() {
        let peer = user(2181)
        let policy = Policy(enabled: true, limit: .bytes(321))
        let entry = fixture.transaction { t -> CodableEntry? in
            Store.setPolicy(transaction: t, peerId: peer, policy: policy)
            return t.retrieveItemCacheEntry(id: self.entryId("shadow.copy.v1.policy.\(peer.toInt64())"))
        }
        XCTAssertEqual(entry??.get(Policy.self), policy)
    }

    func testStoreWritesLedgerUnderDocumentedKey() {
        let peer = user(2182)
        let entry = fixture.transaction { t -> CodableEntry? in
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 8) }
            return t.retrieveItemCacheEntry(id: self.entryId("shadow.copy.v1.ledger.\(peer.toInt64())"))
        }
        let ledger = entry??.get(Ledger.self)
        XCTAssertEqual(ledger?.textBytes, 8)
        XCTAssertEqual(ledger?.revision, 1)
    }

    func testStoreWritesCatalogWithPeerIds() {
        let a = user(2183)
        let b = user(2184)
        let entry = fixture.transaction { t -> CodableEntry? in
            Store.setPolicy(transaction: t, peerId: b, policy: Policy(enabled: true))
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: false))
            return t.retrieveItemCacheEntry(id: self.entryId("shadow.copy.v1.catalog"))
        }
        let catalog = entry??.get(CatalogProbe.self)
        XCTAssertEqual(catalog?.peerIds.sorted(), [a.toInt64(), b.toInt64()])
    }

    func testStoreEverythingLivesInCollectionMinusThreeAndNothingInMinusOne() {
        let peer = user(2185)
        let second = user(2186)
        let result = fixture.transaction { t -> ([String], Int) in
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true, limit: .bytes(5)))
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .photo, bytes: 3) }
            Store.adjustLedger(transaction: t, peerId: second) { $0.adjust(textBytes: 3) }
            _ = Store.state(transaction: t, peerId: peer)
            _ = Store.enabledPeerIds(transaction: t)
            let keys = t.getItemCacheEntries(collectionId: -3).map { $0.0.key.stringValue }
            return (keys, t.getItemCacheEntries(collectionId: -1).count)
        }
        XCTAssertEqual(result?.1, 0)
        let keys = Set(result?.0 ?? [])
        XCTAssertEqual(keys, [
            "shadow.copy.v1.catalog",
            "shadow.copy.v1.policy.\(peer.toInt64())",
            "shadow.copy.v1.ledger.\(peer.toInt64())",
            "shadow.copy.v1.ledger.\(second.toInt64())"
        ])
    }

    func testStoreReadsDoNotWriteAnything() {
        let result = fixture.transaction { t -> Int in
            _ = Store.policy(transaction: t, peerId: self.user(2187))
            _ = Store.ledger(transaction: t, peerId: self.user(2187))
            _ = Store.state(transaction: t, peerId: self.user(2187))
            _ = Store.peerIdsWithCopy(transaction: t)
            _ = Store.enabledPeerIds(transaction: t)
            return t.getItemCacheEntries(collectionId: -3).count + t.getItemCacheEntries(collectionId: -1).count
        }
        XCTAssertEqual(result, 0)
    }

    func testStoreGenerationBumpsOnEverySetPolicyCall() {
        let peer = user(2188)
        let generations = fixture.transaction { t -> [Int64?] in
            var out: [Int64?] = []
            for enabled in [true, true, false, true] {
                Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: enabled))
                out.append(t.retrieveItemCacheEntry(id: self.entryId("shadow.copy.v1.catalog"))?.get(CatalogProbe.self)?.generation)
            }
            return out
        }
        let values = (generations ?? []).compactMap { $0 }
        XCTAssertEqual(values.count, 4)
        if values.count == 4 {
            XCTAssertLessThan(values[0], values[1])
            XCTAssertLessThan(values[1], values[2])
            XCTAssertLessThan(values[2], values[3])
        }
    }

    func testStoreLedgerWriteOfKnownPeerDoesNotBumpGeneration() {
        let peer = user(2189)
        let generations = fixture.transaction { t -> [Int64?] in
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true))
            let before = t.retrieveItemCacheEntry(id: self.entryId("shadow.copy.v1.catalog"))?.get(CatalogProbe.self)?.generation
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 5) }
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .photo, bytes: 5) }
            let after = t.retrieveItemCacheEntry(id: self.entryId("shadow.copy.v1.catalog"))?.get(CatalogProbe.self)?.generation
            return [before, after]
        }
        XCTAssertNotNil(generations?[0] ?? nil)
        XCTAssertEqual(generations?[0], generations?[1])
    }

    func testStoreLedgerWriteOfNewPeerRegistersItInCatalog() {
        let peer = user(2190)
        let entry = fixture.transaction { t -> CodableEntry? in
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 5) }
            return t.retrieveItemCacheEntry(id: self.entryId("shadow.copy.v1.catalog"))
        }
        XCTAssertEqual(entry??.get(CatalogProbe.self)?.peerIds, [peer.toInt64()])
    }

    func testStoreUndecodablePolicyEntryReadsAsDefault() {
        let peer = user(2191)
        let result = fixture.transaction { t -> Policy in
            t.putItemCacheEntry(id: Store.policyKey(peer), entry: CodableEntry(UndecodablePolicy(enabled: "yes"))!)
            return Store.policy(transaction: t, peerId: peer)
        }
        XCTAssertEqual(result, Policy.defaultValue)
    }

    func testStoreHandMadePartialPolicyEntryTakesDefaultsForMissingFields() {
        let peer = user(2193)
        let result = fixture.transaction { t -> Policy in
            t.putItemCacheEntry(id: Store.policyKey(peer), entry: CodableEntry(PartialPolicy(enabled: true))!)
            return Store.policy(transaction: t, peerId: peer)
        }
        XCTAssertEqual(result, Policy(enabled: true))
    }

    func testStoreUndecodableLedgerEntryReadsAsEmpty() {
        let peer = user(2194)
        let result = fixture.transaction { t -> Ledger in
            t.putItemCacheEntry(id: Store.ledgerKey(peer), entry: CodableEntry(UndecodableLedger(textBytes: "many"))!)
            return Store.ledger(transaction: t, peerId: peer)
        }
        XCTAssertEqual(result, Ledger())
    }

    func testStoreSetPolicyOverwritesUndecodableEntry() {
        let peer = user(2195)
        let result = fixture.transaction { t -> Policy in
            t.putItemCacheEntry(id: Store.policyKey(peer), entry: CodableEntry(UndecodablePolicy(enabled: "yes"))!)
            Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true, limit: .bytes(3)))
            return Store.policy(transaction: t, peerId: peer)
        }
        XCTAssertEqual(result, Policy(enabled: true, limit: .bytes(3)))
    }

    func testStoreAdjustLedgerOverUndecodableLedgerStartsFromEmpty() {
        let peer = user(2196)
        let result = fixture.transaction { t -> Ledger in
            t.putItemCacheEntry(id: Store.ledgerKey(peer), entry: CodableEntry(UndecodableLedger(textBytes: "many"))!)
            return Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 4) }
        }
        XCTAssertEqual(result?.textBytes, 4)
        XCTAssertEqual(result?.revision, 1)
    }

    // MARK: - Engine: internal accessors

    func testEnginePolicySignalIsOneShotDefault() {
        let peer = user(2200)
        let run = runToCompletion(_internal_chatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer))
        XCTAssertEqual(run.values, [Policy.defaultValue])
        XCTAssertTrue(run.completed)
    }

    func testEngineSetPolicyEmitsNothingAndCompletes() {
        let peer = user(2201)
        let run = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: Policy(enabled: true)))
        XCTAssertEqual(run.values.count, 0)
        XCTAssertTrue(run.completed)
    }

    func testEngineSetPolicyDoesNothingUntilSubscribed() {
        let peer = user(2202)
        let signal = _internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: Policy(enabled: true))
        let before = fixture.transaction { t in (Store.policy(transaction: t, peerId: peer), Store.peerIdsWithCopy(transaction: t)) }
        XCTAssertEqual(before?.0, Policy.defaultValue)
        XCTAssertEqual(before?.1, [])
        _ = runToCompletion(signal)
        let after = fixture.transaction { t in Store.policy(transaction: t, peerId: peer) }
        XCTAssertEqual(after, Policy(enabled: true))
    }

    func testEngineSetThenReadRoundTrip() {
        let peer = user(2203)
        let policy = Policy(enabled: true, limit: .fromDate(777), saveVideos: false, pinnedOverride: true)
        let setRun = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: policy))
        XCTAssertTrue(setRun.completed)
        let readRun = runToCompletion(_internal_chatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer))
        XCTAssertEqual(readRun.values, [policy])
        XCTAssertTrue(readRun.completed)
    }

    func testEnginePolicySignalReflectsStoreWritesButDoesNotUpdate() {
        let peer = user(2204)
        let first = runToCompletion(_internal_chatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer))
        XCTAssertEqual(first.values, [Policy.defaultValue])
        fixture.transaction { t in Store.setPolicy(transaction: t, peerId: peer, policy: Policy(enabled: true)) }
        let second = runToCompletion(_internal_chatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer))
        XCTAssertEqual(second.values, [Policy(enabled: true)])
    }

    func testEngineStateEmitsCurrentStateImmediately() {
        let peer = user(2210)
        let recorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer))
        let values = recorder.wait { !$0.isEmpty }
        XCTAssertEqual(values.first, SoftgramChatLocalCopyState(peerId: peer, policy: .defaultValue, ledger: Ledger()))
    }

    func testEngineStateEmitsPersistedValuesOnSubscription() {
        let peer = user(2211)
        let policy = Policy(enabled: true, limit: .bytes(50))
        fixture.transaction { t in
            Store.setPolicy(transaction: t, peerId: peer, policy: policy)
            Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 6) }
        }
        let recorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer))
        let values = recorder.wait { !$0.isEmpty }
        XCTAssertEqual(values.first?.policy, policy)
        XCTAssertEqual(values.first?.ledger.textBytes, 6)
    }

    func testEngineStateEmitsAfterPolicyChange() {
        let peer = user(2212)
        let recorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer))
        recorder.wait { !$0.isEmpty }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: Policy(enabled: true, limit: .bytes(9))))
        let values = recorder.wait { $0.last?.policy.enabled == true }
        XCTAssertEqual(values.last?.policy, Policy(enabled: true, limit: .bytes(9)))
        XCTAssertEqual(values.last?.peerId, peer)
        XCTAssertEqual(values.count, 2)
    }

    func testEngineStateEmitsAfterLedgerChange() {
        let peer = user(2213)
        let recorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer))
        recorder.wait { !$0.isEmpty }
        fixture.transaction { t in Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .photo, bytes: 100) } }
        let values = recorder.wait { $0.last?.ledger.totalBytes == 100 }
        XCTAssertEqual(values.last?.ledger.breakdown, [.photo: 100])
        XCTAssertEqual(values.last?.policy, Policy.defaultValue)
    }

    func testEngineStateEmitsOnLedgerAdjustWithDeltaZero() {
        let peer = user(2214)
        let recorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer))
        recorder.wait { !$0.isEmpty }
        fixture.transaction { t in Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 0) } }
        let values = recorder.wait { $0.last?.ledger.revision == 1 }
        XCTAssertEqual(values.last?.ledger.totalBytes, 0)
        XCTAssertEqual(values.count, 2)
    }

    func testEngineStateSuppressesConsecutiveEqualStates() {
        let peer = user(2215)
        let recorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer))
        recorder.wait { !$0.isEmpty }
        let policy = Policy(enabled: true)
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: policy))
        recorder.wait { $0.last?.policy == policy }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: policy))
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: policy))
        fixture.transaction { t in Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(textBytes: 1) } }
        let values = recorder.wait { $0.last?.ledger.textBytes == 1 }
        XCTAssertEqual(values.count, 3)
        XCTAssertEqual(values.map { $0.policy.enabled }, [false, true, true])
    }

    func testEngineStateOtherPeersWritesDoNotEmit() {
        let peer = user(2216)
        let other = user(2217)
        let recorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer))
        recorder.wait { !$0.isEmpty }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: other, policy: Policy(enabled: true)))
        fixture.transaction { t in Store.adjustLedger(transaction: t, peerId: other) { $0.adjust(textBytes: 5) } }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: Policy(enabled: true)))
        let values = recorder.wait { $0.last?.policy.enabled == true }
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values.last?.ledger, Ledger())
    }

    func testEngineStateObserverOfOtherPeerDoesNotSeeMyWrites() {
        let mine = user(2218)
        let other = user(2219)
        let otherRecorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: other))
        otherRecorder.wait { !$0.isEmpty }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: mine, policy: Policy(enabled: true)))
        // A marker write for the observed peer, after the unrelated one.
        fixture.transaction { t in Store.adjustLedger(transaction: t, peerId: other) { $0.adjust(textBytes: 2) } }
        let values = otherRecorder.wait { $0.last?.ledger.textBytes == 2 }
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values.first?.policy, Policy.defaultValue)
    }

    func testEngineStateNeverCompletes() {
        let peer = user(2220)
        let run = runToCompletion(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer), timeout: 0.6)
        XCTAssertFalse(run.completed)
        XCTAssertEqual(run.values.count, 1)
    }

    func testEngineStateSequenceOfSetAndAdjustKeepsOrder() {
        let peer = user(2221)
        let recorder = fixture.observe(_internal_observeChatLocalCopy(postbox: fixture.postbox, peerId: peer))
        recorder.wait { !$0.isEmpty }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: Policy(enabled: true)))
        recorder.wait { $0.last?.policy.enabled == true }
        fixture.transaction { t in Store.adjustLedger(transaction: t, peerId: peer) { $0.adjust(kind: .video, bytes: 7) } }
        recorder.wait { $0.last?.ledger.bytes(for: .video) == 7 }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: peer, policy: Policy(enabled: false)))
        let values = recorder.wait { $0.last?.policy.enabled == false && $0.count >= 4 }
        XCTAssertEqual(values.map { $0.policy.enabled }, [false, true, true, false])
        XCTAssertEqual(values.last?.ledger.bytes(for: .video), 7)
    }

    // MARK: - Engine: enabled peers

    func testEngineEnabledPeersEmitsEmptyListInitially() {
        let recorder = fixture.observe(_internal_observeEnabledChatLocalCopyPeerIds(postbox: fixture.postbox))
        let values = recorder.wait { !$0.isEmpty }
        XCTAssertEqual(values.first, [])
    }

    func testEngineEnabledPeersEmitsCurrentListOnSubscription() {
        let a = user(2231)
        let b = user(2232)
        fixture.transaction { t in
            Store.setPolicy(transaction: t, peerId: b, policy: Policy(enabled: true))
            Store.setPolicy(transaction: t, peerId: a, policy: Policy(enabled: true))
        }
        let recorder = fixture.observe(_internal_observeEnabledChatLocalCopyPeerIds(postbox: fixture.postbox))
        let values = recorder.wait { !$0.isEmpty }
        XCTAssertEqual(values.first, [a, b])
    }

    func testEngineEnabledPeersFollowsEnableDisableSequence() {
        let a = user(2241)
        let b = user(2242)
        let recorder = fixture.observe(_internal_observeEnabledChatLocalCopyPeerIds(postbox: fixture.postbox))
        recorder.wait { !$0.isEmpty }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: b, policy: Policy(enabled: true)))
        recorder.wait { $0.last == [b] }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: a, policy: Policy(enabled: true)))
        recorder.wait { $0.last == [a, b] }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: b, policy: Policy(enabled: false)))
        let values = recorder.wait { $0.last == [a] }
        XCTAssertEqual(values, [[], [b], [a, b], [a]])
    }

    func testEngineEnabledPeersSuppressesEqualListsAfterRepeatedSetPolicy() {
        let a = user(2243)
        let recorder = fixture.observe(_internal_observeEnabledChatLocalCopyPeerIds(postbox: fixture.postbox))
        recorder.wait { !$0.isEmpty }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: a, policy: Policy(enabled: true)))
        recorder.wait { $0.last == [a] }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: a, policy: Policy(enabled: true, limit: .bytes(5))))
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: a, policy: Policy(enabled: true, limit: .bytes(6))))
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: a, policy: Policy(enabled: false)))
        let values = recorder.wait { $0.last == [] && $0.count >= 3 }
        XCTAssertEqual(values, [[], [a], []])
    }

    func testEngineEnabledPeersLedgerOnlyChangeOfKnownPeerDoesNotChangeList() {
        let a = user(2244)
        let b = user(2245)
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: a, policy: Policy(enabled: true)))
        let recorder = fixture.observe(_internal_observeEnabledChatLocalCopyPeerIds(postbox: fixture.postbox))
        recorder.wait { $0.last == [a] }
        fixture.transaction { t in
            Store.adjustLedger(transaction: t, peerId: a) { $0.adjust(textBytes: 5) }
            Store.adjustLedger(transaction: t, peerId: b) { $0.adjust(textBytes: 5) }
        }
        _ = runToCompletion(_internal_setChatLocalCopyPolicy(postbox: fixture.postbox, peerId: b, policy: Policy(enabled: true)))
        let values = recorder.wait { $0.last == [a, b] }
        XCTAssertEqual(values, [[a], [a, b]])
    }

    func testEngineEnabledPeersNeverCompletes() {
        let run = runToCompletion(_internal_observeEnabledChatLocalCopyPeerIds(postbox: fixture.postbox), timeout: 0.6)
        XCTAssertFalse(run.completed)
        XCTAssertEqual(run.values.count, 1)
    }

    // MARK: - Cross-checks of decisions with store-backed ledger

    func testDecisionsWithStoredBytesFromLedgerTotal() {
        let peer = user(2250)
        let policy = enabledPolicy(limit: .bytes(100))
        let total = fixture.transaction { t -> Int64 in
            Store.setPolicy(transaction: t, peerId: peer, policy: policy)
            return Store.adjustLedger(transaction: t, peerId: peer) { ledger in
                ledger.adjust(textBytes: 10)
                ledger.adjust(kind: .photo, bytes: 50)
            }.totalBytes
        }
        XCTAssertEqual(total, 60)
        XCTAssertEqual(attachment(policy, size: 40, stored: total ?? -1), .save)
        XCTAssertEqual(attachment(policy, size: 41, stored: total ?? -1), .skip(.sizeLimitReached))
    }
}
