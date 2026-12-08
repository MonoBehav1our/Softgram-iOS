import Foundation
import Postbox
import SwiftSignalKit

// Step E: "Delete for companion" for MESSAGES. See docs/contracts/step-e-delete-for-companion.md.
//
// Flow: apply the confirmed policy (copy switched ON) -> preserve the selected messages in the peer's local
// copy (step C1 capture, attachments downloaded and copied durably) -> verify durability -> stage 4 preparation, which
// stores the complete deleted-message snapshot and, in ONE transaction, enqueues the delete-for-everyone operation ->
// the stage 4 executor sends it and acknowledges each confirmed batch. Nothing is sent before the copy is verified
// durable, and nothing is sent at all unless `softgramDeleteForCompanionAvailability == .on`.

/// How far the delete-for-companion action is available. THE single switch of step E.
public enum SoftgramDeleteForCompanionAvailability: Equatable {
    /// No entry in any delete sheet, no behaviour change; the server delete is unreachable.
    case off
    /// The entry and the whole flow run (settings, estimate, local copy, verification), but the flow stops before the
    /// stage 4 preparation: nothing is snapshotted for deletion and nothing is sent to the server.
    case previewWithoutServerDelete
    /// Full flow including the delete-for-everyone request.
    case on
}

/// Step E master switch. Keep `.off` until the user has checked the flow in the simulator; `.previewWithoutServerDelete`
/// shows the flow without any server request. The stage 4 "Delete for everyone and keep local copy" context-menu entry
/// is gated by the same switch (`softgramDeleteForCompanionEnabled`).
public let softgramDeleteForCompanionAvailability: SoftgramDeleteForCompanionAvailability = .on

/// True only when the server-side delete may be sent (availability `.on`).
public var softgramDeleteForCompanionEnabled: Bool {
    return softgramDeleteForCompanionAvailability == .on
}

public enum SoftgramDeleteForCompanion {
    /// Preparation failure reason when the executor's own server gate is closed.
    public static let disabledReason = "Delete for companion is disabled. Nothing was deleted."

    // MARK: - Eligibility and policy

    /// Whether the action may be offered for a selection: non-empty, unique, one peer that is not the account itself
    /// (no Saved Messages, no scheduled messages). A cloud user/group/channel peer needs Cloud-namespace ids only. Step G:
    /// a secret chat is eligible too (its delete for everyone is the only server delete there is), with ids in the
    /// `SecretIncoming` or `Local` namespace only.
    public static func canOffer(peerId: PeerId, accountPeerId: PeerId, messageIds: [MessageId]) -> Bool {
        guard !messageIds.isEmpty, Set(messageIds).count == messageIds.count, peerId != accountPeerId else {
            return false
        }
        return self.isEligibleSelection(peerId: peerId, messageIds: messageIds)
    }

    /// The peer/namespace rules shared by `canOffer` and the flow (without the account and uniqueness checks).
    static func isEligibleSelection(peerId: PeerId, messageIds: [MessageId]) -> Bool {
        switch peerId.namespace {
        case Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel:
            return messageIds.allSatisfy { $0.peerId == peerId && $0.namespace == Namespaces.Message.Cloud }
        case Namespaces.Peer.SecretChat:
            return messageIds.allSatisfy { $0.peerId == peerId && ($0.namespace == Namespaces.Message.SecretIncoming || $0.namespace == Namespaces.Message.Local) }
        default:
            return false
        }
    }

    /// The policy the flow writes: the user's confirmed policy with the copy switched on. A mode of `.off` becomes
    /// `.full` (ON); an ON policy and every other field are kept unchanged.
    public static func effectivePolicy(_ policy: SoftgramChatLocalCopyPolicy) -> SoftgramChatLocalCopyPolicy {
        var result = policy
        if result.mode == .off {
            result.mode = .full
        }
        return result
    }

    // MARK: - Estimate input

    public struct AttachmentCandidate: Equatable {
        public let kind: SoftgramChatLocalCopyAttachmentKind
        /// Declared size of the primary resource; nil when unknown.
        public let byteSize: Int64?
        /// The peer's local copy already holds this attachment as `.saved`.
        public let isSavedInCopy: Bool

        public init(kind: SoftgramChatLocalCopyAttachmentKind, byteSize: Int64?, isSavedInCopy: Bool) {
            self.kind = kind
            self.byteSize = byteSize
            self.isSavedInCopy = isSavedInCopy
        }
    }

    public struct MessageCandidate: Equatable {
        public let id: MessageId
        public let timestamp: Int32
        public let isPinned: Bool
        /// Copy-protected / restricted message or peer: never copied, the flow refuses it.
        public let isProtected: Bool
        /// Attachments in media order (only media C1 treats as attachments: described photo/file with a primary resource).
        public let attachments: [AttachmentCandidate]
        /// Known bytes the stage 4 deleted-message snapshot copies (every resource of the message, any kind).
        public let snapshotBytes: Int64
        /// The snapshot has at least one resource of unknown size (not counted in `snapshotBytes`).
        public let snapshotHasUnknownSizes: Bool

        public init(id: MessageId, timestamp: Int32, isPinned: Bool, isProtected: Bool, attachments: [AttachmentCandidate], snapshotBytes: Int64, snapshotHasUnknownSizes: Bool) {
            self.id = id
            self.timestamp = timestamp
            self.isPinned = isPinned
            self.isProtected = isProtected
            self.attachments = attachments
            self.snapshotBytes = snapshotBytes
            self.snapshotHasUnknownSizes = snapshotHasUnknownSizes
        }
    }

