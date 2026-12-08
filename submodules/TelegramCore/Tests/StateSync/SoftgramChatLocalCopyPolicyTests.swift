import Foundation
import XCTest
import Postbox
import SwiftSignalKit
@testable import TelegramCore

final class SoftgramChatLocalCopyPolicyTests: StateSyncTestCase {
    private typealias Kind = SoftgramChatLocalCopyAttachmentKind

    private func enabled(_ limit: SoftgramChatLocalCopyLimit = .none) -> SoftgramChatLocalCopyPolicy {
        var policy = SoftgramChatLocalCopyPolicy(enabled: true, limit: limit)
        policy.saveStickersAndGifs = true
        return policy
    }

    // MARK: Coding

    func testCodingRoundTripAllLimits() throws {
        for limit in [SoftgramChatLocalCopyLimit.none, .bytes(5_000_000_000), .fromDate(1_700_000_000)] {
            var policy = enabled(limit)
            policy.saveVideos = false
            policy.pinnedOverride = true
            let decoded = try JSONDecoder().decode(SoftgramChatLocalCopyPolicy.self, from: JSONEncoder().encode(policy))
            XCTAssertEqual(decoded, policy)
        }
    }

    func testLegacyAndUnknownPayloads() throws {
        let empty = try JSONDecoder().decode(SoftgramChatLocalCopyPolicy.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, .defaultValue)
        XCTAssertFalse(empty.enabled)
        let partial = try JSONDecoder().decode(SoftgramChatLocalCopyPolicy.self, from: Data("{\"enabled\":true,\"future\":[1,2],\"limit\":{\"type\":\"bytes\",\"value\":7}}".utf8))
        XCTAssertTrue(partial.enabled)
        XCTAssertEqual(partial.limit, .bytes(7))
        XCTAssertTrue(partial.savePhotos)
        // An unknown limit type from a newer build never widens into "no limit".
        let unknown = try JSONDecoder().decode(SoftgramChatLocalCopyPolicy.self, from: Data("{\"enabled\":true,\"limit\":{\"type\":\"weeks\",\"value\":3}}".utf8))
        XCTAssertEqual(unknown.limit, .bytes(0))
        XCTAssertThrowsError(try JSONDecoder().decode(SoftgramChatLocalCopyPolicy.self, from: Data("{\"enabled\":\"yes\"}".utf8)))
        let ledger = try JSONDecoder().decode(SoftgramChatLocalCopyLedger.self, from: Data("{\"kind.photo\":10,\"kind.hologram\":5,\"kind.video\":-3,\"textBytes\":-1}".utf8))
        XCTAssertEqual(ledger.totalBytes, 10)
        XCTAssertEqual(ledger.breakdown, [.photo: 10])
        XCTAssertEqual(try JSONDecoder().decode(SoftgramChatLocalCopyLedger.self, from: Data("{}".utf8)), SoftgramChatLocalCopyLedger())
    }

    // MARK: Decisions

    func testDisabledSkipsEverythingEvenPinned() {
        var policy = SoftgramChatLocalCopyPolicy(enabled: false)
        policy.pinnedOverride = true
        XCTAssertEqual(policy.decideAttachment(kind: .photo, byteSize: 1, messageDate: 10, isPinned: true, storedBytes: 0), .skip(.disabled))
    }

    func testEveryKindToggle() {
        for kind in Kind.allCases {
            var policy = enabled()
            XCTAssertEqual(policy.decideAttachment(kind: kind, byteSize: 10, messageDate: 10, isPinned: false, storedBytes: 0), .save, "\(kind)")
            switch kind {
            case .photo: policy.savePhotos = false
            case .video: policy.saveVideos = false
            case .file: policy.saveFiles = false
            case .voiceOrRoundVideo: policy.saveVoiceAndRoundVideo = false
            case .audio: policy.saveAudio = false
            case .stickerOrGif: policy.saveStickersAndGifs = false
            case .other: policy.saveOther = false
            }
            XCTAssertFalse(policy.saves(kind: kind))
            XCTAssertEqual(policy.decideAttachment(kind: kind, byteSize: 10, messageDate: 10, isPinned: false, storedBytes: 0), .skip(.kindDisabled), "\(kind)")
            for other in Kind.allCases where other != kind {
                XCTAssertTrue(policy.saves(kind: other), "\(kind) must not affect \(other)")
            }
        }
    }

