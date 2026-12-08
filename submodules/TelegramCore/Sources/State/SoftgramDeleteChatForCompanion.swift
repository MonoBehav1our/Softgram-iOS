import Foundation
import Postbox
import SwiftSignalKit

// Step F3: "Delete for companion" for a WHOLE CHAT. Contract: docs/contracts/step-f-chat-deletion-and-viewer.md, F3.
//
// Flow: write the confirmed policy as a FULL copy (backfill on) -> capture every stored message the copy is missing and
// retry its attachments -> wait until the full history is in the copy (C2 backfill complete, every stored message kept by
// the policy has a record, no attachment pending) -> [server gate] -> in ONE transaction re-verify the copy against the
// chat's current top message and call the ordinary remove-chat with delete-for-everyone. The remove-chat operation
// records that top message id and the server request deletes only up to it (`messages.deleteHistory(max_id:)`), so a
// message newer than the verified copy is never deleted. Nothing is sent unless
// `softgramDeleteForCompanionAvailability == .on` (the same switch as step E). A chat deletion never touches the copy.

public enum SoftgramDeleteChatForCompanion {
    /// Removal result reason when the executor's own server gate is closed.
    public static let disabledReason = SoftgramDeleteForCompanion.disabledReason

    /// Whether the action may be offered for a chat: a cloud user, basic group or channel, or (step J) a secret chat,
    /// that is not the account itself. (The UI additionally shows it only where the official "delete for everyone"
    /// action is offered.) The old rule excluded secret chats because the cloud flow (server history walk, top message
    /// id, bounded server delete) does not exist for them; a secret chat has its own, simpler flow (see
    /// `softgramRunDeleteChatForCompanion`, secret branch).
    public static func canOffer(peerId: PeerId, accountPeerId: PeerId) -> Bool {
        guard peerId != accountPeerId else {
            return false
        }
        return peerId.namespace == Namespaces.Peer.CloudUser || peerId.namespace == Namespaces.Peer.CloudGroup || peerId.namespace == Namespaces.Peer.CloudChannel || peerId.namespace == Namespaces.Peer.SecretChat
    }

    /// The policy the flow writes: the user's confirmed policy as a FULL copy (enabled, history backfill on). Every other
    /// field (limit, kind toggles, pinned override) is unchanged. Idempotent.
    public static func effectivePolicy(_ policy: SoftgramChatLocalCopyPolicy) -> SoftgramChatLocalCopyPolicy {
        var result = policy
        result.mode = .full
        return result
    }

    // MARK: - Copy summary and readiness (pure)

    /// What the copy of one chat looks like right now (read in one transaction).
    public struct CopySummary: Equatable {
        public let mode: SoftgramChatLocalCopyMode
        public let backfillPhase: SoftgramChatLocalCopyBackfillStatus.Phase
        public let backfillPauseReason: SoftgramChatLocalCopyBackfillStatus.PauseReason?
        public let backfillLastError: String?
        public let backfillMessagesCaptured: Int64
        /// The chat's newest stored Cloud message (what the server delete is bounded by); nil = nothing stored.
        public let topMessageId: MessageId?
        /// False when the per-message scan below was skipped (the history download is not complete yet); the counts are
        /// then 0 and mean nothing.
        public let scanned: Bool
        /// Stored Cloud messages of the chat (sent ones; unsent/sending/failed are ignored).
        public let localMessages: Int
        /// Stored messages the policy keeps that have no record in the copy.
        public let messagesNotCopied: Int
        /// Copy-protected / restricted stored messages (never copied).
        public let protectedMessages: Int
        /// Attachment statuses over the records of stored messages the policy keeps.
        public let pendingAttachments: Int
        public let unavailableAttachments: Int
        public let lowSpaceAttachments: Int
        /// Records with a `.saved` attachment whose file is missing or has the wrong length.
        public let missingFiles: Int