    /// What the confirm screen needs: the live selection (messages that no longer exist are absent) and the copy's
    /// current total (`ledger.totalBytes`).
    public struct EstimateInput: Equatable {
        public let messages: [MessageCandidate]
        public let storedBytes: Int64

        public init(messages: [MessageCandidate], storedBytes: Int64) {
            self.messages = messages
            self.storedBytes = storedBytes
        }
    }

    // MARK: - Growth estimate (pure)

    public struct GrowthEstimate: Equatable {
        /// Attachment bytes the local copy would add under the policy (known sizes only).
        public let localCopyBytes: Int64
        /// Bytes of the deleted-message snapshot stage 4 stores for the inline "deleted" display (known sizes only).
        public let snapshotBytes: Int64
        /// `localCopyBytes + snapshotBytes`, saturating at Int64.max.
        public let totalBytes: Int64
        /// Attachments the policy saves that are not yet saved in the copy.
        public let attachmentsToSave: Int
        /// Of those, how many have an unknown size (counted as 0 bytes).
        public let attachmentsWithUnknownSize: Int
        /// Attachments already saved in the copy (add nothing).
        public let attachmentsAlreadySaved: Int
        /// Attachments the policy skips (kind toggle or size limit) of messages the copy keeps.
        public let attachmentsSkippedByPolicy: Int
        /// Messages the policy does not keep at all (date limit). They are still kept as deleted-message snapshots.
        public let messagesSkippedByPolicy: Int
        /// Protected messages in the selection (the flow will refuse; listed so the UI can warn).
        public let protectedMessages: Int
        /// Some snapshot resource has an unknown size.
        public let snapshotHasUnknownSizes: Bool

        public init(localCopyBytes: Int64, snapshotBytes: Int64, totalBytes: Int64, attachmentsToSave: Int, attachmentsWithUnknownSize: Int, attachmentsAlreadySaved: Int, attachmentsSkippedByPolicy: Int, messagesSkippedByPolicy: Int, protectedMessages: Int, snapshotHasUnknownSizes: Bool) {
            self.localCopyBytes = localCopyBytes
            self.snapshotBytes = snapshotBytes
            self.totalBytes = totalBytes
            self.attachmentsToSave = attachmentsToSave
            self.attachmentsWithUnknownSize = attachmentsWithUnknownSize
            self.attachmentsAlreadySaved = attachmentsAlreadySaved
            self.attachmentsSkippedByPolicy = attachmentsSkippedByPolicy
            self.messagesSkippedByPolicy = messagesSkippedByPolicy
            self.protectedMessages = protectedMessages
            self.snapshotHasUnknownSizes = snapshotHasUnknownSizes
        }
    }