    func testDefaults() {
        let policy = SoftgramChatLocalCopyPolicy.defaultValue
        XCTAssertFalse(policy.enabled)
        XCTAssertEqual(policy.limit, .none)
        XCTAssertFalse(policy.pinnedOverride)
        XCTAssertFalse(policy.saveStickersAndGifs)
        for kind in Kind.allCases where kind != .stickerOrGif {
            XCTAssertTrue(policy.saves(kind: kind))
        }
    }

    func testDateLimitBoundaryIsInclusive() {
        let policy = enabled(.fromDate(1000))
        XCTAssertEqual(policy.decideAttachment(kind: .photo, byteSize: 1, messageDate: 999, isPinned: false, storedBytes: 0), .skip(.olderThanDate))
        XCTAssertEqual(policy.decideAttachment(kind: .photo, byteSize: 1, messageDate: 1000, isPinned: false, storedBytes: 0), .save)
        XCTAssertEqual(policy.decideAttachment(kind: .photo, byteSize: 1, messageDate: 1001, isPinned: false, storedBytes: 0), .save)
    }

    func testByteLimitExact() {
        let policy = enabled(.bytes(100))
        XCTAssertEqual(policy.decideAttachment(kind: .file, byteSize: 40, messageDate: 1, isPinned: false, storedBytes: 60), .save)
        XCTAssertEqual(policy.decideAttachment(kind: .file, byteSize: 41, messageDate: 1, isPinned: false, storedBytes: 60), .skip(.sizeLimitReached))
        XCTAssertEqual(policy.decideAttachment(kind: .file, byteSize: 1, messageDate: 1, isPinned: false, storedBytes: 100), .skip(.sizeLimitReached))
        XCTAssertEqual(policy.decideAttachment(kind: .file, byteSize: Int64.max, messageDate: 1, isPinned: false, storedBytes: 100), .skip(.sizeLimitReached))
    }

    func testZeroAndUnknownSizeAttachments() {
        let policy = enabled(.bytes(100))
        XCTAssertEqual(policy.decideAttachment(kind: .file, byteSize: 0, messageDate: 1, isPinned: false, storedBytes: 100), .save)
        XCTAssertEqual(policy.decideAttachment(kind: .file, byteSize: nil, messageDate: 1, isPinned: false, storedBytes: 99), .save)
        XCTAssertEqual(policy.decideAttachment(kind: .file, byteSize: nil, messageDate: 1, isPinned: false, storedBytes: 100), .skip(.sizeLimitReached))
        XCTAssertEqual(policy.decideAttachment(kind: .file, byteSize: -5, messageDate: 1, isPinned: false, storedBytes: 100), .save)
        XCTAssertEqual(enabled(.bytes(0)).decideAttachment(kind: .file, byteSize: 0, messageDate: 1, isPinned: false, storedBytes: 0), .save)
        XCTAssertEqual(enabled(.bytes(0)).decideAttachment(kind: .file, byteSize: 1, messageDate: 1, isPinned: false, storedBytes: 0), .skip(.sizeLimitReached))
    }

    func testPinnedOverrideBypassesKindAndLimits() {
        var policy = enabled(.bytes(10))
        policy.saveVideos = false
        XCTAssertEqual(policy.decideAttachment(kind: .video, byteSize: 50, messageDate: 1, isPinned: true, storedBytes: 10), .skip(.kindDisabled))
        policy.pinnedOverride = true
        XCTAssertEqual(policy.decideAttachment(kind: .video, byteSize: 50, messageDate: 1, isPinned: true, storedBytes: 10), .save)
        XCTAssertEqual(policy.decideAttachment(kind: .video, byteSize: 50, messageDate: 1, isPinned: false, storedBytes: 10), .skip(.kindDisabled))
        policy.limit = .fromDate(1000)
        XCTAssertEqual(policy.decideAttachment(kind: .video, byteSize: 50, messageDate: 1, isPinned: true, storedBytes: 0), .save)
    }

    // MARK: Ledger

