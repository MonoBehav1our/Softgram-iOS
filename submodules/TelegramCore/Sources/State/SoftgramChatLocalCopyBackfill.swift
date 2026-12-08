import Foundation
import Postbox
import SwiftSignalKit

// Step C2: full-history backfill of a peer's local copy (mode `full`). See docs/contracts/step-c2-chat-local-copy-backfill.md.
//
// A resumable per-peer state machine persisted in item-cache collection -3 under `shadow.copy.v1.backfill.<peer>`.
// It walks the peer's history from the newest message down to the beginning of the chat, one page at a time; every
// message of a page goes through the C1 capture path (`SoftgramChatLocalCopyCapture.capture`), which applies the
// policy (message decision, date limit, pinned override, protected content, attachment decisions). Attachments the
// policy would save are downloaded into the media cache before the page is captured, so C1 can copy them.
//
// Nothing here deletes a record, an attachment or a ledger entry. Switching modes never deletes data.
// The history comes from an injectable source (`SoftgramChatLocalCopyBackfillSource`); production reads Postbox and
// fills Postbox holes with the existing history-fill machinery.

public struct SoftgramChatLocalCopyBackfillStatus: Equatable {
    public enum Phase: String, Equatable {
        /// Never started (a converted legacy append-only copy is also idle: the manager starts it at launch).
        case idle
        case running
        case paused
        /// The beginning of the chat was proven reached and no history hole remains.
        case complete
        /// Gave up after bounded retries or a definite error. Restart via `restartChatLocalCopyBackfill`.
        case failed
    }

    public enum PauseReason: String, Equatable {
        case floodWait
        case lowSpace
        case limitReached
        case network
    }

    public let phase: Phase
    public let pauseReason: PauseReason?
    /// Unix time after which a `floodWait`/`network` pause resumes by itself.
    public let pausedUntil: Int32?
    public let beginningReached: Bool
    /// The oldest message the walk has reached (its cursor); nil before the first page.
    public let oldestMessageId: MessageId?
    public let oldestTimestamp: Int32?
    public let pagesFetched: Int64
    public let messagesSeen: Int64
    public let messagesCaptured: Int64
    public let noProgressCount: Int32
    public let lastError: String?

    public var isComplete: Bool {
        return self.phase == .complete
    }
}

/// Persisted state. Flat keyed fields only (Postbox's `CodableEntry` traps on dictionary-valued fields); enums are
/// stored as raw strings; every field is optional on read.
struct SoftgramChatLocalCopyBackfillState: Codable, Equatable {
    static let currentVersion: Int32 = 1

    var version: Int32
    var phase: String
    var cursorNamespace: Int32?
    var cursorId: Int32?
    var cursorTimestamp: Int32?
    var beginningReached: Bool
    var noProgressCount: Int32
    var rewalks: Int32
    var topRewalkPending: Bool
    var pausedUntil: Int32?
    var pauseReason: String?
    var pagesFetched: Int64
    var messagesSeen: Int64
    var messagesCaptured: Int64
    var startedAt: Int32?
    var updatedAt: Int32?
    var lastError: String?

    init() {
        self.version = SoftgramChatLocalCopyBackfillState.currentVersion
        self.phase = SoftgramChatLocalCopyBackfillStatus.Phase.idle.rawValue
        self.cursorNamespace = nil
        self.cursorId = nil
        self.cursorTimestamp = nil
        self.beginningReached = false
        self.noProgressCount = 0
        self.rewalks = 0
        self.topRewalkPending = false
        self.pausedUntil = nil
        self.pauseReason = nil
        self.pagesFetched = 0
        self.messagesSeen = 0
        self.messagesCaptured = 0
        self.startedAt = nil
        self.updatedAt = nil
        self.lastError = nil
    }

    private enum CodingKeys: String, CodingKey {
        case version, phase, cursorNamespace, cursorId, cursorTimestamp, beginningReached, noProgressCount, rewalks, topRewalkPending, pausedUntil, pauseReason, pagesFetched, messagesSeen, messagesCaptured, startedAt, updatedAt, lastError
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let base = SoftgramChatLocalCopyBackfillState()
        self.version = try container.decodeIfPresent(Int32.self, forKey: .version) ?? base.version
        self.phase = try container.decodeIfPresent(String.self, forKey: .phase) ?? base.phase
        self.cursorNamespace = try container.decodeIfPresent(Int32.self, forKey: .cursorNamespace)
        self.cursorId = try container.decodeIfPresent(Int32.self, forKey: .cursorId)
        self.cursorTimestamp = try container.decodeIfPresent(Int32.self, forKey: .cursorTimestamp)
        self.beginningReached = try container.decodeIfPresent(Bool.self, forKey: .beginningReached) ?? false
        self.noProgressCount = try container.decodeIfPresent(Int32.self, forKey: .noProgressCount) ?? 0
        self.rewalks = try container.decodeIfPresent(Int32.self, forKey: .rewalks) ?? 0
        self.topRewalkPending = try container.decodeIfPresent(Bool.self, forKey: .topRewalkPending) ?? false
        self.pausedUntil = try container.decodeIfPresent(Int32.self, forKey: .pausedUntil)
        self.pauseReason = try container.decodeIfPresent(String.self, forKey: .pauseReason)
        self.pagesFetched = try container.decodeIfPresent(Int64.self, forKey: .pagesFetched) ?? 0
        self.messagesSeen = try container.decodeIfPresent(Int64.self, forKey: .messagesSeen) ?? 0
        self.messagesCaptured = try container.decodeIfPresent(Int64.self, forKey: .messagesCaptured) ?? 0
        self.startedAt = try container.decodeIfPresent(Int32.self, forKey: .startedAt)
        self.updatedAt = try container.decodeIfPresent(Int32.self, forKey: .updatedAt)
        self.lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
    }

