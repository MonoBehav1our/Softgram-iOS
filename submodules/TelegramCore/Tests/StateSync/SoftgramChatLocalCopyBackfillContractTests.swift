import Foundation
import XCTest
import SwiftSignalKit
import Postbox
import TelegramApi
@testable import TelegramCore

enum BackfillContractScripted {
    case success(SoftgramChatLocalCopyBackfillPage)
    case failure(SoftgramChatLocalCopyBackfillFetchError)
}

/// A scripted history source (docs/contracts/step-c2-chat-local-copy-backfill.md, section 10).
final class BackfillContractFakeSource: SoftgramChatLocalCopyBackfillSource {
    private let lock = NSLock()
    private var _pages: [BackfillContractScripted] = []
    private var _calls: [MessageIndex?] = []
    private var _limits: [Int] = []
    private var _downloads: [String] = []
    private var _holesQueue: [Bool] = []
    private var _holes = false
    private var _blockForever = false
    private var _cancelledFetches = 0
    private var _startedFetches = 0
    var onDownload: ((TelegramMediaResource) -> Bool)?
    /// Delivery queue of the fake: async by default; the synchronous (contract sample `.single(page)`) shape has its own tests.
    var asyncDelivery = true
    var asyncFetchDelivery: Bool?
    var asyncDownloadDelivery: Bool?
    var fallback: BackfillContractScripted = .success(SoftgramChatLocalCopyBackfillPage(messageIds: [], beginningReached: false))

    var pages: [BackfillContractScripted] {
        get { self.lock.lock(); defer { self.lock.unlock() }; return self._pages }
        set { self.lock.lock(); self._pages = newValue; self.lock.unlock() }
    }
    var calls: [MessageIndex?] { self.lock.lock(); defer { self.lock.unlock() }; return self._calls }
    var limits: [Int] { self.lock.lock(); defer { self.lock.unlock() }; return self._limits }
    var downloads: [String] { self.lock.lock(); defer { self.lock.unlock() }; return self._downloads }
    var holes: Bool {
        get { self.lock.lock(); defer { self.lock.unlock() }; return self._holes }
        set { self.lock.lock(); self._holes = newValue; self.lock.unlock() }
    }
    var holesQueue: [Bool] {
        get { self.lock.lock(); defer { self.lock.unlock() }; return self._holesQueue }
        set { self.lock.lock(); self._holesQueue = newValue; self.lock.unlock() }
    }
    var blockForever: Bool {
        get { self.lock.lock(); defer { self.lock.unlock() }; return self._blockForever }
        set { self.lock.lock(); self._blockForever = newValue; self.lock.unlock() }
    }
    var cancelledFetches: Int { self.lock.lock(); defer { self.lock.unlock() }; return self._cancelledFetches }
    var startedFetches: Int { self.lock.lock(); defer { self.lock.unlock() }; return self._startedFetches }

    func fetchPage(peerId: PeerId, before: MessageIndex?, limit: Int) -> Signal<SoftgramChatLocalCopyBackfillPage, SoftgramChatLocalCopyBackfillFetchError> {
        self.lock.lock()
        self._calls.append(before)
        self._limits.append(limit)
        self._startedFetches += 1
        let blocked = self._blockForever
        let next: BackfillContractScripted
        if self._pages.isEmpty {
            next = self.fallback
        } else {
            next = self._pages.removeFirst()
        }
        self.lock.unlock()
        if blocked {
            return Signal { _ in
                return ActionDisposable { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self._cancelledFetches += 1
                    self.lock.unlock()
                }
            }
        }
        let asyncDelivery = self.asyncFetchDelivery ?? self.asyncDelivery
        return Signal { subscriber in
            let deliver = {
                switch next {
                case let .success(page):
                    subscriber.putNext(page)
                    subscriber.putCompletion()
                case let .failure(error):
                    subscriber.putError(error)
                }
            }
            if asyncDelivery {
                DispatchQueue.global().async { deliver() }
            } else {
                deliver()
            }
            return EmptyDisposable
        }
    }

    func hasRemainingHoles(transaction: Transaction, peerId: PeerId) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        if !self._holesQueue.isEmpty {
            return self._holesQueue.removeFirst()
        }
        return self._holes
    }

    func downloadAttachment(peerId: PeerId, message: Message, media: Media, resource: TelegramMediaResource) -> Signal<Bool, NoError> {
        self.lock.lock()
        self._downloads.append(resource.id.stringRepresentation)
        self.lock.unlock()
        let handler = self.onDownload
        let asyncDelivery = self.asyncDownloadDelivery ?? self.asyncDelivery
        return Signal { subscriber in
            let deliver = {
                let result = handler?(resource) ?? false
                subscriber.putNext(result)
                subscriber.putCompletion()
            }
            if asyncDelivery {
                DispatchQueue.global().async { deliver() }
            } else {
                deliver()
            }
            return EmptyDisposable
        }
    }
}

final class BackfillContractClock {
    private let lock = NSLock()
    private var value: Int32
    init(_ value: Int32) { self.value = value }
    var now: Int32 {
        get { self.lock.lock(); defer { self.lock.unlock() }; return self.value }
        set { self.lock.lock(); self.value = newValue; self.lock.unlock() }
    }
}

/// Black-box tests of docs/contracts/step-c2-chat-local-copy-backfill.md, written from the contracts alone.
final class SoftgramChatLocalCopyBackfillContractTests: StateSyncTestCase {
    typealias Support = SoftgramChatLocalCopySupport
    typealias Policy = SoftgramChatLocalCopyPolicy
    typealias Store = SoftgramChatLocalCopyStore
    typealias BStore = SoftgramChatLocalCopyBackfillStore
    typealias Page = SoftgramChatLocalCopyBackfillPage
    typealias Status = SoftgramChatLocalCopyBackfillStatus
    typealias Source = BackfillContractFakeSource