    func testLedgerBreakdownArithmetic() {
        var ledger = SoftgramChatLocalCopyLedger()
        ledger.adjust(textBytes: 5)
        ledger.adjust(kind: .photo, bytes: 100)
        ledger.adjust(kind: .photo, bytes: 20)
        ledger.adjust(kind: .video, bytes: 1000)
        XCTAssertEqual(ledger.totalBytes, 1125)
        XCTAssertEqual(ledger.breakdown, [.photo: 120, .video: 1000])
        XCTAssertEqual(ledger.revision, 4)
        ledger.adjust(kind: .photo, bytes: -500)
        XCTAssertEqual(ledger.bytes(for: .photo), 0)
        XCTAssertNil(ledger.breakdown[.photo])
        XCTAssertEqual(ledger.totalBytes, 1005)
        ledger.adjust(kind: .video, bytes: Int64.max)
        XCTAssertEqual(ledger.bytes(for: .video), Int64.max)
        XCTAssertEqual(ledger.totalBytes, Int64.max)
        let decoded = try? JSONDecoder().decode(SoftgramChatLocalCopyLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertEqual(decoded, ledger)
    }

    func testClassifyMediaKinds() {
        XCTAssertNil(SoftgramChatLocalCopyAttachmentKind.classify(TelegramMediaAction(action: .historyCleared)))
    }

    // MARK: Persistence

    func testPersistenceRoundTripListingAndIsolation() {
        let a = StateSyncFixture.userPeerId(2101)
        let b = StateSyncFixture.userPeerId(2102)
        let c = StateSyncFixture.userPeerId(2103)
        var pa = enabled(.bytes(42))
        pa.pinnedOverride = true
        let result = self.fixture.transaction { transaction -> Bool in
            XCTAssertEqual(SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: a), .defaultValue)
            XCTAssertEqual(SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: a), SoftgramChatLocalCopyLedger())
            XCTAssertTrue(SoftgramChatLocalCopyStore.enabledPeerIds(transaction: transaction).isEmpty)
            SoftgramChatLocalCopyStore.setPolicy(transaction: transaction, peerId: a, policy: pa)
            SoftgramChatLocalCopyStore.setPolicy(transaction: transaction, peerId: b, policy: SoftgramChatLocalCopyPolicy(enabled: false))
            SoftgramChatLocalCopyStore.adjustLedger(transaction: transaction, peerId: c) { $0.adjust(kind: .audio, bytes: 9) }
            XCTAssertEqual(SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: a), pa)
            XCTAssertEqual(SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: c), .defaultValue)
            XCTAssertEqual(SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: c).bytes(for: .audio), 9)
            XCTAssertEqual(SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: a).totalBytes, 0)
            XCTAssertEqual(SoftgramChatLocalCopyStore.enabledPeerIds(transaction: transaction), [a])
            XCTAssertEqual(Set(SoftgramChatLocalCopyStore.peerIdsWithCopy(transaction: transaction)), Set([a, b, c]))
            SoftgramChatLocalCopyStore.setPolicy(transaction: transaction, peerId: b, policy: self.enabled())
            SoftgramChatLocalCopyStore.setPolicy(transaction: transaction, peerId: a, policy: SoftgramChatLocalCopyPolicy(enabled: false))
            XCTAssertEqual(SoftgramChatLocalCopyStore.enabledPeerIds(transaction: transaction), [b])
            // The existing archive collection is untouched.
            XCTAssertTrue(transaction.getItemCacheEntries(collectionId: -1).isEmpty)
            return true
        }
        XCTAssertEqual(result, true)
    }

    func testEngineLevelSignalsReflectWrites() {
        let peer = StateSyncFixture.userPeerId(2111)
        let postbox: Postbox = self.fixture.postbox
        XCTAssertEqual(self.fixture.wait(_internal_chatLocalCopyPolicy(postbox: postbox, peerId: peer)), .defaultValue)
        let policy = enabled(.fromDate(5))
        _ = self.fixture.wait(_internal_setChatLocalCopyPolicy(postbox: postbox, peerId: peer, policy: policy))
        self.fixture.transaction { transaction -> Void in
            SoftgramChatLocalCopyStore.adjustLedger(transaction: transaction, peerId: peer) { $0.adjust(kind: .photo, bytes: 3) }
        }
        let state = self.fixture.wait(_internal_observeChatLocalCopy(postbox: postbox, peerId: peer))
        XCTAssertEqual(state?.policy, policy)
        XCTAssertEqual(state?.ledger.breakdown, [.photo: 3])
        XCTAssertEqual(self.fixture.wait(_internal_observeEnabledChatLocalCopyPeerIds(postbox: postbox)), [peer])
    }
}