    var phaseValue: SoftgramChatLocalCopyBackfillStatus.Phase {
        // An unknown phase (newer build) reads as paused: it is resumed on the next external trigger, never lost.
        return SoftgramChatLocalCopyBackfillStatus.Phase(rawValue: self.phase) ?? .paused
    }

    var pauseReasonValue: SoftgramChatLocalCopyBackfillStatus.PauseReason? {
        return self.pauseReason.flatMap(SoftgramChatLocalCopyBackfillStatus.PauseReason.init(rawValue:))
    }

    func cursor(peerId: PeerId) -> MessageIndex? {
        guard let namespace = self.cursorNamespace, let id = self.cursorId, let timestamp = self.cursorTimestamp else {
            return nil
        }
        return MessageIndex(id: MessageId(peerId: peerId, namespace: namespace, id: id), timestamp: timestamp)
    }

    mutating func setCursor(_ index: MessageIndex?) {
        self.cursorNamespace = index?.id.namespace
        self.cursorId = index?.id.id
        self.cursorTimestamp = index?.timestamp
    }

    mutating func setPhase(_ phase: SoftgramChatLocalCopyBackfillStatus.Phase) {
        self.phase = phase.rawValue
        if phase != .paused {
            self.pauseReason = nil
            self.pausedUntil = nil
        }
    }

    mutating func pause(_ reason: SoftgramChatLocalCopyBackfillStatus.PauseReason, until: Int32?) {
        self.phase = SoftgramChatLocalCopyBackfillStatus.Phase.paused.rawValue
        self.pauseReason = reason.rawValue
        self.pausedUntil = until
    }

    func status(peerId: PeerId) -> SoftgramChatLocalCopyBackfillStatus {
        let cursor = self.cursor(peerId: peerId)
        return SoftgramChatLocalCopyBackfillStatus(phase: self.phaseValue, pauseReason: self.phaseValue == .paused ? self.pauseReasonValue : nil, pausedUntil: self.phaseValue == .paused ? self.pausedUntil : nil, beginningReached: self.beginningReached, oldestMessageId: cursor?.id, oldestTimestamp: cursor?.timestamp, pagesFetched: self.pagesFetched, messagesSeen: self.messagesSeen, messagesCaptured: self.messagesCaptured, noProgressCount: self.noProgressCount, lastError: self.lastError)
    }
}

private struct SoftgramChatLocalCopyBackfillKick: Codable {
    var generation: Int64
}