    private static func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(max(0, b))
        return overflow ? Int64.max : sum
    }

    /// How much Shadow Storage grows if the selection is deleted for the companion under `policy` (taken through
    /// `effectivePolicy`). Messages are walked in the given order, attachments in media order, with a running stored
    /// total that starts at `storedBytes` and grows by each saved attachment's known size, exactly as C1 capture decides.
    public static func growthEstimate(messages: [MessageCandidate], policy: SoftgramChatLocalCopyPolicy, storedBytes: Int64) -> GrowthEstimate {
        let policy = self.effectivePolicy(policy)
        var running = max(0, storedBytes)
        var local: Int64 = 0
        var snapshot: Int64 = 0
        var toSave = 0
        var unknown = 0
        var already = 0
        var skipped = 0
        var skippedMessages = 0
        var protected = 0
        var snapshotUnknown = false
        for message in messages {
            snapshot = self.saturatingAdd(snapshot, message.snapshotBytes)
            snapshotUnknown = snapshotUnknown || message.snapshotHasUnknownSizes
            if message.isProtected {
                protected += 1
                continue
            }
            guard policy.decideMessage(messageDate: message.timestamp, isPinned: message.isPinned) == .save else {
                skippedMessages += 1
                continue
            }
            for attachment in message.attachments {
                if attachment.isSavedInCopy {
                    already += 1
                    continue
                }
                switch policy.decideAttachment(kind: attachment.kind, byteSize: attachment.byteSize, messageDate: message.timestamp, isPinned: message.isPinned, storedBytes: running) {
                case .save:
                    toSave += 1
                    if let size = attachment.byteSize, size >= 0 {
                        local = self.saturatingAdd(local, size)
                        running = self.saturatingAdd(running, size)
                    } else {
                        unknown += 1
                    }
                case .skip:
                    skipped += 1
                }
            }
        }
        return GrowthEstimate(localCopyBytes: local, snapshotBytes: snapshot, totalBytes: self.saturatingAdd(local, snapshot), attachmentsToSave: toSave, attachmentsWithUnknownSize: unknown, attachmentsAlreadySaved: already, attachmentsSkippedByPolicy: skipped, messagesSkippedByPolicy: skippedMessages, protectedMessages: protected, snapshotHasUnknownSizes: snapshotUnknown)
    }

    /// The English pre-confirmation text shown above the confirm button. Sizes use `SoftgramChatLocalCopyPanel.formatBytes`.
    public static func growthText(_ estimate: GrowthEstimate) -> String {
        var parts: [String] = []
        parts.append("Shadow Storage will grow by about \(SoftgramChatLocalCopyPanel.formatBytes(estimate.totalBytes)): \(SoftgramChatLocalCopyPanel.formatBytes(estimate.localCopyBytes)) of attachments for this chat's local copy and \(SoftgramChatLocalCopyPanel.formatBytes(estimate.snapshotBytes)) for the deleted messages shown in the chat.")
        if estimate.attachmentsWithUnknownSize > 0 || estimate.snapshotHasUnknownSizes {
            parts.append("Some attachment sizes are unknown and not included.")
        }
        if estimate.messagesSkippedByPolicy > 0 {
            parts.append("\(estimate.messagesSkippedByPolicy) of the selected messages are outside the date limit and are kept only as deleted messages in the chat.")
        }
        if estimate.protectedMessages > 0 {
            parts.append("Protected messages cannot be saved; nothing will be deleted while they are selected.")
        }
        parts.append("The messages are saved on this device first, then deleted for everyone.")
        return parts.joined(separator: " ")
    }

    // MARK: - Durability verdict (pure)

    public enum CopyProblem: Equatable {
        /// The selected message no longer exists locally.
        case messageMissing(MessageId)
        /// Copy-protected content is never copied.
        case protectedContent(MessageId)
        /// The policy keeps the message but the copy has no record of it.
        case messageNotCopied(MessageId)
        /// An attachment the policy keeps could not be downloaded or copied (`.unavailable`).
        case attachmentUnavailable(MessageId)
        /// An attachment was skipped for low device space (`.skippedLowSpace`).
        case lowDeviceSpace(MessageId)
        /// A `.saved` attachment's file is missing or has the wrong length.
        case fileMissing(MessageId)
        /// The copy did not settle in time.
        case timedOut
    }

    public enum CopyVerdict: Equatable {
        case durable
        /// Some attachment is still `.pending`; wait for the next change.
        case pending
        case notDurable(CopyProblem)
    }

    /// Decides whether the local copy of `selected` is durable under `policy` (through `effectivePolicy`).
    /// `messages` are the live candidates (a selected id without a candidate is missing); `copies` are the copy's
    /// records by id; `missingFiles` are ids with a `.saved` attachment whose file failed the on-disk check.
    /// Rules, per selected id in order; the first problem wins over everything, then any pending, else durable:
    /// missing -> `.messageMissing`; protected -> `.protectedContent`; message not kept by the policy (date limit) ->
    /// fine (nothing expected in the copy); no record -> `.messageNotCopied`; id in `missingFiles` -> `.fileMissing`;
    /// attachment `.unavailable` -> `.attachmentUnavailable`; `.skippedLowSpace` -> `.lowDeviceSpace`; `.pending` ->
    /// pending; `.saved`, `.skippedKindDisabled`, `.skippedSizeLimit` -> fine (policy outcomes).
    public static func copyVerdict(selected: [MessageId], messages: [MessageCandidate], policy: SoftgramChatLocalCopyPolicy, copies: [MessageId: SoftgramChatLocalCopyMessage], missingFiles: Set<MessageId>) -> CopyVerdict {
        let policy = self.effectivePolicy(policy)
        var byId: [MessageId: MessageCandidate] = [:]
        for message in messages where byId[message.id] == nil {
            byId[message.id] = message
        }
        var pending = false
        for id in selected {
            guard let message = byId[id] else {
                return .notDurable(.messageMissing(id))
            }
            if message.isProtected {
                return .notDurable(.protectedContent(id))
            }
            guard policy.decideMessage(messageDate: message.timestamp, isPinned: message.isPinned) == .save else {
                continue
            }
            guard let copy = copies[id] else {
                return .notDurable(.messageNotCopied(id))
            }
            if missingFiles.contains(id) {
                return .notDurable(.fileMissing(id))
            }
            for attachment in copy.attachments {
                switch attachment.status {
                case .saved, .skippedKindDisabled, .skippedSizeLimit:
                    break
                case .pending:
                    pending = true
                case .unavailable:
                    return .notDurable(.attachmentUnavailable(id))
                case .skippedLowSpace:
                    return .notDurable(.lowDeviceSpace(id))
                }
            }
        }
        return pending ? .pending : .durable
    }

    // MARK: - Phases (pure mapping)

    public enum Failure: Equatable {
        /// The selection is not eligible (`canOffer` rules without the account check). Nothing was done.
        case notEligible
        /// The local copy could not be confirmed durable. Nothing was deleted; the policy edits stay applied.
        case copyNotDurable(CopyProblem)
        /// Stage 4 preparation refused or failed (or was cancelled before commit). Nothing was deleted.
        case preparationFailed(reason: String)
        /// The deletion was queued but Telegram did not confirm it. `confirmed` messages were deleted; copies remain.
        case deletionFailed(operationId: String, confirmed: Int, total: Int)
    }

    public enum Phase: Equatable {
        case applyingPolicy
        case preservingCopy
        /// The local copy is verified durable; the next step is the stage 4 preparation (or the preview end).
        case copyDurable
        case preparingDeletion(completed: Int, total: Int)
        /// Stage 4 commit: after this point the deletion can no longer be cancelled.
        case committing
        /// Queued (and possibly partly confirmed) delete-for-everyone.
        case deleting(operationId: String, confirmed: Int, total: Int)
        /// Telegram confirmed every message; the messages stay visible inline with the deleted mark.
        case completed(operationId: String)
        /// Availability is `.previewWithoutServerDelete`: the copy is kept, nothing was sent.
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

    /// Stage 4 preparation state -> phase. `.queued(id)` -> `.deleting(id, 0, total)`.
    public static func phase(preparation: SoftgramShadowDeletionPreparationState, total: Int) -> Phase {
        switch preparation {
        case let .preparing(completed, count):
            return .preparingDeletion(completed: completed, total: count)
        case .committing:
            return .committing
        case let .queued(operationId):
            return .deleting(operationId: operationId, confirmed: 0, total: total)
        case let .failed(reason):
            return .failed(.preparationFailed(reason: reason))
        }
    }

    /// Persisted stage 4 status -> phase. A missing status is still "deleting" with 0 confirmed (never claimed done).
    public static func phase(status: ShadowDeletionStatus?, operationId: String, total: Int) -> Phase {
        guard let status else {
            return .deleting(operationId: operationId, confirmed: 0, total: total)
        }
        switch status.state {
        case .pending:
            return .deleting(operationId: status.operationId, confirmed: status.confirmedMessageCount, total: status.messageIds.count)
        case .confirmed:
            return .completed(operationId: status.operationId)
        case .failed:
            return .failed(.deletionFailed(operationId: status.operationId, confirmed: status.confirmedMessageCount, total: status.messageIds.count))
        }
    }

    // MARK: - Recovery classification (pure)

    public enum ResumeState: Equatable {
        /// No trace: nothing was queued (a crash before stage 4 left at most local-copy records, which are kept).
        case nothingQueued
        /// A stage 4 journal entry without a status: preparation was interrupted before commit. Nothing was deleted;
        /// stage 4 recovery removes the staged files. The user may start again.
        case preparationInterrupted
        case deletionPending(confirmed: Int, total: Int)
        case deletionConfirmed
        case deletionFailed(confirmed: Int, total: Int)
    }

    /// Classifies an operation after a restart from the stage 4 journal and status. A status (committed) always wins.
    public static func resumeState(journalHasOperation: Bool, status: ShadowDeletionStatus?) -> ResumeState {
        if let status {
            switch status.state {
            case .pending:
                return .deletionPending(confirmed: status.confirmedMessageCount, total: status.messageIds.count)
            case .confirmed:
                return .deletionConfirmed
            case .failed:
                return .deletionFailed(confirmed: status.confirmedMessageCount, total: status.messageIds.count)
            }
        }
        return journalHasOperation ? .preparationInterrupted : .nothingQueued
    }

    // MARK: - Candidates (transaction)

    static func candidates(transaction: Transaction, peerId: PeerId, messageIds: [MessageId]) -> [MessageCandidate] {
        var result: [MessageCandidate] = []
        var seen = Set<MessageId>()
        for id in messageIds where id.peerId == peerId && seen.insert(id).inserted {
            guard let message = transaction.getMessage(id) else {
                continue
            }
            let record = SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: id)
            var attachments: [AttachmentCandidate] = []
            for (mediaIndex, media) in message.media.enumerated() {
                guard SoftgramArchivedMedia(media) != nil, let kind = SoftgramChatLocalCopyAttachmentKind.classify(media), let primary = softgramArchivePrimaryResource(media) else {
                    continue
                }
                let expected = softgramArchiveExpectedResourceSizes([media])[primary.id].flatMap { $0 >= 0 ? $0 : nil }
                let saved = record?.attachments.contains(where: { $0.mediaIndex == Int32(mediaIndex) && $0.state == SoftgramChatLocalCopyAttachment.Status.saved.rawValue }) ?? false
                attachments.append(AttachmentCandidate(kind: kind, byteSize: expected, isSavedInCopy: saved))
            }
            let resources = softgramArchiveMediaResources(message.media)
            let sizes = softgramArchiveExpectedResourceSizes(message.media)
            var snapshot: Int64 = 0
            var unknown = false
            for resource in resources {
                if let size = sizes[resource.id], size >= 0 {
                    snapshot = self.saturatingAdd(snapshot, size)
                } else {
                    unknown = true
                }
            }
            result.append(MessageCandidate(id: id, timestamp: message.timestamp, isPinned: message.tags.contains(.pinned), isProtected: SoftgramChatLocalCopyCapture.isProtected(message, transaction: transaction), attachments: attachments, snapshotBytes: snapshot, snapshotHasUnknownSizes: unknown))
        }
        return result
    }

    /// Ids of the selection whose `.saved` attachment file is missing or whose length differs from the recorded size.
    static func missingFiles(transaction: Transaction, mediaBox: MediaBox, messageIds: [MessageId]) -> Set<MessageId> {
        var missing = Set<MessageId>()
        for id in messageIds {
            guard let record = SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: id) else {
                continue
            }
            for attachment in record.attachments where attachment.state == SoftgramChatLocalCopyAttachment.Status.saved.rawValue {
                let path = SoftgramChatLocalCopyMedia.attachmentPath(mediaBox: mediaBox, id: id, descriptorIndex: attachment.descriptorIndex)
                let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value
                if size != attachment.savedBytes {
                    missing.insert(id)
                    break
                }
            }
        }
        return missing
    }
}