        public init(mode: SoftgramChatLocalCopyMode, backfillPhase: SoftgramChatLocalCopyBackfillStatus.Phase, backfillPauseReason: SoftgramChatLocalCopyBackfillStatus.PauseReason?, backfillLastError: String?, backfillMessagesCaptured: Int64, topMessageId: MessageId?, scanned: Bool, localMessages: Int, messagesNotCopied: Int, protectedMessages: Int, pendingAttachments: Int, unavailableAttachments: Int, lowSpaceAttachments: Int, missingFiles: Int) {
            self.mode = mode
            self.backfillPhase = backfillPhase
            self.backfillPauseReason = backfillPauseReason
            self.backfillLastError = backfillLastError
            self.backfillMessagesCaptured = backfillMessagesCaptured
            self.topMessageId = topMessageId
            self.scanned = scanned
            self.localMessages = localMessages
            self.messagesNotCopied = messagesNotCopied
            self.protectedMessages = protectedMessages
            self.pendingAttachments = pendingAttachments
            self.unavailableAttachments = unavailableAttachments
            self.lowSpaceAttachments = lowSpaceAttachments
            self.missingFiles = missingFiles
        }
    }

    public enum Problem: Equatable {
        /// The copy is not a full copy (mode is not `.full`).
        case copyNotFull
        /// The history download stopped for good (`failed`); carries C2's `lastError`.
        case historyDownloadFailed(String?)
        /// The history download is paused for low space or a reached size limit; the user must act first.
        case historyDownloadPaused(SoftgramChatLocalCopyBackfillStatus.PauseReason)
        /// The full history is not in the copy yet and the caller chose not to wait.
        case historyIncomplete
        /// The chat has no stored message: there is nothing to bound the server delete with.
        case emptyHistory
        case protectedContent(count: Int)
        case messagesNotCopied(count: Int)
        case attachmentsIncomplete(unavailable: Int, lowSpace: Int, missingFiles: Int)
    }

    public enum Wait: Equatable {
        case history(messagesCaptured: Int64)
        case attachments(pending: Int)
    }

    public enum Readiness: Equatable {
        case ready
        case waiting(Wait)
        case refused(Problem)
    }

    /// Decides whether the chat's copy is complete enough to delete the chat for everyone. Rules, first match wins:
    /// 1. mode != .full -> refused(.copyNotFull)
    /// 2. backfill `failed` -> refused(.historyDownloadFailed(lastError)); `paused` for lowSpace/limitReached ->
    ///    refused(.historyDownloadPaused(reason)); `idle`, `running` or `paused` for another / no reason ->
    ///    waiting(.history(messagesCaptured)); only `complete` continues
    /// 3. not scanned -> waiting(.history(messagesCaptured))
    /// 4. topMessageId == nil -> refused(.emptyHistory)
    /// 5. protectedMessages > 0 -> refused(.protectedContent)
    /// 6. messagesNotCopied > 0 -> refused(.messagesNotCopied)
    /// 7. pendingAttachments > 0 -> waiting(.attachments(pending))
    /// 8. unavailable + lowSpace + missingFiles > 0 and not `allowIncompleteAttachments` -> refused(.attachmentsIncomplete)
    /// 9. ready
    public static func readiness(_ summary: CopySummary, allowIncompleteAttachments: Bool) -> Readiness {
        guard summary.mode == .full else {
            return .refused(.copyNotFull)
        }
        switch summary.backfillPhase {
        case .complete:
            break
        case .failed:
            return .refused(.historyDownloadFailed(summary.backfillLastError))
        case .paused:
            if let reason = summary.backfillPauseReason, reason == .lowSpace || reason == .limitReached {
                return .refused(.historyDownloadPaused(reason))
            }
            return .waiting(.history(messagesCaptured: summary.backfillMessagesCaptured))
        case .idle, .running:
            return .waiting(.history(messagesCaptured: summary.backfillMessagesCaptured))
        }
        guard summary.scanned else {
            return .waiting(.history(messagesCaptured: summary.backfillMessagesCaptured))
        }
        guard summary.topMessageId != nil else {
            return .refused(.emptyHistory)
        }
        if summary.protectedMessages > 0 {
            return .refused(.protectedContent(count: summary.protectedMessages))
        }
        if summary.messagesNotCopied > 0 {
            return .refused(.messagesNotCopied(count: summary.messagesNotCopied))
        }
        if summary.pendingAttachments > 0 {
            return .waiting(.attachments(pending: summary.pendingAttachments))
        }
        if !allowIncompleteAttachments && (summary.unavailableAttachments > 0 || summary.lowSpaceAttachments > 0 || summary.missingFiles > 0) {
            return .refused(.attachmentsIncomplete(unavailable: summary.unavailableAttachments, lowSpace: summary.lowSpaceAttachments, missingFiles: summary.missingFiles))
        }
        return .ready
    }