enum SoftgramChatLocalCopyBackfillStore {
    static func stateKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: SoftgramChatLocalCopyStore.collectionId, key: ValueBoxKey("shadow.copy.v1.backfill.\(peerId.toInt64())"))
    }

    static let kickKey = ItemCacheEntryId(collectionId: SoftgramChatLocalCopyStore.collectionId, key: ValueBoxKey("shadow.copy.v1.backfill.kick"))

    /// Absent or undecodable state reads as a fresh idle one.
    static func state(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyBackfillState {
        return self.storedState(transaction: transaction, peerId: peerId) ?? SoftgramChatLocalCopyBackfillState()
    }

    static func storedState(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyBackfillState? {
        return transaction.retrieveItemCacheEntry(id: stateKey(peerId))?.get(SoftgramChatLocalCopyBackfillState.self)
    }

    static func setState(transaction: Transaction, peerId: PeerId, state: SoftgramChatLocalCopyBackfillState) {
        var state = state
        state.version = SoftgramChatLocalCopyBackfillState.currentVersion
        if let entry = CodableEntry(state) {
            transaction.putItemCacheEntry(id: stateKey(peerId), entry: entry)
        }
    }

    static func status(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyBackfillStatus {
        return self.state(transaction: transaction, peerId: peerId).status(peerId: peerId)
    }

    /// Wakes the manager (it observes this key and the catalog).
    static func kick(transaction: Transaction) {
        let current = transaction.retrieveItemCacheEntry(id: kickKey)?.get(SoftgramChatLocalCopyBackfillKick.self)?.generation ?? 0
        if let entry = CodableEntry(SoftgramChatLocalCopyBackfillKick(generation: current &+ 1)) {
            transaction.putItemCacheEntry(id: kickKey, entry: entry)
        }
    }

    /// Called by `SoftgramChatLocalCopyStore.setPolicy` in the same transaction, with the mode before and after the write.
    /// Never deletes a record, attachment or ledger entry; only rewrites the backfill state.
    static func policyChanged(transaction: Transaction, peerId: PeerId, from previous: SoftgramChatLocalCopyMode, to current: SoftgramChatLocalCopyMode) {
        let stored = self.storedState(transaction: transaction, peerId: peerId)
        switch current {
        case .off:
            // The running walk stops (the manager and runner check the mode); its state is kept for a later resume.
            break
        case .full:
            switch previous {
            case .full:
                break
            case .off:
                guard var state = stored else { break }
                switch state.phaseValue {
                case .idle:
                    break
                case .complete, .failed:
                    // Messages written while recording was off are found by walking again from the top (idempotent).
                    state.setPhase(.running)
                    state.setCursor(nil)
                    state.beginningReached = false
                    state.noProgressCount = 0
                    state.rewalks = 0
                    state.topRewalkPending = false
                    state.lastError = nil
                    self.setState(transaction: transaction, peerId: peerId, state: state)
                case .running, .paused:
                    // Resume from the persisted cursor; afterwards walk once more from the top to pick up what arrived
                    // while recording was off.
                    state.topRewalkPending = true
                    self.setState(transaction: transaction, peerId: peerId, state: state)
                }
            }
        }
    }

    /// Explicit restart (engine accessor): any non-running phase becomes running. A failed or paused walk resumes from
    /// its cursor with its retry counter reset; a complete one walks again from the top. Only while the mode is full.
    static func restart(transaction: Transaction, peerId: PeerId) {
        guard SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId).mode == .full else { return }
        var state = self.state(transaction: transaction, peerId: peerId)
        switch state.phaseValue {
        case .running:
            break
        case .complete:
            state.setPhase(.running)
            state.setCursor(nil)
            state.beginningReached = false
            state.rewalks = 0
            state.noProgressCount = 0
            state.lastError = nil
        case .idle, .paused, .failed:
            state.setPhase(.running)
            state.noProgressCount = 0
            state.rewalks = 0
            state.lastError = nil
        }
        self.setState(transaction: transaction, peerId: peerId, state: state)
        self.kick(transaction: transaction)
    }
}

// MARK: - History source seam

/// One page of older history. `messageIds` must be messages STORED in Postbox (the C1 capture reads them from
/// there); ids that are not stored, or not older than the cursor, are ignored.
struct SoftgramChatLocalCopyBackfillPage: Equatable {
    var messageIds: [MessageId]
    /// True only when the source has proven that nothing older than the returned messages exists.
    var beginningReached: Bool

    init(messageIds: [MessageId], beginningReached: Bool) {
        self.messageIds = messageIds
        self.beginningReached = beginningReached
    }
}

enum SoftgramChatLocalCopyBackfillFetchError: Equatable {
    /// FLOOD_WAIT: pause until now + seconds.
    case floodWait(seconds: Int32)
    /// Transient (network); paused with backoff, counted as a no-progress attempt.
    case network
    /// Definite error: the walk fails.
    case definite(String)
}

protocol SoftgramChatLocalCopyBackfillSource: AnyObject {
    /// Older history of `peerId` strictly below `before` (nil = from the newest message), at most `limit` messages.
    func fetchPage(peerId: PeerId, before: MessageIndex?, limit: Int) -> Signal<SoftgramChatLocalCopyBackfillPage, SoftgramChatLocalCopyBackfillFetchError>
    /// Whether any history hole remains for the peer (completeness also needs none).
    func hasRemainingHoles(transaction: Transaction, peerId: PeerId) -> Bool
    /// Downloads an attachment's primary resource into the media cache. `true` when it is complete in the cache.
    func downloadAttachment(peerId: PeerId, message: Message, media: Media, resource: TelegramMediaResource) -> Signal<Bool, NoError>
}

struct SoftgramChatLocalCopyBackfillEnvironment {
    var pageSize: Int
    /// Consecutive pages (or transient errors) without progress before the walk fails.
    var maxNoProgress: Int32
    /// Walks again from the top when the beginning is reached but holes remain, at most this many times.
    var maxRewalks: Int32
    /// Seconds to wait after the n-th (1-based) consecutive transient error.
    var networkBackoff: (Int32) -> Int32
    var now: () -> Int32

    init(pageSize: Int = 100, maxNoProgress: Int32 = 5, maxRewalks: Int32 = 2, networkBackoff: @escaping (Int32) -> Int32 = { attempt in min(600, 30 * max(1, attempt)) }, now: @escaping () -> Int32 = { Int32(Date().timeIntervalSince1970) }) {
        self.pageSize = max(1, pageSize)
        self.maxNoProgress = max(1, maxNoProgress)
        self.maxRewalks = max(0, maxRewalks)
        self.networkBackoff = networkBackoff
        self.now = now
    }
}

// MARK: - Runner (one peer, until it finishes, pauses, fails or is stopped)

final class SoftgramChatLocalCopyBackfillRunner {
    enum Outcome: Equatable {
        /// The walk ended in a persisted non-running phase (complete, failed, paused) or was not runnable.
        case finished(SoftgramChatLocalCopyBackfillStatus)
        /// The mode is not full (any more); the persisted state is left as it is.
        case stopped(SoftgramChatLocalCopyBackfillStatus)
    }

    private enum Prepared {
        case outcome(Outcome)
        case fetch(cursor: MessageIndex?)
    }

    private struct Download {
        let message: Message
        let media: Media
        let resource: TelegramMediaResource
    }

    private enum Planned {
        case outcome(Outcome)
        case proceed(ids: [MessageId], downloads: [Download])
    }

    private let queue: Queue
    private let postbox: Postbox
    private let peerId: PeerId
    private let source: SoftgramChatLocalCopyBackfillSource
    private let environment: SoftgramChatLocalCopyBackfillEnvironment
    private let disposable = MetaDisposable()
    private var completion: ((Outcome) -> Void)?
    private var cancelled = false

    init(queue: Queue, postbox: Postbox, peerId: PeerId, source: SoftgramChatLocalCopyBackfillSource, environment: SoftgramChatLocalCopyBackfillEnvironment, completion: @escaping (Outcome) -> Void) {
        self.queue = queue
        self.postbox = postbox
        self.peerId = peerId
        self.source = source
        self.environment = environment
        self.completion = completion
    }

    deinit {
        self.disposable.dispose()
    }

    func start() {
        self.queue.async {
            self.step()
        }
    }

    func cancel() {
        self.queue.async {
            self.cancelled = true
            self.completion = nil
            self.disposable.set(nil)
        }
    }

    private func finish(_ outcome: Outcome) {
        guard !self.cancelled else { return }
        let completion = self.completion
        self.completion = nil
        completion?(outcome)
    }

    /// Runs one step's signal in its own slot. The slot is installed BEFORE the signal starts: a source may deliver
    /// synchronously during subscribe (`deliverOn` runs inline on the runner's queue), and the step that follows then
    /// installs its own slot; assigning this step's disposable afterwards must not dispose the following step's work.
    private func track(_ start: () -> Disposable) {
        let slot = MetaDisposable()
        self.disposable.set(slot)
        slot.set(start())
    }

    private func next() {
        // A real dispatch: every page starts from the queue, never nested in the previous page's signal chain.
        self.queue.after(0.0, { [weak self] in
            self?.step()
        })
    }

    private func step() {
        guard !self.cancelled else { return }
        let peerId = self.peerId
        let environment = self.environment
        let mediaBoxPath = self.postbox.mediaBox.basePath
        self.track({ (self.postbox.transaction { transaction -> Prepared in
            return SoftgramChatLocalCopyBackfillRunner.prepare(transaction: transaction, postbox: self.postbox, peerId: peerId, environment: environment, mediaBoxPath: mediaBoxPath)
        }
        |> deliverOn(self.queue)).start(next: { [weak self] prepared in
            guard let self else { return }
            switch prepared {
            case let .outcome(outcome):
                self.finish(outcome)
            case let .fetch(cursor):
                self.fetch(cursor: cursor)
            }
        }) })
    }

    private static func prepare(transaction: Transaction, postbox: Postbox, peerId: PeerId, environment: SoftgramChatLocalCopyBackfillEnvironment, mediaBoxPath: String) -> Prepared {
        let policy = SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId)
        var state = SoftgramChatLocalCopyBackfillStore.state(transaction: transaction, peerId: peerId)
        guard policy.mode == .full else {
            return .outcome(.stopped(state.status(peerId: peerId)))
        }
        let now = environment.now()
        if peerId.namespace == Namespaces.Peer.SecretChat {
            // No server history: a secret chat's backfill is immediately complete (new messages are C1's). Step G: the
            // chat's local history is the only history, copied here (idempotent, nothing is fetched).
            SoftgramSecretChatCopyPreservation.sweepLocalHistory(transaction: transaction, postbox: postbox, peerId: peerId)
            if state.phaseValue != .complete {
                state.setPhase(.complete)
                state.beginningReached = true
                state.startedAt = state.startedAt ?? now
                state.updatedAt = now
                SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: peerId, state: state)
            }
            return .outcome(.finished(state.status(peerId: peerId)))
        }
        switch state.phaseValue {
        case .complete, .failed:
            return .outcome(.finished(state.status(peerId: peerId)))
        case .paused:
            if let reason = state.pauseReasonValue, reason == .floodWait || reason == .network, let until = state.pausedUntil, until > now {
                return .outcome(.finished(state.status(peerId: peerId)))
            }
        case .idle, .running:
            break
        }
        let wasRunning = state.phaseValue == .running
        state.setPhase(.running)
        state.startedAt = state.startedAt ?? now

        // Space checks before anything is fetched: nothing more is saved while they fail; nothing is evicted.
        if case let .bytes(limit) = policy.limit, SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId).totalBytes >= limit {
            state.pause(.limitReached, until: nil)
            state.updatedAt = now
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: peerId, state: state)
            SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: .sizeLimitReached)
            return .outcome(.finished(state.status(peerId: peerId)))
        }
        if let free = SoftgramChatLocalCopySpaceProbe.freeBytes(path: mediaBoxPath), free < SoftgramChatLocalCopySpaceProbe.reserveBytes {
            state.pause(.lowSpace, until: nil)
            state.updatedAt = now
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: peerId, state: state)
            SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: .lowDeviceSpace)
            return .outcome(.finished(state.status(peerId: peerId)))
        }
        if !wasRunning {
            state.updatedAt = now
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: peerId, state: state)
        }
        return .fetch(cursor: state.cursor(peerId: peerId))
    }

    private func fetch(cursor: MessageIndex?) {
        guard !self.cancelled else { return }
        self.track({ (self.source.fetchPage(peerId: self.peerId, before: cursor, limit: self.environment.pageSize)
        |> deliverOn(self.queue)).start(next: { [weak self] page in
            self?.plan(cursor: cursor, page: page)
        }, error: { [weak self] error in
            self?.failedFetch(error)
        }) })
    }

    private func failedFetch(_ error: SoftgramChatLocalCopyBackfillFetchError) {
        guard !self.cancelled else { return }
        let peerId = self.peerId
        let environment = self.environment
        self.track({ (self.postbox.transaction { transaction -> Outcome in
            var state = SoftgramChatLocalCopyBackfillStore.state(transaction: transaction, peerId: peerId)
            let now = environment.now()
            switch error {
            case let .floodWait(seconds):
                state.pause(.floodWait, until: now &+ max(0, seconds))
                state.lastError = "FLOOD_WAIT_\(max(0, seconds))"
            case .network:
                state.noProgressCount &+= 1
                state.lastError = "network"
                if state.noProgressCount >= environment.maxNoProgress {
                    state.setPhase(.failed)
                } else {
                    state.pause(.network, until: now &+ max(0, environment.networkBackoff(state.noProgressCount)))
                }
            case let .definite(text):
                state.setPhase(.failed)
                state.lastError = text
            }
            state.updatedAt = now
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: peerId, state: state)
            return .finished(state.status(peerId: peerId))
        }
        |> deliverOn(self.queue)).start(next: { [weak self] outcome in
            self?.finish(outcome)
        }) })
    }

    private func plan(cursor: MessageIndex?, page: SoftgramChatLocalCopyBackfillPage) {
        guard !self.cancelled else { return }
        let peerId = self.peerId
        let environment = self.environment
        let mediaBox = self.postbox.mediaBox
        self.track({ (self.postbox.transaction { transaction -> Planned in
            let policy = SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId)
            var state = SoftgramChatLocalCopyBackfillStore.state(transaction: transaction, peerId: peerId)
            guard policy.mode == .full else {
                return .outcome(.stopped(state.status(peerId: peerId)))
            }
            var ids: [MessageId] = []
            var downloads: [Download] = []
            var running = SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId).totalBytes
            var required: Int64 = 0
            var limitHit = false
            var seen = Set<MessageId>()
            for id in page.messageIds where id.peerId == peerId && seen.insert(id).inserted {
                guard let message = transaction.getMessage(id) else { continue }
                if let cursor, !(message.index < cursor) { continue }
                ids.append(id)
                guard SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: id) == nil,
                      !message.flags.contains(.Unsent), !message.flags.contains(.Sending), !message.flags.contains(.Failed),
                      !SoftgramChatLocalCopyCapture.isProtected(message, transaction: transaction) else { continue }
                let isPinned = message.tags.contains(.pinned)
                guard policy.decideMessage(messageDate: message.timestamp, isPinned: isPinned) == .save else { continue }
                for media in message.media {
                    guard SoftgramArchivedMedia(media) != nil, let kind = SoftgramChatLocalCopyAttachmentKind.classify(media), let primary = softgramArchivePrimaryResource(media) else { continue }
                    let expected = softgramArchiveExpectedResourceSizes([media])[primary.id].flatMap { $0 >= 0 ? $0 : nil }
                    switch policy.decideAttachment(kind: kind, byteSize: expected, messageDate: message.timestamp, isPinned: isPinned, storedBytes: running) {
                    case .save:
                        running = running.addingReportingOverflow(expected ?? 0).overflow ? Int64.max : running + (expected ?? 0)
                        if mediaBox.completedResourcePath(primary) == nil {
                            downloads.append(Download(message: message, media: media, resource: primary))
                            required = required.addingReportingOverflow(expected ?? 0).overflow ? Int64.max : required + (expected ?? 0)
                        }
                    case .skip(.sizeLimitReached):
                        limitHit = true
                    case .skip:
                        break
                    }
                }
            }
            let now = environment.now()
            if limitHit {
                // The size limit refuses an attachment of this page: pause before saving anything of it (cursor kept).
                state.pause(.limitReached, until: nil)
                state.updatedAt = now
                SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: peerId, state: state)
                SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: .sizeLimitReached)
                return .outcome(.finished(state.status(peerId: peerId)))
            }
            if !downloads.isEmpty, let free = SoftgramChatLocalCopySpaceProbe.freeBytes(path: mediaBox.basePath) {
                // The download lands in the cache and C1 copies it once more: both must fit above the reserve.
                let (twice, o1) = required.multipliedReportingOverflow(by: 2)
                let (needed, o2) = twice.addingReportingOverflow(SoftgramChatLocalCopySpaceProbe.reserveBytes)
                if o1 || o2 || free < needed {
                    state.pause(.lowSpace, until: nil)
                    state.updatedAt = now
                    SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: peerId, state: state)
                    SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: .lowDeviceSpace)
                    return .outcome(.finished(state.status(peerId: peerId)))
                }
            }
            return .proceed(ids: ids, downloads: downloads)
        }
        |> deliverOn(self.queue)).start(next: { [weak self] planned in
            guard let self else { return }
            switch planned {
            case let .outcome(outcome):
                self.finish(outcome)
            case let .proceed(ids, downloads):
                self.download(cursor: cursor, page: page, ids: ids, downloads: downloads[...])
            }
        }) })
    }

    private func download(cursor: MessageIndex?, page: SoftgramChatLocalCopyBackfillPage, ids: [MessageId], downloads: ArraySlice<Download>) {
        guard !self.cancelled else { return }
        guard let first = downloads.first else {
            self.capture(cursor: cursor, page: page, ids: ids)
            return
        }
        let rest = downloads.dropFirst()
        // Sequential; a failed download leaves the resource incomplete and C1 records the attachment as unavailable.
        self.track({ (self.source.downloadAttachment(peerId: self.peerId, message: first.message, media: first.media, resource: first.resource)
        |> take(1)
        |> deliverOn(self.queue)).start(next: { [weak self] _ in
            self?.download(cursor: cursor, page: page, ids: ids, downloads: rest)
        }) })
    }

    private func capture(cursor: MessageIndex?, page: SoftgramChatLocalCopyBackfillPage, ids: [MessageId]) {
        guard !self.cancelled else { return }
        let peerId = self.peerId
        let postbox = self.postbox
        let environment = self.environment
        let source = self.source
        self.track({ (postbox.transaction { transaction -> Outcome? in
            let policy = SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId)
            var state = SoftgramChatLocalCopyBackfillStore.state(transaction: transaction, peerId: peerId)
            guard policy.mode == .full else {
                return .stopped(state.status(peerId: peerId))
            }
            let before = SoftgramChatLocalCopyStore.messageCount(transaction: transaction, peerId: peerId)
            SoftgramChatLocalCopyCapture.capture(transaction: transaction, postbox: postbox, ids: ids)
            let after = SoftgramChatLocalCopyStore.messageCount(transaction: transaction, peerId: peerId)

            var oldest: MessageIndex?
            for id in ids {
                if let message = transaction.getMessage(id), oldest.map({ message.index < $0 }) ?? true {
                    oldest = message.index
                }
            }
            let now = environment.now()
            state.pagesFetched &+= 1
            state.messagesSeen &+= Int64(ids.count)
            state.messagesCaptured &+= Int64(max(0, after - before))
            state.updatedAt = now
            if let oldest {
                state.setCursor(oldest)
                state.noProgressCount = 0
            } else if !page.beginningReached {
                state.noProgressCount &+= 1
            }
            if page.beginningReached {
                if source.hasRemainingHoles(transaction: transaction, peerId: peerId) {
                    if state.rewalks < environment.maxRewalks {
                        state.rewalks &+= 1
                        state.setCursor(nil)
                        state.beginningReached = false
                    } else {
                        state.setPhase(.failed)
                        state.lastError = "holesRemain"
                    }
                } else if state.topRewalkPending {
                    state.topRewalkPending = false
                    state.setCursor(nil)
                    state.beginningReached = false
                } else {
                    state.beginningReached = true
                    state.setPhase(.complete)
                    state.lastError = nil
                }
            } else if state.noProgressCount >= environment.maxNoProgress {
                state.setPhase(.failed)
                state.lastError = "noProgress"
            }
            SoftgramChatLocalCopyBackfillStore.setState(transaction: transaction, peerId: peerId, state: state)
            if state.phaseValue == .running {
                return nil
            }
            return .finished(state.status(peerId: peerId))
        }
        |> deliverOn(self.queue)).start(next: { [weak self] outcome in
            guard let self else { return }
            if let outcome {
                self.finish(outcome)
            } else {
                self.next()
            }
        }) })
    }
}