// MARK: - Executor seam

/// Side effects of the flow. Production: `SoftgramDeleteForCompanionAccountExecutor`; tests inject a fake.
protocol SoftgramDeleteForCompanionExecutor: AnyObject {
    /// Writes the (already effective) policy; completes when stored.
    func applyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError>
    /// Downloads, captures and copies the selection into the local copy, waits until no attachment is pending (or a
    /// timeout) and emits ONE settled verdict (`.durable` or `.notDurable`), then completes.
    func preserveCopy(peerId: PeerId, messageIds: [MessageId], policy: SoftgramChatLocalCopyPolicy) -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError>
    /// Stage 4 preparation: snapshot + atomic enqueue of delete-for-everyone. THE server-side step.
    func prepareDeletion(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError>
    /// Persisted stage 4 status of a queued operation, updated live.
    func deletionStatus(operationId: String) -> Signal<ShadowDeletionStatus?, NoError>
    /// Step I (pooled flow): makes everything ready for the deletion without enabling a copy: downloads attachments that
    /// are not on the device yet (best effort), and, only when the peer already has an enabled local copy, copies the
    /// selection into it under the copy's own settings. Emits ONE verdict and completes. The pool record itself is written
    /// by the server step (stage 4 preparation; for a secret chat `prepareDeletion`).
    func preservePool(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError>
}

extension SoftgramDeleteForCompanionExecutor {
    func preservePool(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> {
        return .single(.durable)
    }
}

/// The server step of the flow: `executor.prepareDeletion`, then (cloud chats) the observation of the stage 4 status until
/// a terminal phase. Shared by the policy flow and the pooled flow (step I).
private func softgramDeleteForCompanionDeletionPhases(executor: SoftgramDeleteForCompanionExecutor, peerId: PeerId, ids: [MessageId]) -> Signal<SoftgramDeleteForCompanion.Phase, NoError> {
    typealias Phase = SoftgramDeleteForCompanion.Phase
    let total = ids.count
    return Signal { subscriber in
        let preparation = MetaDisposable()
        let observation = MetaDisposable()
        let lock = NSLock()
        var outcome = false
        preparation.set(executor.prepareDeletion(peerId: peerId, messageIds: ids).start(next: { state in
            switch state {
            case let .queued(operationId):
                lock.lock(); outcome = true; lock.unlock()
                if peerId.namespace == Namespaces.Peer.SecretChat {
                    // Step G: a secret chat's delete for everyone is a local secret-chat operation, applied locally at
                    // once; there is no stage 4 status to observe. The copy was verified durable before it was queued.
                    subscriber.putNext(.completed(operationId: operationId))
                    subscriber.putCompletion()
                    return
                }
                subscriber.putNext(SoftgramDeleteForCompanion.phase(preparation: state, total: total))
                observation.set(executor.deletionStatus(operationId: operationId).start(next: { status in
                    let phase = SoftgramDeleteForCompanion.phase(status: status, operationId: operationId, total: total)
                    subscriber.putNext(phase)
                    if phase.isTerminal {
                        subscriber.putCompletion()
                    }
                }))
            case .failed:
                lock.lock(); outcome = true; lock.unlock()
                subscriber.putNext(SoftgramDeleteForCompanion.phase(preparation: state, total: total))
                subscriber.putCompletion()
            case .preparing, .committing:
                subscriber.putNext(SoftgramDeleteForCompanion.phase(preparation: state, total: total))
            }
        }, completed: {
            lock.lock(); let finished = outcome; lock.unlock()
            if !finished {
                subscriber.putNext(.failed(.preparationFailed(reason: "The preparation stopped before the deletion was queued. Nothing was deleted.")))
                subscriber.putCompletion()
            }
        }))
        return ActionDisposable {
            preparation.dispose()
            observation.dispose()
        }
    }
}

/// The orchestration state machine: applyPolicy -> preserveCopy (durable?) -> [server gate] -> prepareDeletion ->
/// deletion status until confirmed/failed. Emits phases in order and completes after a terminal phase. Disposing
/// before the stage 4 commit cancels without deleting; after the commit the deletion continues durably (the stage 4
/// executor owns it) and only the observation stops.
func softgramRunDeleteForCompanion(executor: SoftgramDeleteForCompanionExecutor, peerId: PeerId, messageIds: [MessageId], policy: SoftgramChatLocalCopyPolicy, serverDeleteEnabled: Bool) -> Signal<SoftgramDeleteForCompanion.Phase, NoError> {
    typealias Phase = SoftgramDeleteForCompanion.Phase
    let ids = messageIds.sorted()
    guard !ids.isEmpty, Set(ids).count == ids.count,
          SoftgramDeleteForCompanion.isEligibleSelection(peerId: peerId, messageIds: ids) else {
        return .single(.failed(.notEligible))
    }
    let effective = SoftgramDeleteForCompanion.effectivePolicy(policy)

    let deletion = softgramDeleteForCompanionDeletionPhases(executor: executor, peerId: peerId, ids: ids)

    let afterCopy: (SoftgramDeleteForCompanion.CopyVerdict) -> Signal<Phase, NoError> = { verdict in
        switch verdict {
        case .durable:
            if serverDeleteEnabled {
                return .single(.copyDurable) |> then(deletion)
            } else {
                return .single(.copyDurable) |> then(.single(.previewFinished))
            }
        case .pending:
            return .single(.failed(.copyNotDurable(.timedOut)))
        case let .notDurable(problem):
            return .single(.failed(.copyNotDurable(problem)))
        }
    }

    let apply: Signal<Phase, NoError> = executor.applyPolicy(peerId: peerId, policy: effective)
    |> mapToSignal { _ -> Signal<Phase, NoError> in
        // Never emits: applyPolicy only completes.
    }

    let preserve: Signal<Phase, NoError> = executor.preserveCopy(peerId: peerId, messageIds: ids, policy: effective)
    |> take(1)
    |> mapToSignal(afterCopy)

    let preserveOrTimeout: Signal<Phase, NoError> = deferred {
        let received = Atomic<Bool>(value: false)
        return (preserve |> map { phase -> Phase in
            let _ = received.swap(true)
            return phase
        })
        |> then(deferred {
            // A preserveCopy that completes without a verdict never leads to a deletion.
            return received.with { $0 } ? .complete() : .single(.failed(.copyNotDurable(.timedOut)))
        })
    }

    return .single(.applyingPolicy)
    |> then(apply)
    |> then(.single(.preservingCopy))
    |> then(preserveOrTimeout)
}

/// Step I: "Delete for companion" without a settings screen and without enabling a copy. Flow: `.preservingCopy`
/// (downloads + the peer's existing copy, if any) -> `.copyDurable` -> [server gate] -> the same server step as the policy
/// flow (stage 4 preparation for cloud chats, which also writes the pool record; for a secret chat the pool record is
/// written, forced regardless of the global switch, and the delete-for-everyone queued). Without the server gate the flow
/// ends with `.previewFinished`. A selection that is not eligible emits exactly `.failed(.notEligible)`.
func softgramRunDeleteForCompanionPooled(executor: SoftgramDeleteForCompanionExecutor, peerId: PeerId, messageIds: [MessageId], serverDeleteEnabled: Bool) -> Signal<SoftgramDeleteForCompanion.Phase, NoError> {
    typealias Phase = SoftgramDeleteForCompanion.Phase
    let ids = messageIds.sorted()
    guard !ids.isEmpty, Set(ids).count == ids.count,
          SoftgramDeleteForCompanion.isEligibleSelection(peerId: peerId, messageIds: ids) else {
        return .single(.failed(.notEligible))
    }
    let deletion = softgramDeleteForCompanionDeletionPhases(executor: executor, peerId: peerId, ids: ids)
    let afterCopy: (SoftgramDeleteForCompanion.CopyVerdict) -> Signal<Phase, NoError> = { verdict in
        switch verdict {
        case .durable:
            if serverDeleteEnabled {
                return .single(.copyDurable) |> then(deletion)
            } else {
                return .single(.copyDurable) |> then(.single(.previewFinished))
            }
        case .pending:
            return .single(.failed(.copyNotDurable(.timedOut)))
        case let .notDurable(problem):
            return .single(.failed(.copyNotDurable(problem)))
        }
    }
    let preserve: Signal<Phase, NoError> = executor.preservePool(peerId: peerId, messageIds: ids)
    |> take(1)
    |> mapToSignal(afterCopy)
    let guarded: Signal<Phase, NoError> = deferred {
        let received = Atomic<Bool>(value: false)
        return (preserve |> map { phase -> Phase in
            let _ = received.swap(true)
            return phase
        })
        |> then(deferred {
            return received.with { $0 } ? .complete() : .single(.failed(.copyNotDurable(.timedOut)))
        })
    }
    return .single(.preservingCopy) |> then(guarded)
}

// MARK: - Production executor

final class SoftgramDeleteForCompanionAccountExecutor: SoftgramDeleteForCompanionExecutor {
    private struct Download {
        let message: Message
        let media: Media
        let resource: TelegramMediaResource
    }

    private let postbox: Postbox
    private let prepare: (PeerId, [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError>
    private let serverDeleteEnabled: () -> Bool
    private let downloadTimeout: Double
    private let settleTimeout: Double

    /// `prepare` is the stage 4 preparation (production: `TelegramEngine.Messages.prepareShadowDeletion`);
    /// `serverDeleteEnabled` the switch (production: `softgramDeleteForCompanionEnabled`).
    init(postbox: Postbox, prepare: @escaping (PeerId, [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError>, serverDeleteEnabled: @escaping () -> Bool = { softgramDeleteForCompanionEnabled }, downloadTimeout: Double = 120.0, settleTimeout: Double = 300.0) {
        self.postbox = postbox
        self.prepare = prepare
        self.serverDeleteEnabled = serverDeleteEnabled
        self.downloadTimeout = downloadTimeout
        self.settleTimeout = settleTimeout
    }

    func applyPolicy(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError> {
        return _internal_setChatLocalCopyPolicy(postbox: self.postbox, peerId: peerId, policy: policy)
    }

    private func download(peerId: PeerId, item: Download) -> Signal<Never, NoError> {
        let mediaBox = self.postbox.mediaBox
        if mediaBox.completedResourcePath(item.resource) != nil {
            return .complete()
        }
        let contentType: MediaResourceUserContentType
        if let file = item.media as? TelegramMediaFile {
            contentType = MediaResourceUserContentType(file: file)
        } else if item.media is TelegramMediaImage {
            contentType = .image
        } else {
            contentType = .other
        }
        let reference = MediaResourceReference.media(media: AnyMediaReference.message(message: MessageReference(item.message), media: item.media), resource: item.resource)
        let fetched = fetchedMediaResource(mediaBox: mediaBox, userLocation: .peer(peerId), userContentType: contentType, reference: reference)
        // A failed or timed-out download is not an error here: capture then records `.unavailable` and the verdict refuses.
        let signal = Signal<Never, NoError> { subscriber in
            return fetched.start(error: { _ in
                subscriber.putCompletion()
            }, completed: {
                subscriber.putCompletion()
            })
        }
        return signal |> timeout(self.downloadTimeout, queue: Queue.concurrentDefaultQueue(), alternate: .complete())
    }

    func preserveCopy(peerId: PeerId, messageIds: [MessageId], policy: SoftgramChatLocalCopyPolicy) -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> {
        let postbox = self.postbox
        let mediaBox = postbox.mediaBox
        let plan = postbox.transaction { transaction -> [Download] in
            let stored = SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId)
            var running = SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId).totalBytes
            var downloads: [Download] = []
            for id in messageIds {
                guard let message = transaction.getMessage(id), !SoftgramChatLocalCopyCapture.isProtected(message, transaction: transaction) else { continue }
                let isPinned = message.tags.contains(.pinned)
                guard stored.decideMessage(messageDate: message.timestamp, isPinned: isPinned) == .save else { continue }
                let record = SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: id)
                for (mediaIndex, media) in message.media.enumerated() {
                    guard SoftgramArchivedMedia(media) != nil, let kind = SoftgramChatLocalCopyAttachmentKind.classify(media), let primary = softgramArchivePrimaryResource(media) else { continue }
                    if record?.attachments.contains(where: { $0.mediaIndex == Int32(mediaIndex) && $0.state == SoftgramChatLocalCopyAttachment.Status.saved.rawValue }) == true {
                        continue
                    }
                    let expected = softgramArchiveExpectedResourceSizes([media])[primary.id].flatMap { $0 >= 0 ? $0 : nil }
                    if case .save = stored.decideAttachment(kind: kind, byteSize: expected, messageDate: message.timestamp, isPinned: isPinned, storedBytes: running) {
                        running = running.addingReportingOverflow(expected ?? 0).overflow ? Int64.max : running + (expected ?? 0)
                        if mediaBox.completedResourcePath(primary) == nil {
                            downloads.append(Download(message: message, media: media, resource: primary))
                        }
                    }
                }
            }
            return downloads
        }
        let downloads: Signal<Never, NoError> = plan |> mapToSignal { [weak self] items -> Signal<Never, NoError> in
            guard let self else { return .complete() }
            var chain: Signal<Never, NoError> = .complete()
            for item in items {
                chain = chain |> then(self.download(peerId: peerId, item: item))
            }
            return chain
        }
        let capture: Signal<Never, NoError> = postbox.transaction { transaction -> Void in
            softgramChatLocalCopyCapture(transaction: transaction, postbox: postbox, ids: messageIds)
            SoftgramChatLocalCopyCapture.retryAttachments(transaction: transaction, postbox: postbox, peerId: peerId, only: Set(messageIds))
        } |> ignoreValues
        let settle: Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> = postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyStore.metaKey(peerId))])
        |> mapToSignal { _ -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> in
            return postbox.transaction { transaction -> SoftgramDeleteForCompanion.CopyVerdict in
                let current = SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId)
                let candidates = SoftgramDeleteForCompanion.candidates(transaction: transaction, peerId: peerId, messageIds: messageIds)
                var copies: [MessageId: SoftgramChatLocalCopyMessage] = [:]
                for id in messageIds {
                    if let copy = SoftgramChatLocalCopyStore.message(transaction: transaction, id: id) {
                        copies[id] = copy
                    }
                }
                let missing = SoftgramDeleteForCompanion.missingFiles(transaction: transaction, mediaBox: mediaBox, messageIds: messageIds)
                return SoftgramDeleteForCompanion.copyVerdict(selected: messageIds, messages: candidates, policy: current, copies: copies, missingFiles: missing)
            }
        }
        |> filter { $0 != .pending }
        |> take(1)
        |> timeout(self.settleTimeout, queue: Queue.concurrentDefaultQueue(), alternate: .single(.notDurable(.timedOut)))

        return downloads
        |> then(capture)
        |> mapToSignal { _ -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> in
            // Never emits: downloads and capture only complete.
        }
        |> then(settle)
    }

    func preservePool(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> {
        let postbox = self.postbox
        let plan = postbox.transaction { transaction -> (policy: SoftgramChatLocalCopyPolicy?, downloads: [Download]) in
            let policy = SoftgramChatLocalCopyStore.enabledPolicy(transaction: transaction, peerId: peerId)
            var downloads: [Download] = []
            // A secret chat keeps no server history: whatever media is not on the device now is lost with the message, so
            // everything is fetched first (best effort; a failure leaves the attachment marked incomplete in the pool).
            // Cloud chats are downloaded by the stage 4 preparation.
            if peerId.namespace == Namespaces.Peer.SecretChat {
                for id in messageIds {
                    guard let message = transaction.getMessage(id) else { continue }
                    for media in message.media {
                        guard SoftgramArchivedMedia(media) != nil, let primary = softgramArchivePrimaryResource(media), postbox.mediaBox.completedResourcePath(primary) == nil else { continue }
                        downloads.append(Download(message: message, media: media, resource: primary))
                    }
                }
            }
            return (policy, downloads)
        }
        return plan |> mapToSignal { [weak self] prepared -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> in
            guard let self else { return .single(.notDurable(.timedOut)) }
            let policy = prepared.policy
            let items = prepared.downloads
            var chain: Signal<Never, NoError> = .complete()
            for item in items {
                chain = chain |> then(self.download(peerId: peerId, item: item))
            }
            let rest: Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError>
            if let policy {
                rest = self.preserveCopy(peerId: peerId, messageIds: messageIds, policy: policy)
            } else {
                rest = .single(.durable)
            }
            return chain
            |> mapToSignal { _ -> Signal<SoftgramDeleteForCompanion.CopyVerdict, NoError> in
                // Never emits: downloads only complete.
            }
            |> then(rest)
        }
    }

    func prepareDeletion(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError> {
        // Second, independent gate: the server-side step is unreachable unless the switch is `.on`.
        guard self.serverDeleteEnabled() else {
            return .single(.failed(reason: SoftgramDeleteForCompanion.disabledReason))
        }
        if peerId.namespace == Namespaces.Peer.SecretChat {
            // Step G: no stage 4 snapshot/outbox for secret chats. The messages are already in the local copy (verified by
            // the flow); the secret-chat "delete for everyone" operation is queued and the messages leave the history.
            let postbox = self.postbox
            return postbox.transaction { transaction -> SoftgramShadowDeletionPreparationState in
                // Step I: the pool always gets the messages here (explicit user action: not gated by the global switch), the
                // per-chat copy too when there is one; then the delete for everyone is queued and applied locally.
                SoftgramSecretChatCopyPreservation.preserve(transaction: transaction, postbox: postbox, ids: messageIds, forcePool: true)
                deleteMessagesInteractively(transaction: transaction, stateManager: nil, postbox: postbox, messageIds: messageIds, type: .forEveryone, removeIfPossiblyDelivered: false)
                return .queued(operationId: "secret.\(UUID().uuidString)")
            }
        }
        return self.prepare(peerId, messageIds)
    }

    func deletionStatus(operationId: String) -> Signal<ShadowDeletionStatus?, NoError> {
        return _internal_observeShadowDeletion(postbox: self.postbox, operationId: operationId)
    }
}

// MARK: - Engine accessors

public extension TelegramEngine.Messages {
    /// Live-at-call-time estimate input for the confirm screen (selected messages that still exist + copy total).
    func deleteForCompanionEstimateInput(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramDeleteForCompanion.EstimateInput, NoError> {
        return self.account.postbox.transaction { transaction -> SoftgramDeleteForCompanion.EstimateInput in
            let messages = SoftgramDeleteForCompanion.candidates(transaction: transaction, peerId: peerId, messageIds: messageIds.sorted())
            let stored = SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId).totalBytes
            return SoftgramDeleteForCompanion.EstimateInput(messages: messages, storedBytes: stored)
        }
    }

    /// Runs the whole flow for the confirmed `policy`. The server step runs only when
    /// `softgramDeleteForCompanionAvailability == .on`; with any other value the flow ends with `.previewFinished`
    /// after the copy is verified.
    func deleteMessagesForCompanion(peerId: PeerId, messageIds: [MessageId], policy: SoftgramChatLocalCopyPolicy) -> Signal<SoftgramDeleteForCompanion.Phase, NoError> {
        let executor = SoftgramDeleteForCompanionAccountExecutor(postbox: self.account.postbox, prepare: { [weak self] peerId, messageIds in
            guard let self else {
                return .single(.failed(reason: SoftgramDeleteForCompanion.disabledReason))
            }
            return self.prepareShadowDeletion(peerId: peerId, messageIds: messageIds)
        })
        return softgramRunDeleteForCompanion(executor: executor, peerId: peerId, messageIds: messageIds, policy: policy, serverDeleteEnabled: softgramDeleteForCompanionEnabled)
    }

    /// Step I: the user-facing flow. No settings screen and no policy change: the messages are saved in the general pool
    /// (and in the chat's local copy when it has one), then deleted for everyone. Same gate as `deleteMessagesForCompanion`.
    func deleteMessagesForCompanion(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramDeleteForCompanion.Phase, NoError> {
        let executor = SoftgramDeleteForCompanionAccountExecutor(postbox: self.account.postbox, prepare: { [weak self] peerId, messageIds in
            guard let self else {
                return .single(.failed(reason: SoftgramDeleteForCompanion.disabledReason))
            }
            return self.prepareShadowDeletion(peerId: peerId, messageIds: messageIds)
        })
        return softgramRunDeleteForCompanionPooled(executor: executor, peerId: peerId, messageIds: messageIds, serverDeleteEnabled: softgramDeleteForCompanionEnabled)
    }

    /// Phase of an already queued operation (e.g. after a restart), from its persisted stage 4 status.
    func deleteForCompanionPhase(operationId: String, total: Int) -> Signal<SoftgramDeleteForCompanion.Phase, NoError> {
        return _internal_observeShadowDeletion(postbox: self.account.postbox, operationId: operationId)
        |> map { status in
            return SoftgramDeleteForCompanion.phase(status: status, operationId: operationId, total: total)
        }
    }

    /// Restart classification of an operation id from the stage 4 journal and status.
    func deleteForCompanionResumeState(operationId: String) -> Signal<SoftgramDeleteForCompanion.ResumeState, NoError> {
        return self.account.postbox.transaction { transaction -> SoftgramDeleteForCompanion.ResumeState in
            let journal = (SoftgramDeletionJournal.read(transaction: transaction) ?? []).contains { $0.operationId == operationId }
            let status = ShadowDeletionTracking.read(transaction: transaction, id: operationId)
            return SoftgramDeleteForCompanion.resumeState(journalHasOperation: journal, status: status)
        }
    }
}