    // MARK: - Phases

    public enum Failure: Equatable {
        /// The peer is not a cloud user/group/channel. Nothing was done.
        case notEligible
        /// The copy is not complete enough. Nothing was deleted; the policy edits stay applied and the copy keeps growing.
        case refused(Problem)
        /// The chat kept receiving messages while the removal was being committed. Nothing was deleted.
        case historyKeptChanging
        /// The removal was not enqueued (server gate closed, or another error). Nothing was deleted.
        case removalFailed(reason: String)
    }

    public enum Phase: Equatable {
        case applyingPolicy
        case preservingCopy
        /// Waiting for the C2 history download (the count of messages it has captured so far).
        case waitingForHistory(messagesCaptured: Int64)
        case waitingForAttachments(pending: Int)
        /// The copy is verified complete up to `topMessageId`.
        case copyComplete(topMessageId: MessageId?)
        /// The removal (delete for everyone, bounded by the verified top message) is being committed.
        case removingChat
        /// The removal was enqueued: the chat left the chat list, the server request is sent by the ordinary outbox.
        case completed
        /// Availability is not `.on`: the copy is complete, nothing was deleted.
        case previewFinished
        case failed(Failure)

        public var isTerminal: Bool {
            switch self {
            case .completed, .previewFinished, .failed:
                return true
            default:
                return false
            }
        }
    }

    public enum RemovalResult: Equatable {
        /// The removal was enqueued in the same transaction as the final verification.
        case removed
        /// The chat's top message differs from the verified one (or the copy went back to waiting): verify again.
        case historyChanged
        /// The final verification refused.
        case refused(Problem)
        case failed(reason: String)
    }

    /// Maps a waiting readiness to its phase.
    public static func phase(wait: Wait) -> Phase {
        switch wait {
        case let .history(captured):
            return .waitingForHistory(messagesCaptured: captured)
        case let .attachments(pending):
            return .waitingForAttachments(pending: pending)
        }
    }

    // MARK: - Summary (transaction)