/// Runs one peer's backfill until it finishes, pauses, fails or is stopped, then emits the outcome and completes.
/// Disposing cancels it between steps (the persisted state stays consistent: each step is one transaction).
func softgramChatLocalCopyRunBackfill(postbox: Postbox, peerId: PeerId, source: SoftgramChatLocalCopyBackfillSource, environment: SoftgramChatLocalCopyBackfillEnvironment = SoftgramChatLocalCopyBackfillEnvironment()) -> Signal<SoftgramChatLocalCopyBackfillRunner.Outcome, NoError> {
    return Signal { subscriber in
        let runner = SoftgramChatLocalCopyBackfillRunner(queue: Queue(name: "SoftgramChatLocalCopyBackfill.run"), postbox: postbox, peerId: peerId, source: source, environment: environment, completion: { outcome in
            subscriber.putNext(outcome)
            subscriber.putCompletion()
        })
        runner.start()
        return ActionDisposable {
            runner.cancel()
        }
    }
}

// MARK: - Manager (all peers of an account)

final class SoftgramChatLocalCopyBackfillManager {
    private struct Candidate {
        let peerId: PeerId
        let isFull: Bool
        let state: SoftgramChatLocalCopyBackfillState
    }

    private let queue = Queue(name: "SoftgramChatLocalCopyBackfill")
    private let postbox: Postbox
    private let source: SoftgramChatLocalCopyBackfillSource
    private let environment: SoftgramChatLocalCopyBackfillEnvironment
    private var runners: [PeerId: SoftgramChatLocalCopyBackfillRunner] = [:]
    private let viewDisposable = MetaDisposable()
    private let reconcileDisposable = MetaDisposable()
    private let timerDisposable = MetaDisposable()
    private var reconciling = false
    private var pendingReconcile: Bool?
    private var stopped = false