    private var savedReserve: Int64 = 0
    private let base: Int32 = 1_700_000_000
    private var peer: PeerId { return StateSyncFixture.userPeerId(3301) }
    private var otherPeer: PeerId { return StateSyncFixture.userPeerId(3302) }
    private var thirdPeer: PeerId { return StateSyncFixture.userPeerId(3303) }
    private var secretPeer: PeerId { return PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(78)) }
    private var clock = BackfillContractClock(1_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        self.savedReserve = SoftgramChatLocalCopySpaceProbe.reserveBytes
        SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = nil
        SoftgramChatLocalCopySpaceProbe.reserveBytes = 0
        self.clock = BackfillContractClock(1_000_000)
    }

    override func tearDown() {
        SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = nil
        SoftgramChatLocalCopySpaceProbe.reserveBytes = self.savedReserve
        super.tearDown()
    }

    // MARK: - Helpers

    private func setMode(_ mode: SoftgramChatLocalCopyMode, peer: PeerId? = nil, _ configure: (inout Policy) -> Void = { _ in }) {
        var policy = Policy(enabled: true)
        policy.mode = mode
        configure(&policy)
        Support.setPolicy(self.fixture, peerId: peer ?? self.peer, policy)
    }

    private func full(peer: PeerId? = nil, _ configure: (inout Policy) -> Void = { _ in }) {
        self.setMode(.full, peer: peer, configure)
    }

    @discardableResult
    private func put(_ id: Int32, peer: PeerId? = nil, ts: Int32? = nil, media: [Media] = [], tags: MessageTags = []) -> MessageId {
        let p = peer ?? self.peer
        return Support.store(self.fixture, peerId: p, id: id, timestamp: ts ?? (self.base + id), authorId: p, text: "text \(id)", media: media, tags: tags)
    }

    private func putRange(_ ids: ClosedRange<Int32>, peer: PeerId? = nil) {
        for id in ids { self.put(id, peer: peer) }
    }

    private func mid(_ id: Int32, peer: PeerId? = nil) -> MessageId {
        return MessageId(peerId: peer ?? self.peer, namespace: Namespaces.Message.Cloud, id: id)
    }

    private func idx(_ id: Int32, ts: Int32? = nil, peer: PeerId? = nil) -> MessageIndex {
        return MessageIndex(id: self.mid(id, peer: peer), timestamp: ts ?? (self.base + id))
    }

    private func page(_ ids: [Int32], beginning: Bool = false, peer: PeerId? = nil) -> BackfillContractScripted {
        return .success(Page(messageIds: ids.map { self.mid($0, peer: peer) }, beginningReached: beginning))
    }

    private func emptyPage(beginning: Bool = false) -> BackfillContractScripted {
        return .success(Page(messageIds: [], beginningReached: beginning))
    }

    private func env(pageSize: Int = 100, maxNoProgress: Int32 = 5, maxRewalks: Int32 = 2, backoff: @escaping (Int32) -> Int32 = { $0 * 10 }) -> SoftgramChatLocalCopyBackfillEnvironment {
        let clock = self.clock
        return SoftgramChatLocalCopyBackfillEnvironment(pageSize: pageSize, maxNoProgress: maxNoProgress, maxRewalks: maxRewalks, networkBackoff: backoff, now: { clock.now })
    }

    struct RunResult {
        let stopped: Bool
        let status: Status
    }

    @discardableResult
    private func run(_ source: Source, peer: PeerId? = nil, env: SoftgramChatLocalCopyBackfillEnvironment? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> RunResult {
        let signal = softgramChatLocalCopyRunBackfill(postbox: self.fixture.postbox, peerId: peer ?? self.peer, source: source, environment: env ?? self.env())
        let outcome = try XCTUnwrap(self.fixture.wait(signal, timeout: 60.0, file: file, line: line), file: file, line: line)
        switch outcome {
        case let .finished(status):
            return RunResult(stopped: false, status: status)
        case let .stopped(status):
            return RunResult(stopped: true, status: status)
        }
    }

    private func status(_ peer: PeerId? = nil) -> Status {
        let p = peer ?? self.peer
        return self.fixture.transaction { t -> Status in
            return BStore.status(transaction: t, peerId: p)
        }!
    }

    private func storedDict(_ peer: PeerId? = nil) -> [String: Any]? {
        let p = peer ?? self.peer
        let stored: SoftgramChatLocalCopyBackfillState?? = self.fixture.transaction { t -> SoftgramChatLocalCopyBackfillState? in
            return BStore.storedState(transaction: t, peerId: p)
        }
        guard let outer = stored, let state = outer else { return nil }
        guard let data = try? JSONEncoder().encode(state) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func dict(_ peer: PeerId? = nil) -> [String: Any] {
        let p = peer ?? self.peer
        let state: SoftgramChatLocalCopyBackfillState? = self.fixture.transaction { t -> SoftgramChatLocalCopyBackfillState in
            return BStore.state(transaction: t, peerId: p)
        }
        guard let state, let data = try? JSONEncoder().encode(state) else { return [:] }
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    private func int(_ d: [String: Any], _ key: String) -> Int? {
        return (d[key] as? NSNumber)?.intValue
    }

    private func bool(_ d: [String: Any], _ key: String) -> Bool {
        return (d[key] as? NSNumber)?.boolValue ?? false
    }

    private func setState(_ json: [String: Any], peer: PeerId? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let p = peer ?? self.peer
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let state = try? JSONDecoder().decode(SoftgramChatLocalCopyBackfillState.self, from: data) else {
            XCTFail("cannot build backfill state from \(json)", file: file, line: line)
            return
        }
        self.fixture.transaction { t -> Void in
            BStore.setState(transaction: t, peerId: p, state: state)
        }
    }

    private func entryKeys(collection: Int8) -> [String] {
        return self.fixture.transaction { t -> [String] in
            return t.getItemCacheEntries(collectionId: collection).map { $0.0.key.stringValue }
        } ?? []
    }

    private func msgs(_ peer: PeerId? = nil) -> [SoftgramChatLocalCopyMessage] {
        return Support.messages(self.fixture, peerId: peer ?? self.peer)
    }

    private func count(_ peer: PeerId? = nil) -> Int {
        return Support.count(self.fixture, peerId: peer ?? self.peer)
    }

    private func ledgerAdd(_ kind: SoftgramChatLocalCopyAttachmentKind, _ bytes: Int64) {
        let p = self.peer
        self.fixture.transaction { t -> Void in
            Store.adjustLedger(transaction: t, peerId: p) { $0.adjust(kind: kind, bytes: bytes) }
        }
    }

    private func policyOf(_ peer: PeerId? = nil) -> Policy {
        let p = peer ?? self.peer
        return self.fixture.transaction { t -> Policy in Store.policy(transaction: t, peerId: p) } ?? .defaultValue
    }

    private func restart(_ peer: PeerId? = nil) {
        let _ = self.fixture.wait(_internal_restartChatLocalCopyBackfill(postbox: self.fixture.postbox, peerId: peer ?? self.peer))
    }

    private func startManager(_ source: Source, env: SoftgramChatLocalCopyBackfillEnvironment? = nil) -> Disposable {
        return managedSoftgramChatLocalCopyBackfill(postbox: self.fixture.postbox, source: source, environment: env ?? self.env()).start()
    }

    // MARK: - State coding and persistence

    func testFreshPeerReadsAsIdleWithZeroCounters() {
        let s = self.status()
        XCTAssertEqual(s.phase, .idle)
        XCTAssertNil(s.pauseReason)
        XCTAssertNil(s.pausedUntil)
        XCTAssertFalse(s.beginningReached)
        XCTAssertNil(s.oldestMessageId)
        XCTAssertNil(s.oldestTimestamp)
        XCTAssertEqual(s.pagesFetched, 0)
        XCTAssertEqual(s.messagesSeen, 0)
        XCTAssertEqual(s.messagesCaptured, 0)
        XCTAssertEqual(s.noProgressCount, 0)
        XCTAssertNil(s.lastError)
        XCTAssertFalse(s.isComplete)
        XCTAssertNil(self.storedDict())
    }

    func testStateRoundTripThroughStoreAndStatus() {
        self.setState(["phase": "paused", "pauseReason": "network", "pausedUntil": 5000, "cursorNamespace": 0, "cursorId": 5, "cursorTimestamp": 1234, "pagesFetched": 3, "messagesSeen": 40, "messagesCaptured": 30, "noProgressCount": 2, "lastError": "network", "beginningReached": false])
        let s = self.status()
        XCTAssertEqual(s.phase, .paused)
        XCTAssertEqual(s.pauseReason, .network)
        XCTAssertEqual(s.pausedUntil, 5000)
        XCTAssertEqual(s.oldestMessageId, self.mid(5))
        XCTAssertEqual(s.oldestTimestamp, 1234)
        XCTAssertEqual(s.pagesFetched, 3)
        XCTAssertEqual(s.messagesSeen, 40)
        XCTAssertEqual(s.messagesCaptured, 30)
        XCTAssertEqual(s.noProgressCount, 2)
        XCTAssertEqual(s.lastError, "network")
        XCTAssertFalse(s.beginningReached)
        XCTAssertFalse(s.isComplete)
    }

    func testEveryPhaseStringMapsToItsStatusPhase() {
        let table: [(String, Status.Phase)] = [("idle", .idle), ("running", .running), ("paused", .paused), ("complete", .complete), ("failed", .failed)]
        for (string, phase) in table {
            self.setState(["phase": string])
            XCTAssertEqual(self.status().phase, phase, string)
        }
        self.setState(["phase": "complete", "beginningReached": true])
        XCTAssertTrue(self.status().isComplete)
        XCTAssertTrue(self.status().beginningReached)
    }

    func testEveryPauseReasonStringMaps() {
        let table: [(String, Status.PauseReason)] = [("floodWait", .floodWait), ("lowSpace", .lowSpace), ("limitReached", .limitReached), ("network", .network)]
        for (string, reason) in table {
            self.setState(["phase": "paused", "pauseReason": string, "pausedUntil": 9])
            XCTAssertEqual(self.status().pauseReason, reason, string)
        }
    }

    func testEmptyPayloadDecodesToFreshState() throws {
        self.setState([:])
        let s = self.status()
        XCTAssertEqual(s.phase, .idle)
        XCTAssertEqual(s.pagesFetched, 0)
        XCTAssertNil(s.oldestMessageId)
        XCTAssertFalse(s.beginningReached)
        let fresh = self.fixture.transaction { t -> SoftgramChatLocalCopyBackfillState in
            BStore.state(transaction: t, peerId: self.otherPeer)
        }
        let decoded = try JSONDecoder().decode(SoftgramChatLocalCopyBackfillState.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded, fresh)
        XCTAssertEqual(decoded, SoftgramChatLocalCopyBackfillState())
    }

    func testUnknownExtraFieldsAreIgnored() {
        self.setState(["phase": "running", "future": [1, 2], "other": "x"])
        XCTAssertEqual(self.status().phase, .running)
    }

    func testUnknownPhaseReadsAsPaused() {
        self.setState(["phase": "hibernating-v9"])
        XCTAssertEqual(self.status().phase, .paused)
    }

    func testSavedStateWritesVersionOne() {
        self.setState(["phase": "running"])
        XCTAssertEqual(self.int(self.dict(), "version"), 1)
    }

    func testStateKeyLivesInCollectionMinusThreeAndNotInMinusOne() {
        self.setState(["phase": "running"])
        XCTAssertTrue(self.entryKeys(collection: -3).contains("shadow.copy.v1.backfill.\(self.peer.toInt64())"))
        XCTAssertTrue(self.entryKeys(collection: -1).isEmpty)
    }

    func testUndecodableEntryReadsAsFreshIdle() {
        struct Garbage: Codable { var phase: Int32 }
        let p = self.peer
        self.fixture.transaction { t -> Void in
            t.putItemCacheEntry(id: BStore.stateKey(p), entry: CodableEntry(Garbage(phase: 7))!)
        }
        XCTAssertEqual(self.status().phase, .idle)
        XCTAssertEqual(self.status().pagesFetched, 0)
        XCTAssertNil(self.storedDict())
    }

    func testStatePerPeerIsIndependent() {
        self.setState(["phase": "complete", "beginningReached": true], peer: self.peer)
        XCTAssertEqual(self.status(self.otherPeer).phase, .idle)
        XCTAssertEqual(self.status(self.peer).phase, .complete)
    }

    func testKickBumpsGenerationInCollectionMinusThree() {
        self.fixture.transaction { t -> Void in BStore.kick(transaction: t) }
        XCTAssertTrue(self.entryKeys(collection: -3).contains("shadow.copy.v1.backfill.kick"))
        XCTAssertTrue(self.entryKeys(collection: -1).isEmpty)
    }

    // MARK: - Environment defaults and clamping

    func testDefaultEnvironment() {
        let e = SoftgramChatLocalCopyBackfillEnvironment()
        XCTAssertEqual(e.pageSize, 100)
        XCTAssertEqual(e.maxNoProgress, 5)
        XCTAssertEqual(e.maxRewalks, 2)
        XCTAssertEqual(e.networkBackoff(1), 30)
        XCTAssertEqual(e.networkBackoff(0), 30)
        XCTAssertEqual(e.networkBackoff(2), 60)
        XCTAssertEqual(e.networkBackoff(3), 90)
        XCTAssertEqual(e.networkBackoff(20), 600)
        XCTAssertEqual(e.networkBackoff(1000), 600)
        let wall = Int32(Date().timeIntervalSince1970)
        XCTAssertLessThan(abs(e.now() - wall), 5)
    }

    func testEnvironmentClamps() {
        let e = SoftgramChatLocalCopyBackfillEnvironment(pageSize: 0, maxNoProgress: 0, maxRewalks: -4)
        XCTAssertEqual(e.pageSize, 1)
        XCTAssertEqual(e.maxNoProgress, 1)
        XCTAssertEqual(e.maxRewalks, 0)
        let n = SoftgramChatLocalCopyBackfillEnvironment(pageSize: -10)
        XCTAssertEqual(n.pageSize, 1)
    }

    // MARK: - Mode transitions (setPolicy)

    func testOffToFullWithoutStateLeavesStateAbsent() {
        self.full()
        XCTAssertNil(self.storedDict())
        XCTAssertEqual(self.status().phase, .idle)
    }

    func testFirstEnableLeavesStateAbsent() {
        // Step K: a converted legacy append-only copy is exactly this case (enabled, no backfill state): the manager
        // starts it at launch (testManagerStartsAnIdleFullPeerOnLaunch) without any policy write.
        self.full()
        XCTAssertNil(self.storedDict())
    }

    func testOnToOnKeepsStateUnchanged() {
        self.full()
        self.setState(["phase": "complete", "beginningReached": true, "pagesFetched": 9, "messagesSeen": 9, "messagesCaptured": 9, "cursorNamespace": 0, "cursorId": 1, "cursorTimestamp": 5])
        let before = self.dict()
        self.full()
        XCTAssertEqual(NSDictionary(dictionary: self.dict()), NSDictionary(dictionary: before))
    }

    func testFullToOffKeepsStateUnchanged() {
        self.full()
        self.setState(["phase": "paused", "pauseReason": "floodWait", "pausedUntil": 777, "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": 9, "pagesFetched": 2, "messagesSeen": 3, "messagesCaptured": 3, "lastError": "FLOOD_WAIT_9"])
        let before = self.status()
        let beforeDict = self.dict()
        self.setMode(.off)
        XCTAssertEqual(self.status(), before)
        XCTAssertEqual(NSDictionary(dictionary: self.dict()), NSDictionary(dictionary: beforeDict))
    }

    func testOffDeletesNothing() {
        self.full()
        self.putRange(1...3)
        Support.capture(self.fixture, ids: [self.mid(1), self.mid(2), self.mid(3)])
        let ledger = Support.state(self.fixture, peerId: self.peer)?.ledger
        self.setMode(.off)
        XCTAssertEqual(self.count(), 3)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peer)?.ledger, ledger)
    }

    func testOffToFullResumeFromRunningKeepsCursorAndSetsTopRewalkPending() {
        self.full()
        self.setState(["phase": "running", "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": 9, "pagesFetched": 2, "messagesSeen": 3, "messagesCaptured": 3, "noProgressCount": 1])
        self.setMode(.off)
        self.full()
        let s = self.status()
        XCTAssertEqual(s.phase, .running)
        XCTAssertEqual(s.oldestMessageId, self.mid(4))
        XCTAssertEqual(s.pagesFetched, 2)
        XCTAssertEqual(s.noProgressCount, 1)
        XCTAssertTrue(self.bool(self.dict(), "topRewalkPending"))
    }

    func testOffToFullResumeFromPausedKeepsPauseAndSetsTopRewalkPending() {
        self.full()
        self.setState(["phase": "paused", "pauseReason": "floodWait", "pausedUntil": 4242, "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": 9, "pagesFetched": 2])
        self.setMode(.off)
        self.full()
        let s = self.status()
        XCTAssertEqual(s.phase, .paused)
        XCTAssertEqual(s.pauseReason, .floodWait)
        XCTAssertEqual(s.pausedUntil, 4242)
        XCTAssertEqual(s.oldestMessageId, self.mid(4))
        XCTAssertTrue(self.bool(self.dict(), "topRewalkPending"))
    }

    func testOffToFullResumeFromIdleChangesNothing() {
        self.full()
        self.setState(["phase": "idle"])
        let before = self.dict()
        self.setMode(.off)
        self.full()
        XCTAssertEqual(self.status().phase, .idle)
        XCTAssertFalse(self.bool(self.dict(), "topRewalkPending"))
        XCTAssertEqual(NSDictionary(dictionary: self.dict()), NSDictionary(dictionary: before))
    }

    func testOffToFullResumeFromCompleteRewalksButKeepsCounters() {
        self.full()
        self.setState(["phase": "complete", "beginningReached": true, "cursorNamespace": 0, "cursorId": 1, "cursorTimestamp": 3, "pagesFetched": 6, "messagesSeen": 20, "messagesCaptured": 18, "rewalks": 2, "noProgressCount": 3, "topRewalkPending": true, "lastError": "old"])
        self.setMode(.off)
        self.full()
        let s = self.status()
        XCTAssertEqual(s.phase, .running)
        XCTAssertNil(s.oldestMessageId)
        XCTAssertFalse(s.beginningReached)
        XCTAssertEqual(s.noProgressCount, 0)
        XCTAssertNil(s.lastError)
        XCTAssertEqual(s.pagesFetched, 6)
        XCTAssertEqual(s.messagesSeen, 20)
        XCTAssertEqual(s.messagesCaptured, 18)
        XCTAssertEqual(self.int(self.dict(), "rewalks") ?? 0, 0)
        XCTAssertFalse(self.bool(self.dict(), "topRewalkPending"))
    }

    func testOffToFullResumeFromFailedRewalksButKeepsCounters() {
        self.full()
        self.setState(["phase": "failed", "lastError": "noProgress", "cursorNamespace": 0, "cursorId": 3, "cursorTimestamp": 3, "pagesFetched": 5, "noProgressCount": 5, "rewalks": 1])
        self.setMode(.off)
        self.full()
        let s = self.status()
        XCTAssertEqual(s.phase, .running)
        XCTAssertNil(s.oldestMessageId)
        XCTAssertEqual(s.noProgressCount, 0)
        XCTAssertNil(s.lastError)
        XCTAssertEqual(s.pagesFetched, 5)
    }

    func testFullToFullLeavesStateUnchanged() {
        self.full()
        self.setState(["phase": "paused", "pauseReason": "limitReached", "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": 9, "pagesFetched": 2])
        let before = self.dict()
        self.full { $0.limit = .bytes(5_000_000) }
        XCTAssertEqual(NSDictionary(dictionary: self.dict()), NSDictionary(dictionary: before))
        XCTAssertEqual(self.status().phase, .paused)
        XCTAssertEqual(self.status().pauseReason, .limitReached)
    }

    // MARK: - Runner: preconditions

    func testRunWithPolicyNotFullIsStoppedAndWritesNothing() throws {
        let source = Source()
        let none = try self.run(source)
        XCTAssertTrue(none.stopped)
        self.setMode(.off)
        let off = try self.run(source)
        XCTAssertTrue(off.stopped)
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertNil(self.storedDict())
        XCTAssertEqual(self.count(), 0)
    }

    func testRunOfStoppedKeepsExistingState() throws {
        self.full()
        self.setState(["phase": "running", "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": 9, "pagesFetched": 2])
        self.setMode(.off)
        self.setState(["phase": "running", "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": 9, "pagesFetched": 2])
        let before = self.dict()
        let r = try self.run(Source())
        XCTAssertTrue(r.stopped)
        XCTAssertEqual(NSDictionary(dictionary: self.dict()), NSDictionary(dictionary: before))
    }

    func testSecretChatCompletesImmediatelyWithoutSourceCall() throws {
        self.full(peer: self.secretPeer)
        let source = Source()
        let r = try self.run(source, peer: self.secretPeer)
        XCTAssertFalse(r.stopped)
        XCTAssertEqual(r.status.phase, .complete)
        XCTAssertTrue(r.status.beginningReached)
        XCTAssertTrue(source.calls.isEmpty)
        let d = self.dict(self.secretPeer)
        XCTAssertNotNil(self.int(d, "startedAt"))
        // A second run changes nothing and still makes no call.
        let again = try self.run(source, peer: self.secretPeer)
        XCTAssertEqual(again.status.phase, .complete)
        XCTAssertTrue(source.calls.isEmpty)
    }

    func testSecretChatStoppedWhenNotFull() throws {
        self.setMode(.off, peer: self.secretPeer)
        let r = try self.run(Source(), peer: self.secretPeer)
        XCTAssertTrue(r.stopped)
        XCTAssertNil(self.storedDict(self.secretPeer))
    }

    func testCompleteAndFailedStatesFinishWithoutSourceCall() throws {
        self.full()
        for json in [["phase": "complete", "beginningReached": true], ["phase": "failed", "lastError": "boom"]] as [[String: Any]] {
            self.setState(json)
            let source = Source()
            let r = try self.run(source)
            XCTAssertFalse(r.stopped)
            XCTAssertEqual(r.status.phase, self.status().phase)
            XCTAssertTrue(source.calls.isEmpty, "\(json)")
        }
        XCTAssertEqual(self.status().phase, .failed)
        XCTAssertEqual(self.status().lastError, "boom")
    }

    // MARK: - Runner: walking

    func testMultiPageWalkCapturesEverythingToTheBeginning() throws {
        self.full()
        self.putRange(1...5)
        let source = Source()
        source.pages = [self.page([5, 4]), self.page([3, 2]), self.page([1], beginning: true)]
        let r = try self.run(source, env: self.env(pageSize: 2))
        XCTAssertFalse(r.stopped)
        let s = r.status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertTrue(s.beginningReached)
        XCTAssertTrue(s.isComplete)
        XCTAssertEqual(s.oldestMessageId, self.mid(1))
        XCTAssertEqual(s.oldestTimestamp, self.base + 1)
        XCTAssertEqual(s.pagesFetched, 3)
        XCTAssertEqual(s.messagesSeen, 5)
        XCTAssertEqual(s.messagesCaptured, 5)
        XCTAssertEqual(s.noProgressCount, 0)
        XCTAssertNil(s.lastError)
        XCTAssertNil(s.pauseReason)
        XCTAssertNil(s.pausedUntil)
        XCTAssertEqual(source.calls, [nil, self.idx(4), self.idx(2)])
        XCTAssertEqual(source.limits, [2, 2, 2])
        XCTAssertEqual(self.msgs().map { $0.id.id }, [1, 2, 3, 4, 5])
        XCTAssertEqual(self.count(), 5)
        XCTAssertEqual(self.status(), s)
        XCTAssertNotNil(self.int(self.dict(), "startedAt"))
    }

    func testRunnerPassesPageSizeAsLimit() throws {
        self.full()
        let source = Source()
        source.pages = [self.emptyPage(beginning: true)]
        try self.run(source, env: self.env(pageSize: 37))
        XCTAssertEqual(source.limits, [37])
    }

    func testEmptyChatCompletesAfterOnePage() throws {
        self.full()
        let source = Source()
        source.pages = [self.emptyPage(beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertTrue(s.beginningReached)
        XCTAssertEqual(s.pagesFetched, 1)
        XCTAssertEqual(s.messagesSeen, 0)
        XCTAssertEqual(s.messagesCaptured, 0)
        XCTAssertEqual(s.noProgressCount, 0)
        XCTAssertNil(s.oldestMessageId)
        XCTAssertEqual(source.calls.count, 1)
    }

    func testAlreadyCapturedMessagesAreNotCountedAsNewButMoveTheCursor() throws {
        self.full()
        self.putRange(1...3)
        Support.capture(self.fixture, ids: [self.mid(1), self.mid(2), self.mid(3)])
        let ledgerBefore = Support.state(self.fixture, peerId: self.peer)?.ledger
        let source = Source()
        source.pages = [self.page([3, 2]), self.page([1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(s.messagesSeen, 3)
        XCTAssertEqual(s.messagesCaptured, 0)
        XCTAssertEqual(s.pagesFetched, 2)
        XCTAssertEqual(source.calls, [nil, self.idx(2)])
        XCTAssertEqual(self.count(), 3)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peer)?.ledger, ledgerBefore)
    }

    func testMixedAlreadyCapturedAndNewCountsOnlyNew() throws {
        self.full()
        self.putRange(1...4)
        Support.capture(self.fixture, ids: [self.mid(4), self.mid(2)])
        let source = Source()
        source.pages = [self.page([4, 3, 2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.messagesSeen, 4)
        XCTAssertEqual(s.messagesCaptured, 2)
        XCTAssertEqual(self.count(), 4)
    }

    func testPageIdsOfOtherPeersDuplicatesUnstoredAndNotOlderAreIgnored() throws {
        self.full()
        self.putRange(1...6)
        self.put(50, peer: self.otherPeer, ts: self.base + 2)
        let source = Source()
        let foreign = MessageId(peerId: self.otherPeer, namespace: Namespaces.Message.Cloud, id: 50)
        let unstored = self.mid(99)
        source.pages = [
            self.page([6, 5]),
            .success(Page(messageIds: [self.mid(5), self.mid(6), foreign, unstored, self.mid(3), self.mid(3), self.mid(4)], beginningReached: false)),
            self.page([2, 1], beginning: true)
        ]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        // page 1: 2; page 2: 4 and 3 (5 and 6 are not older than the cursor, the rest is ignored); page 3: 2
        XCTAssertEqual(s.messagesSeen, 6)
        XCTAssertEqual(s.messagesCaptured, 6)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(self.count(self.otherPeer), 0)
        XCTAssertEqual(source.calls, [nil, self.idx(5), self.idx(3)])
    }

    func testCursorIsTheOldestAcceptedMessageEvenWhenPageIsUnordered() throws {
        self.full()
        self.putRange(1...4)
        let source = Source()
        source.pages = [self.page([3, 4, 2]), self.page([1], beginning: true)]
        try self.run(source)
        XCTAssertEqual(source.calls, [nil, self.idx(2)])
    }

    func testPageOfOnlyIgnoredIdsCountsAsNoProgress() throws {
        self.full()
        self.putRange(1...5)
        let source = Source()
        source.pages = [self.page([5]), self.page([5]), self.page([5])]
        let s = try self.run(source, env: self.env(maxNoProgress: 2)).status
        XCTAssertEqual(s.phase, .failed)
        XCTAssertEqual(s.lastError, "noProgress")
        XCTAssertEqual(s.noProgressCount, 2)
        XCTAssertEqual(s.oldestMessageId, self.mid(5))
        XCTAssertEqual(source.calls.count, 3)
    }

    // MARK: - Runner: bounded no-progress retries

    func testEmptyNonBeginningPagesFailWithNoProgressAfterMax() throws {
        self.full()
        self.putRange(1...3)
        let source = Source()
        let s = try self.run(source, env: self.env(maxNoProgress: 3)).status
        XCTAssertEqual(s.phase, .failed)
        XCTAssertEqual(s.lastError, "noProgress")
        XCTAssertEqual(s.noProgressCount, 3)
        XCTAssertEqual(s.pagesFetched, 3)
        XCTAssertEqual(source.calls.count, 3)
        XCTAssertFalse(s.beginningReached)
        XCTAssertEqual(self.count(), 0)
    }

    func testMaxNoProgressOfOneFailsOnFirstEmptyPage() throws {
        self.full()
        let source = Source()
        let s = try self.run(source, env: self.env(maxNoProgress: 1)).status
        XCTAssertEqual(s.phase, .failed)
        XCTAssertEqual(source.calls.count, 1)
    }

    func testProgressResetsTheNoProgressCounter() throws {
        self.full()
        self.putRange(1...5)
        let source = Source()
        source.pages = [self.emptyPage(), self.emptyPage(), self.page([5, 4]), self.emptyPage(), self.emptyPage(), self.page([3, 2, 1], beginning: true)]
        let s = try self.run(source, env: self.env(maxNoProgress: 3)).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(s.noProgressCount, 0)
        XCTAssertEqual(s.pagesFetched, 6)
        XCTAssertEqual(s.messagesCaptured, 5)
        XCTAssertEqual(source.calls, [nil, nil, nil, self.idx(4), self.idx(4), self.idx(4)])
    }

    func testFailedStateStaysFailedUntilRestart() throws {
        self.full()
        let source = Source()
        try self.run(source, env: self.env(maxNoProgress: 1))
        let calls = source.calls.count
        let again = try self.run(source)
        XCTAssertEqual(again.status.phase, .failed)
        XCTAssertEqual(source.calls.count, calls)
    }

    // MARK: - Runner: holes and re-walks

    func testBeginningWithHolesRewalksUpToMaxThenFailsWithHolesRemain() throws {
        self.full()
        self.putRange(1...2)
        let source = Source()
        source.holes = true
        source.pages = [self.page([2, 1], beginning: true), self.page([2, 1], beginning: true), self.page([2, 1], beginning: true)]
        let s = try self.run(source, env: self.env(maxRewalks: 2)).status
        XCTAssertEqual(s.phase, .failed)
        XCTAssertEqual(s.lastError, "holesRemain")
        XCTAssertFalse(s.beginningReached)
        XCTAssertEqual(source.calls, [nil, nil, nil])
        XCTAssertEqual(self.int(self.dict(), "rewalks"), 2)
        XCTAssertEqual(self.count(), 2)
    }

    func testHolesThatDisappearAfterARewalkLetTheWalkComplete() throws {
        self.full()
        self.putRange(1...2)
        let source = Source()
        source.holesQueue = [true, false]
        source.pages = [self.page([2, 1], beginning: true), self.page([2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertTrue(s.beginningReached)
        XCTAssertEqual(source.calls, [nil, nil])
        XCTAssertEqual(self.int(self.dict(), "rewalks"), 1)
    }

    func testMaxRewalksZeroFailsAtOnceWhenHolesRemain() throws {
        self.full()
        self.putRange(1...2)
        let source = Source()
        source.holes = true
        source.pages = [self.page([2, 1], beginning: true)]
        let s = try self.run(source, env: self.env(maxRewalks: 0)).status
        XCTAssertEqual(s.phase, .failed)
        XCTAssertEqual(s.lastError, "holesRemain")
        XCTAssertEqual(source.calls.count, 1)
    }

    func testBeginningWithoutHolesNeverCompletesWhileHolesRemain() throws {
        // Completeness needs both: beginning proven AND no holes.
        self.full()
        self.putRange(1...2)
        let source = Source()
        source.holes = true
        source.pages = [self.page([2, 1], beginning: true)]
        let s = try self.run(source, env: self.env(maxRewalks: 0)).status
        XCTAssertFalse(s.isComplete)
        XCTAssertFalse(s.beginningReached)
    }

    func testHolesWithoutBeginningDoNotAffectTheWalk() throws {
        self.full()
        self.putRange(1...3)
        let source = Source()
        source.holes = true
        source.pages = [self.page([3, 2]), self.page([1])]
        let s = try self.run(source, env: self.env(maxNoProgress: 1)).status
        // holes are only consulted when the beginning is claimed: pages without it just continue
        XCTAssertEqual(s.messagesCaptured, 3)
        XCTAssertEqual(source.calls.count >= 2, true)
    }

    func testTopRewalkPendingWalksOnceMoreFromTheTop() throws {
        self.full()
        self.setState(["phase": "running"])
        self.setMode(.off)
        self.full()
        XCTAssertTrue(self.bool(self.dict(), "topRewalkPending"))
        self.putRange(1...3)
        let source = Source()
        source.pages = [self.page([3, 2, 1], beginning: true), self.page([3, 2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertTrue(s.beginningReached)
        XCTAssertEqual(source.calls, [nil, nil])
        XCTAssertFalse(self.bool(self.dict(), "topRewalkPending"))
        XCTAssertEqual(s.messagesCaptured, 3)
    }

    func testTopRewalkPicksUpMessagesWrittenWhileRecordingWasOff() throws {
        self.full()
        self.putRange(1...3)
        let first = Source()
        first.pages = [self.page([3, 2]), self.page([1], beginning: true)]
        try self.run(first)
        XCTAssertEqual(self.count(), 3)
        self.setMode(.off)
        self.put(4)
        self.put(5)
        self.full()
        XCTAssertEqual(self.status().phase, .running)
        let second = Source()
        second.pages = [self.page([5, 4, 3, 2, 1], beginning: true)]
        let s = try self.run(second).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(self.count(), 5)
        XCTAssertEqual(s.messagesCaptured, 5)
        XCTAssertEqual(second.calls, [nil])
    }

    func testOffThenFullMidWalkResumesFromCursorThenWalksAgainFromTop() throws {
        self.full()
        self.putRange(1...5)
        self.setState(["phase": "running", "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": Int(self.base) + 4, "pagesFetched": 1, "messagesSeen": 2, "messagesCaptured": 2])
        self.setMode(.off)
        self.full()
        XCTAssertTrue(self.bool(self.dict(), "topRewalkPending"))
        let second = Source()
        second.pages = [self.page([3, 2, 1], beginning: true), self.page([5, 4, 3, 2, 1], beginning: true)]
        let s = try self.run(second).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(second.calls, [self.idx(4), nil])
        XCTAssertEqual(self.count(), 5)
    }

    // MARK: - Runner: flood wait

    func testFloodWaitPausesWithUntilAndKeepsCursorThenResumesAfterExpiry() throws {
        self.full()
        self.putRange(1...5)
        let source = Source()
        source.pages = [self.page([5, 4]), .failure(.floodWait(seconds: 60))]
        let r = try self.run(source)
        XCTAssertFalse(r.stopped)
        let s = r.status
        XCTAssertEqual(s.phase, .paused)
        XCTAssertEqual(s.pauseReason, .floodWait)
        XCTAssertEqual(s.pausedUntil, self.clock.now + 60)
        XCTAssertEqual(s.lastError, "FLOOD_WAIT_60")
        XCTAssertEqual(s.oldestMessageId, self.mid(4))
        XCTAssertEqual(s.noProgressCount, 0)
        XCTAssertEqual(self.count(), 2)
        XCTAssertEqual(source.calls, [nil, self.idx(4)])

        // Before expiry: no call, state unchanged.
        let pausedAt = self.clock.now
        self.clock.now = pausedAt + 30
        let early = try self.run(source)
        XCTAssertFalse(early.stopped)
        XCTAssertEqual(early.status, s)
        XCTAssertEqual(source.calls.count, 2)

        // After expiry: resumes from the same cursor.
        self.clock.now = pausedAt + 61
        source.pages = [self.page([3, 2, 1], beginning: true)]
        let done = try self.run(source).status
        XCTAssertEqual(done.phase, .complete)
        XCTAssertNil(done.pauseReason)
        XCTAssertNil(done.pausedUntil)
        XCTAssertEqual(source.calls, [nil, self.idx(4), self.idx(4)])
        XCTAssertEqual(self.count(), 5)
    }

    func testFloodWaitExpiresExactlyAtPausedUntil() throws {
        self.full()
        let source = Source()
        source.pages = [.failure(.floodWait(seconds: 10))]
        let s = try self.run(source).status
        XCTAssertEqual(s.pausedUntil, self.clock.now + 10)
        // pausedUntil > now blocks; pausedUntil == now does not.
        self.clock.now += 9
        try self.run(source)
        XCTAssertEqual(source.calls.count, 1)
        self.clock.now += 1
        source.pages = [self.emptyPage(beginning: true)]
        let done = try self.run(source).status
        XCTAssertEqual(source.calls.count, 2)
        XCTAssertEqual(done.phase, .complete)
    }

    func testFloodWaitOfZeroOrNegativePausesUntilNow() throws {
        self.full()
        let source = Source()
        source.pages = [.failure(.floodWait(seconds: -5))]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .paused)
        XCTAssertEqual(s.pauseReason, .floodWait)
        XCTAssertEqual(s.pausedUntil, self.clock.now)
        source.pages = [self.emptyPage(beginning: true)]
        XCTAssertEqual(try self.run(source).status.phase, .complete)
    }

    func testFloodWaitDoesNotCountAsNoProgress() throws {
        self.full()
        let source = Source()
        for _ in 0..<8 {
            source.pages = [.failure(.floodWait(seconds: 5))]
            let s = try self.run(source, env: self.env(maxNoProgress: 2)).status
            XCTAssertEqual(s.phase, .paused)
            XCTAssertEqual(s.noProgressCount, 0)
            self.clock.now += 6
        }
    }

    func testFloodWaitPauseSurvivesModeToggleAndStillHonorsExpiry() throws {
        self.full()
        let source = Source()
        source.pages = [.failure(.floodWait(seconds: 100))]
        try self.run(source)
        self.setMode(.off)
        self.full()
        let r = try self.run(source)
        XCTAssertEqual(r.status.phase, .paused)
        XCTAssertEqual(r.status.pauseReason, .floodWait)
        XCTAssertEqual(source.calls.count, 1)
    }

    // MARK: - Runner: network and definite errors

    func testNetworkErrorsBackOffThenFailAfterMaxNoProgress() throws {
        self.full()
        let source = Source()
        source.fallback = .failure(.network)
        let env = self.env(maxNoProgress: 3, backoff: { $0 * 10 })
        let first = try self.run(source, env: env).status
        XCTAssertEqual(first.phase, .paused)
        XCTAssertEqual(first.pauseReason, .network)
        XCTAssertEqual(first.pausedUntil, self.clock.now + 10)
        XCTAssertEqual(first.noProgressCount, 1)
        XCTAssertEqual(first.lastError, "network")

        // inside the backoff: no call
        try self.run(source, env: env)
        XCTAssertEqual(source.calls.count, 1)

        self.clock.now += 10
        let second = try self.run(source, env: env).status
        XCTAssertEqual(second.phase, .paused)
        XCTAssertEqual(second.noProgressCount, 2)
        XCTAssertEqual(second.pausedUntil, self.clock.now + 20)

        self.clock.now += 20
        let third = try self.run(source, env: env).status
        XCTAssertEqual(third.phase, .failed)
        XCTAssertEqual(third.noProgressCount, 3)
        XCTAssertEqual(third.lastError, "network")
        XCTAssertNil(third.pauseReason)
        XCTAssertNil(third.pausedUntil)
        XCTAssertEqual(source.calls.count, 3)
    }

    func testNetworkErrorNeverMovesTheCursor() throws {
        self.full()
        self.putRange(1...4)
        let source = Source()
        source.pages = [self.page([4, 3]), .failure(.network)]
        let s = try self.run(source).status
        XCTAssertEqual(s.oldestMessageId, self.mid(3))
        XCTAssertEqual(s.phase, .paused)
        XCTAssertEqual(source.calls, [nil, self.idx(3)])
    }

    func testSuccessfulPageAfterNetworkErrorResetsNoProgress() throws {
        self.full()
        self.putRange(1...3)
        let source = Source()
        source.pages = [.failure(.network)]
        let env = self.env(maxNoProgress: 3)
        let first = try self.run(source, env: env).status
        XCTAssertEqual(first.noProgressCount, 1)
        self.clock.now += 1000
        source.pages = [self.page([3, 2, 1], beginning: true)]
        let done = try self.run(source, env: env).status
        XCTAssertEqual(done.phase, .complete)
        XCTAssertEqual(done.noProgressCount, 0)
        XCTAssertNil(done.lastError)
    }

    func testBackoffFunctionReceivesTheNoProgressCount() throws {
        self.full()
        let source = Source()
        source.fallback = .failure(.network)
        let seen = BackfillContractClock(0)
        let env = self.env(maxNoProgress: 4, backoff: { n in seen.now = n; return 7 })
        let first = try self.run(source, env: env).status
        XCTAssertEqual(seen.now, 1)
        XCTAssertEqual(first.pausedUntil, self.clock.now + 7)
        self.clock.now += 7
        try self.run(source, env: env)
        XCTAssertEqual(seen.now, 2)
    }

    func testDefiniteErrorFailsWithItsTextAndKeepsCursor() throws {
        self.full()
        self.putRange(1...4)
        let source = Source()
        source.pages = [self.page([4, 3]), .failure(.definite("CHANNEL_PRIVATE"))]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .failed)
        XCTAssertEqual(s.lastError, "CHANNEL_PRIVATE")
        XCTAssertEqual(s.oldestMessageId, self.mid(3))
        XCTAssertNil(s.pauseReason)
        let again = try self.run(source)
        XCTAssertEqual(again.status.phase, .failed)
        XCTAssertEqual(source.calls.count, 2)
    }

    // MARK: - Runner: size limit, low space, no eviction

    func testLimitAlreadyReachedPausesWithoutSourceCall() throws {
        self.full { $0.limit = .bytes(100) }
        self.ledgerAdd(.file, 100)
        let source = Source()
        let r = try self.run(source)
        XCTAssertFalse(r.stopped)
        XCTAssertEqual(r.status.phase, .paused)
        XCTAssertEqual(r.status.pauseReason, .limitReached)
        XCTAssertNil(r.status.pausedUntil)
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertEqual(Support.spaceStatus(self.fixture, peerId: self.peer).reason, .sizeLimitReached)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peer)?.ledger.totalBytes, 100)
    }

    func testLimitJustAboveTotalDoesNotPause() throws {
        self.full { $0.limit = .bytes(101) }
        self.ledgerAdd(.file, 100)
        let source = Source()
        source.pages = [self.emptyPage(beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(source.calls.count, 1)
    }

    func testLimitReachedPauseIsNotLeftByTheRunnerUntilLimitRises() throws {
        self.full { $0.limit = .bytes(100) }
        self.ledgerAdd(.file, 100)
        let source = Source()
        try self.run(source)
        try self.run(source)
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertEqual(self.status().pauseReason, .limitReached)
        // Raising the limit through setPolicy clears the pause reason when the walk runs again.
        self.full { $0.limit = .bytes(10_000) }
        XCTAssertEqual(self.status().pauseReason, .limitReached, "setPolicy full->full leaves the state unchanged")
        source.pages = [self.emptyPage(beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertNil(s.pauseReason)
        XCTAssertEqual(Support.spaceStatus(self.fixture, peerId: self.peer), .none)
    }

    func testLimitDoesNotEvictAnything() throws {
        self.full()
        self.putRange(1...3)
        Support.capture(self.fixture, ids: [self.mid(1), self.mid(2), self.mid(3)])
        let before = self.msgs()
        let ledger = Support.state(self.fixture, peerId: self.peer)?.ledger
        self.full { $0.limit = .bytes(1) }
        let source = Source()
        try self.run(source)
        XCTAssertEqual(self.msgs(), before)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peer)?.ledger, ledger)
    }

    func testPageWithAttachmentOverTheLimitPausesCapturesNothingAndKeepsCursor() throws {
        // Text records count in the ledger too (about 700 bytes each), so the limit is far above them.
        self.full { $0.limit = .bytes(8000) }
        let data = Data(repeating: 9, count: 5000)
        self.put(3, media: [Support.makeFile(self.fixture, fileId: 3001, bytes: data)])
        self.put(2, media: [Support.makeFile(self.fixture, fileId: 3002, bytes: data)])
        self.put(1)
        let source = Source()
        source.pages = [self.page([3, 2, 1], beginning: true)]
        let r = try self.run(source)
        XCTAssertFalse(r.stopped)
        XCTAssertEqual(r.status.phase, .paused)
        XCTAssertEqual(r.status.pauseReason, .limitReached)
        XCTAssertNil(r.status.oldestMessageId)
        XCTAssertEqual(self.count(), 0, "nothing of the page is captured, text included")
        XCTAssertEqual(Support.spaceStatus(self.fixture, peerId: self.peer).reason, .sizeLimitReached)

        // Resume with a larger limit: the same page is fetched again from the same cursor.
        self.full { $0.limit = .bytes(1_000_000) }
        source.pages = [self.page([3, 2, 1], beginning: true)]
        let done = try self.run(source).status
        XCTAssertEqual(done.phase, .complete)
        XCTAssertEqual(source.calls, [nil, nil])
        XCTAssertEqual(self.count(), 3)
        Support.waitForAttachments(self.fixture, peerId: self.peer)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peer)?.ledger.bytes(for: .file), 10_000)
    }

    func testAttachmentWithinTheLimitIsSaved() throws {
        // The exact "attachment fills the limit to the byte" boundary cannot be asserted black-box: the message's text
        // record (whose size is not specified) is part of the ledger total too.
        self.full { $0.limit = .bytes(100_000) }
        self.put(1, media: [Support.makeFile(self.fixture, fileId: 3010, bytes: Data(repeating: 1, count: 100))])
        let source = Source()
        source.pages = [self.page([1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        Support.waitForAttachments(self.fixture, peerId: self.peer)
        XCTAssertEqual(self.msgs().first?.attachments.first?.status, .saved)
    }

    func testPinnedOverrideAttachmentDoesNotPauseOnSizeLimit() throws {
        self.full { $0.limit = .bytes(10); $0.pinnedOverride = true }
        self.put(1, media: [Support.makeFile(self.fixture, fileId: 3011, bytes: Data(repeating: 1, count: 100))], tags: [.pinned])
        let source = Source()
        source.pages = [self.page([1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(self.count(), 1)
    }

    func testLowSpacePausesBeforeAnySourceCall() throws {
        self.full()
        Support.setSpaceReserve(100)
        Support.overrideFreeSpace(10)
        let source = Source()
        let r = try self.run(source)
        XCTAssertFalse(r.stopped)
        XCTAssertEqual(r.status.phase, .paused)
        XCTAssertEqual(r.status.pauseReason, .lowSpace)
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertEqual(Support.spaceStatus(self.fixture, peerId: self.peer).reason, .lowDeviceSpace)
    }

    func testLowSpacePauseResumesOnNextRunOnceSpaceIsBack() throws {
        self.full()
        Support.setSpaceReserve(100)
        Support.overrideFreeSpace(10)
        let source = Source()
        try self.run(source)
        Support.overrideFreeSpace(1_000_000)
        source.pages = [self.emptyPage(beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertNil(s.pauseReason)
    }

    func testFreeSpaceEqualToReserveDoesNotPause() throws {
        self.full()
        Support.setSpaceReserve(100)
        Support.overrideFreeSpace(100)
        let source = Source()
        source.pages = [self.emptyPage(beginning: true)]
        XCTAssertEqual(try self.run(source).status.phase, .complete)
    }

    func testUnknownFreeSpaceDoesNotPause() throws {
        self.full()
        Support.setSpaceReserve(100)
        SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = { _ in nil }
        let source = Source()
        source.pages = [self.emptyPage(beginning: true)]
        XCTAssertEqual(try self.run(source).status.phase, .complete)
    }

    func testLowSpacePauseDeletesNothing() throws {
        self.full()
        self.putRange(1...2)
        Support.capture(self.fixture, ids: [self.mid(1), self.mid(2)])
        Support.setSpaceReserve(100)
        Support.overrideFreeSpace(10)
        try self.run(Source())
        XCTAssertEqual(self.count(), 2)
    }

    func testPlannedDownloadThatDoesNotFitPausesAndCapturesNothing() throws {
        self.full()
        Support.setSpaceReserve(100)
        Support.overrideFreeSpace(1500)
        let file = Support.makeFile(self.fixture, fileId: 3020, bytes: nil, declaredSize: 1000)
        self.put(2, media: [file])
        self.put(1)
        let source = Source()
        source.onDownload = { _ in true }
        source.pages = [self.page([2, 1], beginning: true)]
        let r = try self.run(source)
        XCTAssertEqual(r.status.phase, .paused)
        XCTAssertEqual(r.status.pauseReason, .lowSpace)
        XCTAssertNil(r.status.oldestMessageId)
        XCTAssertEqual(self.count(), 0)
        XCTAssertTrue(source.downloads.isEmpty)
        XCTAssertEqual(Support.spaceStatus(self.fixture, peerId: self.peer).reason, .lowDeviceSpace)
    }

    func testPlannedDownloadThatFitsExactlyIsDownloadedAndSaved() throws {
        self.full()
        Support.setSpaceReserve(100)
        Support.overrideFreeSpace(2100)
        let file = Support.makeFile(self.fixture, fileId: 3021, bytes: nil, declaredSize: 1000)
        let resource = file.resource
        self.put(1, media: [file])
        let source = Source()
        let payload = Data(repeating: 4, count: 1000)
        source.onDownload = { [weak self] res in
            guard let self else { return false }
            self.fixture.postbox.mediaBox.storeResourceData(res.id, data: payload, synchronous: true)
            return true
        }
        source.pages = [self.page([1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(source.downloads, [resource.id.stringRepresentation])
        Support.waitForAttachments(self.fixture, peerId: self.peer)
        let attachment = self.msgs().first?.attachments.first
        XCTAssertEqual(attachment?.status, .saved)
        XCTAssertEqual(attachment?.byteSize, 1000)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peer)?.ledger.bytes(for: .file), 1000)
    }

    func testAlreadyCachedAttachmentIsNotDownloaded() throws {
        self.full()
        self.put(1, media: [Support.makeFile(self.fixture, fileId: 3022, bytes: Data(repeating: 2, count: 50))])
        let source = Source()
        source.onDownload = { _ in true }
        source.pages = [self.page([1], beginning: true)]
        try self.run(source)
        XCTAssertTrue(source.downloads.isEmpty)
        Support.waitForAttachments(self.fixture, peerId: self.peer)
        XCTAssertEqual(self.msgs().first?.attachments.first?.status, .saved)
    }

    func testKindDisabledAttachmentIsNotDownloadedAndTextIsKept() throws {
        self.full { $0.saveFiles = false }
        self.put(1, media: [Support.makeFile(self.fixture, fileId: 3023, bytes: nil, declaredSize: 500)])
        let source = Source()
        source.onDownload = { _ in true }
        source.pages = [self.page([1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertTrue(source.downloads.isEmpty)
        let message = self.msgs().first
        XCTAssertEqual(message?.text, "text 1")
        XCTAssertEqual(message?.attachments.first?.status, .skippedKindDisabled)
        XCTAssertEqual(message?.hasIncompleteAttachments, false)
    }

    func testDateSkippedAttachmentIsNotDownloaded() throws {
        self.full { $0.limit = .fromDate(self.base + 1000) }
        self.put(1, ts: self.base + 10, media: [Support.makeFile(self.fixture, fileId: 3024, bytes: nil, declaredSize: 500)])
        let source = Source()
        source.onDownload = { _ in true }
        source.pages = [self.page([1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertTrue(source.downloads.isEmpty)
        XCTAssertEqual(self.count(), 0)
    }

    func testFailedDownloadMakesTheAttachmentUnavailableAndWalkContinues() throws {
        self.full()
        self.put(2)
        self.put(1, media: [Support.makeFile(self.fixture, fileId: 3025, bytes: nil, declaredSize: 500)])
        let source = Source()
        source.onDownload = { _ in false }
        source.pages = [self.page([2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(source.downloads.count, 1)
        Support.waitForAttachments(self.fixture, peerId: self.peer)
        let message = self.msgs().first { $0.id.id == 1 }
        XCTAssertEqual(message?.attachments.first?.status, .unavailable)
        XCTAssertEqual(message?.hasIncompleteAttachments, true)
        XCTAssertEqual(message?.text, "text 1")
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peer)?.ledger.bytes(for: .file), 0)
    }

    func testPhotoAttachmentIsDownloadedAndSaved() throws {
        self.full()
        let image = Support.makeImage(self.fixture, imageId: 3026, bytes: nil)
        self.put(1, media: [image])
        let source = Source()
        let payload = Data(repeating: 6, count: 64)
        source.onDownload = { [weak self] res in
            self?.fixture.postbox.mediaBox.storeResourceData(res.id, data: payload, synchronous: true)
            return true
        }
        source.pages = [self.page([1], beginning: true)]
        try self.run(source)
        XCTAssertEqual(source.downloads.count, 1)
        Support.waitForAttachments(self.fixture, peerId: self.peer)
        XCTAssertEqual(self.msgs().first?.attachments.first?.status, .saved)
        XCTAssertEqual(Support.state(self.fixture, peerId: self.peer)?.ledger.bytes(for: .photo), 64)
    }

    // MARK: - Runner: C1 rules still apply

    func testDateLimitDoesNotStopTheWalkAndOldTextIsNotSaved() throws {
        self.full { $0.limit = .fromDate(self.base + 3) }
        self.putRange(1...5)
        let source = Source()
        source.pages = [self.page([5, 4, 3]), self.page([2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [3, 4, 5])
        XCTAssertEqual(s.messagesSeen, 5)
        XCTAssertEqual(s.messagesCaptured, 3)
        XCTAssertEqual(s.oldestMessageId, self.mid(1))
        XCTAssertEqual(source.calls, [nil, self.idx(3)])
    }

    func testPinnedOverrideSavesAnOldPinnedMessageDuringTheWalk() throws {
        self.full { $0.limit = .fromDate(self.base + 100); $0.pinnedOverride = true }
        self.put(1, ts: self.base + 1, tags: [.pinned])
        self.put(2, ts: self.base + 2)
        self.put(3, ts: self.base + 200)
        let source = Source()
        source.pages = [self.page([3, 2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [1, 3])
    }

    func testProtectedMessagesAreSkippedByTheWalk() throws {
        self.full()
        Support.store(self.fixture, peerId: self.peer, id: 1, timestamp: self.base + 1, authorId: self.peer, text: "secret", flags: [.CopyProtected])
        self.put(2)
        let source = Source()
        source.pages = [self.page([2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [2])
    }

    func testBackfillUsesOnlyCollectionMinusThreeAndNotMinusOne() throws {
        self.full()
        self.putRange(1...3)
        let source = Source()
        source.pages = [self.page([3, 2, 1], beginning: true)]
        try self.run(source)
        XCTAssertTrue(self.entryKeys(collection: -1).isEmpty)
        XCTAssertTrue(self.entryKeys(collection: -3).contains("shadow.copy.v1.backfill.\(self.peer.toInt64())"))
    }

    func testWalkOfOnePeerDoesNotTouchAnother() throws {
        self.full()
        self.full(peer: self.otherPeer)
        self.putRange(1...2)
        self.putRange(1...2, peer: self.otherPeer)
        let source = Source()
        source.pages = [self.page([2, 1], beginning: true)]
        try self.run(source)
        XCTAssertEqual(self.count(), 2)
        XCTAssertEqual(self.count(self.otherPeer), 0)
        XCTAssertNil(self.storedDict(self.otherPeer))
    }

    // MARK: - Runner: mode change mid-walk, restart

    func testModeSwitchedToOffMidWalkStopsAndKeepsEverything() throws {
        self.full()
        self.putRange(4...5)
        self.put(3, media: [Support.makeFile(self.fixture, fileId: 3030, bytes: nil, declaredSize: 100)])
        let source = Source()
        source.onDownload = { [weak self] _ in
            self?.setMode(.off)
            return true
        }
        source.pages = [self.page([5, 4]), self.page([3], beginning: false)]
        let r = try self.run(source)
        XCTAssertTrue(r.stopped)
        XCTAssertEqual(source.downloads.count, 1)
        // The first page stays captured, the second page is not captured.
        XCTAssertEqual(self.msgs().map { $0.id.id }, [4, 5])
        let s = self.status()
        XCTAssertEqual(s.phase, .running)
        XCTAssertEqual(s.oldestMessageId, self.mid(4))
        XCTAssertEqual(s.pagesFetched, 1)
        XCTAssertEqual(self.policyOf().mode, .off)
    }

    func testStoppedWalkResumesFromItsCursorAndThenWalksOnceFromTheTop() throws {
        self.full()
        self.putRange(1...5)
        self.setState(["phase": "running", "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": Int(self.base) + 4])
        self.setMode(.off)
        self.full()
        let source = Source()
        source.pages = [self.page([3, 2, 1], beginning: true), self.page([5, 4, 3, 2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(source.calls, [self.idx(4), nil])
        XCTAssertEqual(self.count(), 5)
    }

    func testRestartDoesNothingWhenModeIsNotFull() {
        self.setMode(.off)
        self.restart()
        XCTAssertNil(self.storedDict())
        self.setState(["phase": "failed", "lastError": "x"])
        self.restart()
        XCTAssertEqual(self.status().phase, .failed)
        XCTAssertEqual(self.status().lastError, "x")
    }

    func testRestartRunningStaysUnchanged() {
        self.full()
        self.setState(["phase": "running", "cursorNamespace": 0, "cursorId": 4, "cursorTimestamp": 9, "pagesFetched": 3, "noProgressCount": 2, "lastError": "network"])
        let before = self.status()
        self.restart()
        XCTAssertEqual(self.status(), before)
    }

    func testRestartCompleteRewalksFromTheTop() {
        self.full()
        self.setState(["phase": "complete", "beginningReached": true, "cursorNamespace": 0, "cursorId": 1, "cursorTimestamp": 3, "pagesFetched": 6, "noProgressCount": 2, "rewalks": 2, "lastError": "old"])
        self.restart()
        let s = self.status()
        XCTAssertEqual(s.phase, .running)
        XCTAssertNil(s.oldestMessageId)
        XCTAssertFalse(s.beginningReached)
        XCTAssertEqual(s.noProgressCount, 0)
        XCTAssertNil(s.lastError)
        XCTAssertEqual(s.pagesFetched, 6)
        XCTAssertEqual(self.int(self.dict(), "rewalks") ?? 0, 0)
    }

    func testRestartFailedPausedIdleResumeKeepingTheCursor() {
        self.full()
        for json in [["phase": "failed", "lastError": "noProgress", "noProgressCount": 5, "rewalks": 2], ["phase": "paused", "pauseReason": "lowSpace"], ["phase": "paused", "pauseReason": "floodWait", "pausedUntil": 99_999_999], ["phase": "idle"]] as [[String: Any]] {
            var state = json
            state["cursorNamespace"] = 0
            state["cursorId"] = 4
            state["cursorTimestamp"] = 9
            self.setState(state)
            self.restart()
            let s = self.status()
            XCTAssertEqual(s.phase, .running, "\(json)")
            XCTAssertEqual(s.oldestMessageId, self.mid(4), "\(json)")
            XCTAssertEqual(s.noProgressCount, 0)
            XCTAssertNil(s.lastError)
            XCTAssertNil(s.pauseReason)
            XCTAssertNil(s.pausedUntil)
            XCTAssertEqual(self.int(self.dict(), "rewalks") ?? 0, 0)
        }
    }

    func testRestartBumpsTheKickKey() {
        self.full()
        self.restart()
        XCTAssertTrue(self.entryKeys(collection: -3).contains("shadow.copy.v1.backfill.kick"))
    }

    func testRestartAfterFailureContinuesFromTheSavedCursor() throws {
        self.full()
        self.putRange(1...5)
        let source = Source()
        source.pages = [self.page([5, 4]), .failure(.definite("BOOM"))]
        XCTAssertEqual(try self.run(source).status.phase, .failed)
        self.restart()
        source.pages = [self.page([3, 2, 1], beginning: true)]
        let s = try self.run(source).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(source.calls, [nil, self.idx(4), self.idx(4)])
        XCTAssertEqual(self.count(), 5)
    }

    func testRestartAfterCompleteWalksAgainAndPicksUpNewMessages() throws {
        self.full()
        self.putRange(1...2)
        let first = Source()
        first.pages = [self.page([2, 1], beginning: true)]
        try self.run(first)
        self.put(3)
        self.restart()
        let second = Source()
        second.pages = [self.page([3, 2, 1], beginning: true)]
        let s = try self.run(second).status
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(second.calls, [nil])
        XCTAssertEqual(self.count(), 3)
        XCTAssertEqual(s.messagesCaptured, 3)
    }

    func testRestartedProcessResumesARunningWalkFromTheSavedCursor() throws {
        // "Restart" of the app: the persisted state is all there is.
        self.full()
        self.putRange(1...6)
        let first = Source()
        first.pages = [self.page([6, 5])]
        first.fallback = .failure(.floodWait(seconds: 5))
        try self.run(first)
        XCTAssertEqual(self.status().oldestMessageId, self.mid(5))
        self.clock.now += 100
        let second = Source()
        second.pages = [self.page([4, 3, 2, 1], beginning: true)]
        let s = try self.run(second).status
        XCTAssertEqual(second.calls, [self.idx(5)])
        XCTAssertEqual(s.phase, .complete)
        XCTAssertEqual(self.count(), 6)
    }

    // MARK: - Source delivery shapes (contract section 4 sample fake delivers synchronously via `.single`)

    private func runWithShortTimeout(_ source: Source) -> RunResult? {
        let signal = softgramChatLocalCopyRunBackfill(postbox: self.fixture.postbox, peerId: self.peer, source: source, environment: self.env())
        let done = DispatchSemaphore(value: 0)
        let box = BackfillContractClock(0)
        var captured: RunResult?
        let lock = NSLock()
        let disposable = signal.start(next: { outcome in
            lock.lock()
            switch outcome {
            case let .finished(status): captured = RunResult(stopped: false, status: status)
            case let .stopped(status): captured = RunResult(stopped: true, status: status)
            }
            lock.unlock()
            box.now = 1
            done.signal()
        })
        let _ = done.wait(timeout: .now() + 15)
        disposable.dispose()
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    func testSynchronouslyDeliveredFetchResultIsProcessed() {
        self.full()
        self.putRange(1...2)
        let source = Source()
        source.asyncFetchDelivery = false
        source.pages = [self.page([2, 1], beginning: true)]
        let r = self.runWithShortTimeout(source)
        XCTAssertNotNil(r, "the run must finish when the source delivers its page synchronously (`.single(page)`)")
        XCTAssertEqual(r?.status.phase, .complete)
        XCTAssertEqual(self.count(), 2)
    }

    func testSynchronouslyDeliveredFetchErrorIsProcessed() {
        self.full()
        let source = Source()
        source.asyncFetchDelivery = false
        source.pages = [.failure(.definite("X"))]
        let r = self.runWithShortTimeout(source)
        XCTAssertNotNil(r)
        XCTAssertEqual(r?.status.phase, .failed)
    }

    func testSynchronouslyDeliveredDownloadResultIsProcessed() {
        self.full()
        self.put(1, media: [Support.makeFile(self.fixture, fileId: 3040, bytes: nil, declaredSize: 10)])
        let source = Source()
        source.asyncFetchDelivery = true
        source.asyncDownloadDelivery = false
        source.onDownload = { _ in false }
        source.pages = [self.page([1], beginning: true)]
        let r = self.runWithShortTimeout(source)
        XCTAssertNotNil(r, "the run must finish when the source reports a download synchronously")
        XCTAssertEqual(r?.status.phase, .complete)
    }

    // MARK: - Status signal

    func testStatusSignalEmitsInitialIdleAndLiveUpdatesWithoutDuplicates() throws {
        self.full()
        let recorder = self.fixture.observe(_internal_chatLocalCopyBackfillStatus(postbox: self.fixture.postbox, peerId: self.peer))
        recorder.wait(until: { $0.contains { $0.phase == .idle } })
        self.setState(["phase": "running"])
        recorder.wait(until: { $0.contains { $0.phase == .running } })
        self.putRange(1...2)
        let source = Source()
        source.pages = [self.page([2, 1], beginning: true)]
        try self.run(source)
        recorder.wait(until: { $0.contains { $0.phase == .complete } })
        let values = recorder.values
        for i in 1..<values.count {
            XCTAssertNotEqual(values[i], values[i - 1], "distinctUntilChanged")
        }
        XCTAssertEqual(values.last?.messagesCaptured, 2)
    }

    func testStatusSignalReflectsRestart() {
        self.full()
        self.setState(["phase": "failed", "lastError": "x"])
        let recorder = self.fixture.observe(_internal_chatLocalCopyBackfillStatus(postbox: self.fixture.postbox, peerId: self.peer))
        recorder.wait(until: { $0.last?.phase == .failed })
        self.restart()
        recorder.wait(until: { $0.last?.phase == .running })
    }

    // MARK: - Manager

    func testManagerResumesARunningStateOnLaunch() {
        self.full()
        self.putRange(1...3)
        self.setState(["phase": "running"])
        let source = Source()
        source.pages = [self.page([3, 2, 1], beginning: true)]
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20) { self.status().phase == .complete }
        XCTAssertEqual(self.count(), 3)
    }

    func testManagerStartsAnIdleFullPeerOnLaunch() {
        self.full()
        self.putRange(1...2)
        let source = Source()
        source.pages = [self.page([2, 1], beginning: true)]
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20) { self.status().phase == .complete }
        XCTAssertEqual(self.count(), 2)
    }

    func testManagerDoesNotRestartCompleteOrFailedPeers() {
        self.full()
        self.full(peer: self.otherPeer)
        self.setState(["phase": "complete", "beginningReached": true], peer: self.peer)
        self.setState(["phase": "failed", "lastError": "x"], peer: self.otherPeer)
        let source = Source()
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertEqual(self.status().phase, .complete)
        XCTAssertEqual(self.status(self.otherPeer).phase, .failed)
    }

    func testManagerIgnoresPeersThatAreNotFull() {
        self.setMode(.off)
        self.setMode(.off, peer: self.otherPeer)
        self.setState(["phase": "running"], peer: self.otherPeer)
        let source = Source()
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(source.calls.isEmpty)
    }

    func testManagerDoesNotStartAFloodWaitPauseBeforeItExpires() {
        self.full()
        let until = self.clock.now + 3600
        self.setState(["phase": "paused", "pauseReason": "floodWait", "pausedUntil": Int(until)])
        let source = Source()
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertEqual(self.status().phase, .paused)
    }

    func testManagerStartsAnExpiredFloodWaitAndNetworkPause() {
        self.full()
        self.full(peer: self.otherPeer)
        let past = Int(self.clock.now) - 10
        self.setState(["phase": "paused", "pauseReason": "floodWait", "pausedUntil": past], peer: self.peer)
        self.setState(["phase": "paused", "pauseReason": "network", "pausedUntil": past], peer: self.otherPeer)
        self.putRange(1...2)
        self.putRange(1...2, peer: self.otherPeer)
        let source = Source()
        source.fallback = .success(Page(messageIds: [], beginningReached: true))
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20) { self.status().phase == .complete && self.status(self.otherPeer).phase == .complete }
    }

    func testManagerWakesAFloodWaitPauseWhenItsTimerFires() {
        self.full()
        let until = self.clock.now + 2
        self.setState(["phase": "paused", "pauseReason": "floodWait", "pausedUntil": Int(until)])
        let source = Source()
        source.pages = [self.emptyPage(beginning: true)]
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(source.calls.isEmpty)
        self.clock.now = until
        self.fixture.eventually(timeout: 20) { self.status().phase == .complete }
    }

    func testManagerStartsAWalkWhenPolicyBecomesFullAfterLaunch() {
        self.putRange(1...2)
        let source = Source()
        source.pages = [self.page([2, 1], beginning: true)]
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(source.calls.isEmpty)
        self.full()
        self.fixture.eventually(timeout: 20) { self.status().phase == .complete }
        XCTAssertEqual(self.count(), 2)
    }

    func testManagerLeavesLowSpacePauseAloneUntilAPolicyWrite() {
        self.full()
        self.putRange(1...2)
        Support.setSpaceReserve(100)
        Support.overrideFreeSpace(10)
        let source = Source()
        source.pages = [self.page([2, 1], beginning: true)]
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20) { self.status().pauseReason == .lowSpace }
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(source.calls.isEmpty, "a finished lowSpace runner must not spin")
        XCTAssertEqual(self.status().phase, .paused)
        // Space comes back; any policy write is an external trigger.
        Support.overrideFreeSpace(1_000_000)
        self.full()
        self.fixture.eventually(timeout: 20) { self.status().phase == .complete }
    }

    func testManagerLeavesLimitReachedPauseAloneUntilTheLimitIsRaised() {
        self.full { $0.limit = .bytes(100) }
        self.ledgerAdd(.file, 100)
        let source = Source()
        source.pages = [self.emptyPage(beginning: true)]
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20) { self.status().pauseReason == .limitReached }
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(source.calls.isEmpty)
        self.full { $0.limit = .bytes(100_000) }
        self.fixture.eventually(timeout: 20) { self.status().phase == .complete }
    }

    func testManagerRestartWakesACompletePeer() {
        self.full()
        self.putRange(1...2)
        self.setState(["phase": "complete", "beginningReached": true])
        let source = Source()
        source.pages = [self.page([2, 1], beginning: true)]
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(source.calls.isEmpty)
        self.restart()
        self.fixture.eventually(timeout: 20) { source.calls.count == 1 }
        self.fixture.eventually(timeout: 20) { self.status().phase == .complete && self.count() == 2 }
    }

    func testManagerCancelsARunnerWhenModeBecomesOff() {
        self.full()
        let source = Source()
        source.blockForever = true
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20) { source.startedFetches == 1 }
        self.setMode(.off)
        self.fixture.eventually(timeout: 20) { source.cancelledFetches == 1 }
        XCTAssertEqual(self.status().phase, .running, "the persisted state stays for a later resume")
    }

    func testDisposingTheManagerCancelsRunners() {
        self.full()
        let source = Source()
        source.blockForever = true
        let disposable = self.startManager(source)
        self.fixture.eventually(timeout: 20) { source.startedFetches == 1 }
        disposable.dispose()
        self.fixture.eventually(timeout: 20) { source.cancelledFetches == 1 }
    }

    func testManagerRunsAtMostOneRunnerPerPeerAndPeersInParallel() {
        self.full()
        self.full(peer: self.otherPeer)
        let source = Source()
        source.blockForever = true
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20) { source.startedFetches == 2 }
        // Triggers while runners are busy must not start duplicates.
        self.full()
        self.restart()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(source.startedFetches, 2)
    }

    func testManagerCompletesSecretChatWithoutSourceCall() {
        self.full(peer: self.secretPeer)
        let source = Source()
        let disposable = self.startManager(source)
        defer { disposable.dispose() }
        self.fixture.eventually(timeout: 20) { self.status(self.secretPeer).phase == .complete }
        XCTAssertTrue(source.calls.isEmpty)
        XCTAssertTrue(self.status(self.secretPeer).beginningReached)
    }
}