    /// Reads the chat's copy summary. The per-message scan (every stored Cloud message: protection, policy decision,
    /// record, attachment statuses, on-disk files) runs only when the backfill is `complete` and the mode is `.full`;
    /// otherwise `scanned` is false.
    static func summary(transaction: Transaction, mediaBox: MediaBox, peerId: PeerId) -> CopySummary {
        let policy = SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId)
        let status = SoftgramChatLocalCopyBackfillStore.status(transaction: transaction, peerId: peerId)
        let top = transaction.getTopPeerMessageId(peerId: peerId, namespace: Namespaces.Message.Cloud)
        var local = 0
        var notCopied = 0
        var protected = 0
        var pending = 0
        var unavailable = 0
        var lowSpace = 0
        var missing = 0
        let scan = policy.mode == .full && status.phase == .complete
        if scan {
            transaction.withAllMessages(peerId: peerId, namespace: Namespaces.Message.Cloud, { message in
                if message.flags.contains(.Unsent) || message.flags.contains(.Sending) || message.flags.contains(.Failed) {
                    return true
                }
                local += 1
                if SoftgramChatLocalCopyCapture.isProtected(message, transaction: transaction) {
                    protected += 1
                    return true
                }
                guard policy.decideMessage(messageDate: message.timestamp, isPinned: message.tags.contains(.pinned)) == .save else {
                    return true
                }
                guard let record = SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: message.id) else {
                    notCopied += 1
                    return true
                }
                var fileMissing = false
                for attachment in record.attachments {
                    switch SoftgramChatLocalCopyAttachment.Status(rawValue: attachment.state) {
                    case .pending:
                        pending += 1
                    case .unavailable:
                        unavailable += 1
                    case .skippedLowSpace:
                        lowSpace += 1
                    case .saved:
                        let path = SoftgramChatLocalCopyMedia.attachmentPath(mediaBox: mediaBox, id: message.id, descriptorIndex: attachment.descriptorIndex)
                        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value
                        if size != attachment.savedBytes {
                            fileMissing = true
                        }
                    default:
                        break
                    }
                }
                if fileMissing {
                    missing += 1
                }
                return true
            })
        }
        return CopySummary(mode: policy.mode, backfillPhase: status.phase, backfillPauseReason: status.pauseReason, backfillLastError: status.lastError, backfillMessagesCaptured: status.messagesCaptured, topMessageId: top, scanned: scan, localMessages: local, messagesNotCopied: notCopied, protectedMessages: protected, pendingAttachments: pending, unavailableAttachments: unavailable, lowSpaceAttachments: lowSpace, missingFiles: missing)
    }
}

// MARK: - Executor seam

/// Side effects of the chat flow. Production: `SoftgramDeleteChatForCompanionAccountExecutor`; tests inject a fake.
protocol SoftgramDeleteChatForCompanionExecutor: AnyObject {
    /// Writes the (already effective, full) policy; completes when stored.
    func applyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError>
    /// Captures every stored message the copy is missing and retries not-saved attachments; completes.
    func preserveCopy(peerId: PeerId) -> Signal<Never, NoError>
    /// The chat's copy summary, live (a new value on every relevant change).
    func copySummary(peerId: PeerId) -> Signal<SoftgramDeleteChatForCompanion.CopySummary, NoError>
    /// Final verification + delete-for-everyone removal in one transaction. THE server-side step.
    func removeChat(peerId: PeerId, expectedTopMessageId: MessageId?, allowIncompleteAttachments: Bool) -> Signal<SoftgramDeleteChatForCompanion.RemovalResult, NoError>
}