    init(postbox: Postbox, source: SoftgramChatLocalCopyBackfillSource, environment: SoftgramChatLocalCopyBackfillEnvironment) {
        self.postbox = postbox
        self.source = source
        self.environment = environment
    }

    func start() {
        let keys: [PostboxViewKey] = [.cachedItem(SoftgramChatLocalCopyStore.catalogKey), .cachedItem(SoftgramChatLocalCopyBackfillStore.kickKey)]
        self.viewDisposable.set((self.postbox.combinedView(keys: keys)
        |> deliverOn(self.queue)).start(next: { [weak self] _ in
            // The first emission is the launch trigger; later ones follow policy writes and explicit restarts.
            self?.reconcile(external: true)
        }))
    }

    func stop() {
        self.queue.async {
            self.stopped = true
            self.viewDisposable.dispose()
            self.reconcileDisposable.dispose()
            self.timerDisposable.dispose()
            for runner in self.runners.values {
                runner.cancel()
            }
            self.runners.removeAll()
        }
    }

    /// `external`: a policy write, an explicit restart or the launch. Only then is a walk paused for low space or the
    /// size limit tried again (otherwise it would pause and restart forever).
    private func reconcile(external: Bool) {
        assert(self.queue.isCurrent())
        guard !self.stopped else { return }
        if self.reconciling {
            self.pendingReconcile = (self.pendingReconcile ?? false) || external
            return
        }
        self.reconciling = true
        self.reconcileDisposable.set((self.postbox.transaction { transaction -> [Candidate] in
            var result: [Candidate] = []
            for peerId in SoftgramChatLocalCopyStore.peerIdsWithCopy(transaction: transaction) {
                let isFull = SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId).mode == .full
                result.append(Candidate(peerId: peerId, isFull: isFull, state: SoftgramChatLocalCopyBackfillStore.state(transaction: transaction, peerId: peerId)))
            }
            return result
        }
        |> deliverOn(self.queue)).start(next: { [weak self] candidates in
            self?.apply(candidates: candidates, external: external)
        }))
    }

    private func apply(candidates: [Candidate], external: Bool) {
        let now = self.environment.now()
        var earliest: Int32?
        for candidate in candidates {
            let peerId = candidate.peerId
            guard candidate.isFull else {
                if let runner = self.runners.removeValue(forKey: peerId) {
                    runner.cancel()
                }
                continue
            }
            guard self.runners[peerId] == nil else { continue }
            let state = candidate.state
            var runnable = false
            switch state.phaseValue {
            case .idle, .running:
                runnable = true
            case .complete, .failed:
                runnable = false
            case .paused:
                switch state.pauseReasonValue {
                case .floodWait?, .network?:
                    if let until = state.pausedUntil, until > now {
                        earliest = min(earliest ?? until, until)
                    } else {
                        runnable = true
                    }
                case .lowSpace?, .limitReached?, nil:
                    runnable = external
                }
            }
            if runnable {
                let runner = SoftgramChatLocalCopyBackfillRunner(queue: self.queue, postbox: self.postbox, peerId: peerId, source: self.source, environment: self.environment, completion: { [weak self] _ in
                    guard let self else { return }
                    self.queue.async {
                        self.runners.removeValue(forKey: peerId)
                        self.reconcile(external: false)
                    }
                })
                self.runners[peerId] = runner
                runner.start()
            }
        }
        if let earliest {
            let seconds = Double(max(1, earliest - now))
            self.timerDisposable.set((Signal<Void, NoError>.single(Void()) |> delay(seconds, queue: self.queue)).start(next: { [weak self] _ in
                self?.reconcile(external: false)
            }))
        } else {
            self.timerDisposable.set(nil)
        }
        self.reconciling = false
        if let pending = self.pendingReconcile {
            self.pendingReconcile = nil
            self.reconcile(external: pending)
        }
    }
}

/// Account hook: keeps every `full` copy's backfill running (resumes running and expired-paused walks at launch).
func managedSoftgramChatLocalCopyBackfill(postbox: Postbox, source: SoftgramChatLocalCopyBackfillSource, environment: SoftgramChatLocalCopyBackfillEnvironment = SoftgramChatLocalCopyBackfillEnvironment()) -> Signal<Void, NoError> {
    return Signal { _ in
        let manager = SoftgramChatLocalCopyBackfillManager(postbox: postbox, source: source, environment: environment)
        manager.start()
        return ActionDisposable {
            manager.stop()
        }
    }
}

// MARK: - Production source: Postbox history plus the existing hole-fill machinery

final class SoftgramChatLocalCopyPostboxBackfillSource: SoftgramChatLocalCopyBackfillSource {
    private enum LocalRead {
        case messages([MessageId], beginningReached: Bool)
        case hole(upper: Int32, lower: Int32)
    }

    private let postbox: Postbox
    private let fillHole: (PeerId, MessageHistoryViewRelativeHoleDirection) -> Signal<FetchMessageHistoryHoleResult?, NoError>
    private let downloadTimeout: Double

    init(postbox: Postbox, downloadTimeout: Double = 180.0, fillHole: @escaping (PeerId, MessageHistoryViewRelativeHoleDirection) -> Signal<FetchMessageHistoryHoleResult?, NoError>) {
        self.postbox = postbox
        self.downloadTimeout = downloadTimeout
        self.fillHole = fillHole
    }