/// The chat orchestration state machine. See the contract, section F3.4.
func softgramRunDeleteChatForCompanion(executor: SoftgramDeleteChatForCompanionExecutor, peerId: PeerId, policy: SoftgramChatLocalCopyPolicy, serverDeleteEnabled: Bool, waitForHistory: Bool, allowIncompleteAttachments: Bool, maxRemovalAttempts: Int = 3) -> Signal<SoftgramDeleteChatForCompanion.Phase, NoError> {
    typealias Phase = SoftgramDeleteChatForCompanion.Phase
    let isSecret = peerId.namespace == Namespaces.Peer.SecretChat
    guard isSecret || peerId.namespace == Namespaces.Peer.CloudUser || peerId.namespace == Namespaces.Peer.CloudGroup || peerId.namespace == Namespaces.Peer.CloudChannel else {
        return .single(.failed(.notEligible))
    }
    let effective = SoftgramDeleteChatForCompanion.effectivePolicy(policy)
    let attempts = max(1, maxRemovalAttempts)

    if isSecret {
        // Secret chat (step J): there is no server history, no top message id and no server-side acknowledgement. The
        // flow is: write the policy (full: also sweeps the local history into the copy) -> preserve the local history
        // and retry attachments -> [server gate] -> terminate/delete the secret chat for everyone (the same call as the
        // ordinary secret delete for everyone). `.completed` means "deleted locally and queued for the companion".
        let applySecret: Signal<Phase, NoError> = executor.applyPolicy(peerId: peerId, policy: effective)
        |> mapToSignal { _ -> Signal<Phase, NoError> in }
        let preserveSecret: Signal<Phase, NoError> = executor.preserveCopy(peerId: peerId)
        |> mapToSignal { _ -> Signal<Phase, NoError> in }
        let removeSecret: Signal<Phase, NoError> = deferred {
            guard serverDeleteEnabled else {
                return .single(.previewFinished)
            }
            let received = Atomic<Bool>(value: false)
            return .single(.removingChat)
            |> then(executor.removeChat(peerId: peerId, expectedTopMessageId: nil, allowIncompleteAttachments: allowIncompleteAttachments)
            |> take(1)
            |> map { result -> Phase in
                let _ = received.swap(true)
                switch result {
                case .removed:
                    return .completed
                case .historyChanged:
                    return .failed(.historyKeptChanging)
                case let .refused(problem):
                    return .failed(.refused(problem))
                case let .failed(reason):
                    return .failed(.removalFailed(reason: reason))
                }
            })
            |> then(deferred {
                return received.with { $0 } ? .complete() : .single(.failed(.removalFailed(reason: "The removal stopped before it was committed. Nothing was deleted.")))
            })
        }
        return .single(.applyingPolicy)
        |> then(applySecret)
        |> then(.single(.preservingCopy))
        |> then(preserveSecret)
        |> then(.single(.copyComplete(topMessageId: nil)))
        |> then(removeSecret)
    }

    // Emits waiting phases (only when they change) and ends with exactly one of: `.copyComplete(top)` or `.failed`.
    let watch: Signal<Phase, NoError> = Signal { subscriber in
        let lock = NSLock()
        var finished = false
        var lastWaiting: Phase?
        let disposable = MetaDisposable()
        disposable.set(executor.copySummary(peerId: peerId).start(next: { summary in
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            var emit: [Phase] = []
            var complete = false
            switch SoftgramDeleteChatForCompanion.readiness(summary, allowIncompleteAttachments: allowIncompleteAttachments) {
            case let .waiting(wait):
                if case .history = wait, !waitForHistory {
                    emit.append(.failed(.refused(.historyIncomplete)))
                    complete = true
                } else {
                    let phase = SoftgramDeleteChatForCompanion.phase(wait: wait)
                    if phase != lastWaiting {
                        lastWaiting = phase
                        emit.append(phase)
                    }
                }
            case let .refused(problem):
                emit.append(.failed(.refused(problem)))
                complete = true
            case .ready:
                emit.append(.copyComplete(topMessageId: summary.topMessageId))
                complete = true
            }
            if complete {
                finished = true
            }
            lock.unlock()
            for phase in emit {
                subscriber.putNext(phase)
            }
            if complete {
                subscriber.putCompletion()
            }
        }, completed: {
            lock.lock()
            let wasFinished = finished
            finished = true
            lock.unlock()
            if !wasFinished {
                // A summary source that ends without a verdict never leads to a deletion.
                subscriber.putNext(.failed(.refused(.historyIncomplete)))
                subscriber.putCompletion()
            }
        }))
        return disposable
    }

    func verifyAndRemove(attempt: Int) -> Signal<Phase, NoError> {
        return watch
        |> mapToSignal { phase -> Signal<Phase, NoError> in
            guard case let .copyComplete(top) = phase else {
                return .single(phase)
            }
            guard serverDeleteEnabled else {
                return .single(phase) |> then(.single(.previewFinished))
            }
            let removal: Signal<Phase, NoError> = deferred {
                let received = Atomic<Bool>(value: false)
                return (executor.removeChat(peerId: peerId, expectedTopMessageId: top, allowIncompleteAttachments: allowIncompleteAttachments)
                |> take(1)
                |> mapToSignal { result -> Signal<Phase, NoError> in
                    let _ = received.swap(true)
                    switch result {
                    case .removed:
                        return .single(.completed)
                    case .historyChanged:
                        if attempt + 1 < attempts {
                            return executor.preserveCopy(peerId: peerId)
                            |> mapToSignal { _ -> Signal<Phase, NoError> in }
                            |> then(verifyAndRemove(attempt: attempt + 1))
                        } else {
                            return .single(.failed(.historyKeptChanging))
                        }
                    case let .refused(problem):
                        return .single(.failed(.refused(problem)))
                    case let .failed(reason):
                        return .single(.failed(.removalFailed(reason: reason)))
                    }
                })
                |> then(deferred {
                    return received.with { $0 } ? .complete() : .single(.failed(.removalFailed(reason: "The removal stopped before it was committed. Nothing was deleted.")))
                })
            }
            return .single(phase) |> then(.single(.removingChat)) |> then(removal)
        }
    }

    let apply: Signal<Phase, NoError> = executor.applyPolicy(peerId: peerId, policy: effective)
    |> mapToSignal { _ -> Signal<Phase, NoError> in }
    let preserve: Signal<Phase, NoError> = executor.preserveCopy(peerId: peerId)
    |> mapToSignal { _ -> Signal<Phase, NoError> in }

    return .single(.applyingPolicy)
    |> then(apply)
    |> then(.single(.preservingCopy))
    |> then(preserve)
    |> then(verifyAndRemove(attempt: 0))
}