    /// The account's production source: the old path's `fetchMessageHistoryHole`, or the core's sparse fill on the
    /// Lean sync core path (as `softgramPrepareLocalCloudHistory` does).
    static func make(accountPeerId: PeerId, postbox: Postbox, network: Network, stateManager: AccountStateManager) -> SoftgramChatLocalCopyPostboxBackfillSource {
        return SoftgramChatLocalCopyPostboxBackfillSource(postbox: postbox, fillHole: { peerId, direction in
            if stateManager.usesLeanSyncCore {
                let entry = MessageHistoryHolesViewEntry(hole: .peer(MessageHistoryViewPeerHole(peerId: peerId, namespace: Namespaces.Message.Cloud, threadId: nil)), direction: direction, space: .everywhere, count: 100, userId: nil)
                return stateManager.fillSparseHole(entry)
            } else {
                return fetchMessageHistoryHole(accountPeerId: accountPeerId, source: .network(network), postbox: postbox, peerInput: .direct(peerId: peerId, threadId: nil), namespace: Namespaces.Message.Cloud, direction: direction, space: .everywhere, count: 100)
            }
        })
    }

    private static func readLocal(transaction: Transaction, peerId: PeerId, before: MessageIndex?, limit: Int) -> LocalRead {
        let namespace = Namespaces.Message.Cloud
        let upperId: Int32 = before?.id.id ?? Int32.max
        guard upperId > 1 else {
            return .messages([], beginningReached: transaction.getHoles(peerId: peerId, namespace: namespace).isEmpty)
        }
        let holes = transaction.getHoles(peerId: peerId, namespace: namespace).intersection(IndexSet(integersIn: 1 ... Int(upperId - 1)))
        var floorId: Int32 = 1
        var topHole: (upper: Int32, lower: Int32)?
        if let range = holes.rangeView.last, let upper = Int32(exactly: range.upperBound - 1), let lower = Int32(exactly: range.lowerBound) {
            topHole = (upper, lower)
            floorId = upper &+ 1
        }
        let from = before ?? MessageIndex.upperBound(peerId: peerId, namespace: namespace)
        let fetched = transaction.getMessages(peerId: peerId, namespace: namespace, from: from, includeFrom: false, to: MessageIndex.lowerBound(peerId: peerId, namespace: namespace), limit: limit)
        var ids: [MessageId] = []
        // Index order (timestamp, id): stop at the first message below the top hole; it is read again after the fill.
        for message in fetched {
            if message.id.id < floorId {
                break
            }
            ids.append(message.id)
        }
        if !ids.isEmpty {
            return .messages(ids, beginningReached: false)
        }
        if let topHole {
            return .hole(upper: topHole.upper, lower: topHole.lower)
        }
        // Nothing stored below the cursor and no hole below it: proven only when the chat's anchor (everything the
        // server has at or below it is stored or holed) covers the cursor or the newest stored message.
        let top = transaction.getTopPeerMessageId(peerId: peerId, namespace: namespace)?.id ?? 0
        if case let .id(anchorId)? = transaction.getMessageHistoryAnchor(peerId: peerId, namespace: namespace), anchorId >= min(upperId &- 1, top) {
            return .messages([], beginningReached: true)
        }
        return .messages([], beginningReached: false)
    }

    func fetchPage(peerId: PeerId, before: MessageIndex?, limit: Int) -> Signal<SoftgramChatLocalCopyBackfillPage, SoftgramChatLocalCopyBackfillFetchError> {
        let postbox = self.postbox
        let fillHole = self.fillHole
        let read: () -> Signal<LocalRead, NoError> = {
            return postbox.transaction { transaction -> LocalRead in
                return SoftgramChatLocalCopyPostboxBackfillSource.readLocal(transaction: transaction, peerId: peerId, before: before, limit: limit)
            }
        }
        return read()
        |> castError(SoftgramChatLocalCopyBackfillFetchError.self)
        |> mapToSignal { local -> Signal<SoftgramChatLocalCopyBackfillPage, SoftgramChatLocalCopyBackfillFetchError> in
            switch local {
            case let .messages(ids, beginningReached):
                return .single(SoftgramChatLocalCopyBackfillPage(messageIds: ids, beginningReached: beginningReached))
            case let .hole(upper, lower):
                let direction = MessageHistoryViewRelativeHoleDirection.range(
                    start: MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: upper),
                    end: MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: lower &- 1)
                )
                // The fill retries transient errors (flood waits included) itself; nil is a definite answer.
                return fillHole(peerId, direction)
                |> take(1)
                |> castError(SoftgramChatLocalCopyBackfillFetchError.self)
                |> mapToSignal { result -> Signal<SoftgramChatLocalCopyBackfillPage, SoftgramChatLocalCopyBackfillFetchError> in
                    guard result != nil else {
                        return .fail(.network)
                    }
                    return read()
                    |> castError(SoftgramChatLocalCopyBackfillFetchError.self)
                    |> map { again -> SoftgramChatLocalCopyBackfillPage in
                        switch again {
                        case let .messages(ids, beginningReached):
                            return SoftgramChatLocalCopyBackfillPage(messageIds: ids, beginningReached: beginningReached)
                        case .hole:
                            // The fill stored nothing below the cursor yet: an empty page (no progress, bounded).
                            return SoftgramChatLocalCopyBackfillPage(messageIds: [], beginningReached: false)
                        }
                    }
                }
            }
        }
    }

    func hasRemainingHoles(transaction: Transaction, peerId: PeerId) -> Bool {
        return !transaction.getHoles(peerId: peerId, namespace: Namespaces.Message.Cloud).isEmpty
    }

    func downloadAttachment(peerId: PeerId, message: Message, media: Media, resource: TelegramMediaResource) -> Signal<Bool, NoError> {
        let mediaBox = self.postbox.mediaBox
        if mediaBox.completedResourcePath(resource) != nil {
            return .single(true)
        }
        let contentType: MediaResourceUserContentType
        if let file = media as? TelegramMediaFile {
            contentType = MediaResourceUserContentType(file: file)
        } else if media is TelegramMediaImage {
            contentType = .image
        } else {
            contentType = .other
        }
        let reference = MediaResourceReference.media(media: AnyMediaReference.message(message: MessageReference(message), media: media), resource: resource)
        let fetched = fetchedMediaResource(mediaBox: mediaBox, userLocation: .peer(peerId), userContentType: contentType, reference: reference)
        let download = Signal<Bool, NoError> { subscriber in
            let report: () -> Void = {
                subscriber.putNext(mediaBox.completedResourcePath(resource) != nil)
                subscriber.putCompletion()
            }
            return fetched.start(error: { _ in
                report()
            }, completed: {
                report()
            })
        }
        return download
        |> timeout(self.downloadTimeout, queue: Queue.concurrentDefaultQueue(), alternate: .single(false))
    }
}

// MARK: - Accessors

func _internal_chatLocalCopyBackfillStatus(postbox: Postbox, peerId: PeerId) -> Signal<SoftgramChatLocalCopyBackfillStatus, NoError> {
    return postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyBackfillStore.stateKey(peerId))])
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> SoftgramChatLocalCopyBackfillStatus in
            return SoftgramChatLocalCopyBackfillStore.status(transaction: transaction, peerId: peerId)
        }
    }
    |> distinctUntilChanged
}

func _internal_restartChatLocalCopyBackfill(postbox: Postbox, peerId: PeerId) -> Signal<Never, NoError> {
    return postbox.transaction { transaction -> Void in
        SoftgramChatLocalCopyBackfillStore.restart(transaction: transaction, peerId: peerId)
    }
    |> ignoreValues
}