// MARK: - Production executor

final class SoftgramDeleteChatForCompanionAccountExecutor: SoftgramDeleteChatForCompanionExecutor {
    private let postbox: Postbox
    private let remove: (Transaction, PeerId) -> Void
    private let serverDeleteEnabled: () -> Bool

    /// `remove` is the ordinary remove-chat with delete-for-everyone inside the given transaction (production:
    /// `_internal_removePeerChat(... deleteGloballyIfPossible: true)`); `serverDeleteEnabled` the switch.
    init(postbox: Postbox, remove: @escaping (Transaction, PeerId) -> Void, serverDeleteEnabled: @escaping () -> Bool = { softgramDeleteForCompanionEnabled }) {
        self.postbox = postbox
        self.remove = remove
        self.serverDeleteEnabled = serverDeleteEnabled
    }

    func applyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError> {
        return _internal_setChatLocalCopyPolicy(postbox: self.postbox, peerId: peerId, policy: policy)
    }

    func preserveCopy(peerId: PeerId) -> Signal<Never, NoError> {
        let postbox = self.postbox
        if peerId.namespace == Namespaces.Peer.SecretChat {
            return postbox.transaction { transaction -> Void in
                // The policy was just written (full: `setPolicy` also swept the local history); the net below is
                // idempotent and also retries attachments that were downloaded since arrival.
                SoftgramSecretChatCopyPreservation.preserveAll(transaction: transaction, postbox: postbox, peerId: peerId)
            }
            |> ignoreValues
        }
        return postbox.transaction { transaction -> Void in
            var missing: [MessageId] = []
            transaction.withAllMessages(peerId: peerId, namespace: Namespaces.Message.Cloud, { message in
                if SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: message.id) == nil {
                    missing.append(message.id)
                }
                return true
            })
            if !missing.isEmpty {
                softgramChatLocalCopyCapture(transaction: transaction, postbox: postbox, ids: missing)
            }
            SoftgramChatLocalCopyCapture.retryAttachments(transaction: transaction, postbox: postbox, peerId: peerId)
        }
        |> ignoreValues
    }

    func copySummary(peerId: PeerId) -> Signal<SoftgramDeleteChatForCompanion.CopySummary, NoError> {
        let postbox = self.postbox
        let keys: [PostboxViewKey] = [
            .cachedItem(SoftgramChatLocalCopyStore.metaKey(peerId)),
            .cachedItem(SoftgramChatLocalCopyStore.policyKey(peerId)),
            .cachedItem(SoftgramChatLocalCopyBackfillStore.stateKey(peerId))
        ]
        return postbox.combinedView(keys: keys)
        |> mapToSignal { _ -> Signal<SoftgramDeleteChatForCompanion.CopySummary, NoError> in
            return postbox.transaction { transaction -> SoftgramDeleteChatForCompanion.CopySummary in
                return SoftgramDeleteChatForCompanion.summary(transaction: transaction, mediaBox: postbox.mediaBox, peerId: peerId)
            }
        }
        |> distinctUntilChanged
    }

    func removeChat(peerId: PeerId, expectedTopMessageId: MessageId?, allowIncompleteAttachments: Bool) -> Signal<SoftgramDeleteChatForCompanion.RemovalResult, NoError> {
        // Second, independent gate: the server-side step is unreachable unless the switch is `.on`.
        guard self.serverDeleteEnabled() else {
            return .single(.failed(reason: SoftgramDeleteChatForCompanion.disabledReason))
        }
        let postbox = self.postbox
        let remove = self.remove
        if peerId.namespace == Namespaces.Peer.SecretChat {
            return postbox.transaction { transaction -> SoftgramDeleteChatForCompanion.RemovalResult in
                // No server history to verify: the removal terminates the secret chat for everyone (its copy was
                // preserved by the previous phase and once more by the remove-chat itself).
                remove(transaction, peerId)
                return .removed
            }
        }
        return postbox.transaction { transaction -> SoftgramDeleteChatForCompanion.RemovalResult in
            let summary = SoftgramDeleteChatForCompanion.summary(transaction: transaction, mediaBox: postbox.mediaBox, peerId: peerId)
            guard summary.topMessageId == expectedTopMessageId else {
                return .historyChanged
            }
            switch SoftgramDeleteChatForCompanion.readiness(summary, allowIncompleteAttachments: allowIncompleteAttachments) {
            case .waiting:
                return .historyChanged
            case let .refused(problem):
                return .refused(problem)
            case .ready:
                // The remove-chat operation records `getTopPeerMessageId` of THIS transaction (== the verified top) and
                // the server delete is bounded by it. The local history is cleared; the copy (collection -3 and
                // `-shadow-copy/` files) is not touched.
                remove(transaction, peerId)
                return .removed
            }
        }
    }
}

// MARK: - Engine accessors

public extension TelegramEngine.Messages {
    /// Live copy summary of one chat (for the pre-alert and progress UI).
    func deleteChatForCompanionSummary(peerId: PeerId) -> Signal<SoftgramDeleteChatForCompanion.CopySummary, NoError> {
        let account = self.account
        let executor = SoftgramDeleteChatForCompanionAccountExecutor(postbox: account.postbox, remove: { _, _ in })
        return executor.copySummary(peerId: peerId)
    }

    /// Runs the whole chat flow for the confirmed `policy`. The removal runs only when
    /// `softgramDeleteForCompanionAvailability == .on`; otherwise the flow ends with `.previewFinished` once the copy is
    /// complete. Disposing the signal before `.removingChat` stops without deleting anything.
    func deleteChatForCompanion(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy, waitForHistory: Bool, allowIncompleteAttachments: Bool) -> Signal<SoftgramDeleteChatForCompanion.Phase, NoError> {
        let account = self.account
        let executor = SoftgramDeleteChatForCompanionAccountExecutor(postbox: account.postbox, remove: { transaction, peerId in
            _internal_removePeerChat(account: account, transaction: transaction, mediaBox: account.postbox.mediaBox, peerId: peerId, reportChatSpam: false, deleteGloballyIfPossible: true)
        })
        return softgramRunDeleteChatForCompanion(executor: executor, peerId: peerId, policy: policy, serverDeleteEnabled: softgramDeleteForCompanionEnabled, waitForHistory: waitForHistory, allowIncompleteAttachments: allowIncompleteAttachments)
    }
}
