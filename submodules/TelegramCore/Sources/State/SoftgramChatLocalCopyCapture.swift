import Foundation
import Postbox
import SwiftSignalKit

// Step C1: capture of new messages into a peer's continuous local copy. See docs/contracts/step-c1-chat-local-copy-capture.md.
//
// One entry point, called inside the transaction that wrote the messages. A peer without an enabled copy costs one
// item-cache key lookup per distinct peer per call. A message is never removed from the copy because it is deleted
// (locally or remotely) or because recording is turned off; nothing in this file deletes a record.

enum SoftgramChatLocalCopyCapture {
    private static func isEligible(_ id: MessageId) -> Bool {
        switch id.namespace {
        case Namespaces.Message.Cloud:
            return true
        case Namespaces.Message.SecretIncoming, Namespaces.Message.Local:
            // Decrypted secret-chat messages are ordinary Postbox messages of the secret peer. A Local-namespace message
            // of any other chat is a pending outgoing one whose id changes on delivery: captured once it has its Cloud id.
            return id.peerId.namespace == Namespaces.Peer.SecretChat
        default:
            return false
        }
    }

    static func capture(transaction: Transaction, postbox: Postbox, ids: [MessageId]) {
        var policies: [PeerId: SoftgramChatLocalCopyPolicy?] = [:]
        var seen = Set<MessageId>()
        for id in ids where self.isEligible(id) && seen.insert(id).inserted {
            let policy: SoftgramChatLocalCopyPolicy?
            if let cached = policies[id.peerId] {
                policy = cached
            } else {
                policy = SoftgramChatLocalCopyStore.enabledPolicy(transaction: transaction, peerId: id.peerId)
                policies[id.peerId] = .some(policy)
            }
            guard let policy, let message = transaction.getMessage(id) else {
                continue
            }
            self.captureOne(transaction: transaction, postbox: postbox, message: message, policy: policy)
        }
    }

    static func isProtected(_ message: Message, transaction: Transaction) -> Bool {
        if message.flags.contains(.CopyProtected) || message.attributes.contains(where: { $0 is RestrictedContentMessageAttribute }) {
            return true
        }
        if let peer = transaction.getPeer(message.id.peerId), peer.isCopyProtectionEnabled {
            return true
        }
        return false
    }

    private static func state(_ value: SoftgramChatLocalCopyAttachment.Status) -> String {
        return value.rawValue
    }

    private static func captureOne(transaction: Transaction, postbox: Postbox, message: Message, policy: SoftgramChatLocalCopyPolicy) {
        guard !message.flags.contains(.Unsent), !message.flags.contains(.Sending), !message.flags.contains(.Failed),
              !self.isProtected(message, transaction: transaction) else {
            return
        }
        let isPinned = message.tags.contains(.pinned)
        guard policy.decideMessage(messageDate: message.timestamp, isPinned: isPinned) == .save else {
            return
        }
        let peerId = message.id.peerId
        if var record = SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: message.id) {
            self.refreshEdited(transaction: transaction, record: &record, message: message)
            return
        }

        let ledger = SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId)
        var running = ledger.totalBytes
        var attachments: [SoftgramChatLocalCopyAttachmentRecord] = []
        var pending: [SoftgramChatLocalCopyMedia.Item] = []
        var event: SoftgramChatLocalCopySpaceStatus.Reason?
        var descriptorIndex: Int32 = 0
        for (mediaIndex, media) in message.media.enumerated() {
            let isDescribed = SoftgramArchivedMedia(media) != nil
            defer { if isDescribed { descriptorIndex += 1 } }
            guard isDescribed, let kind = SoftgramChatLocalCopyAttachmentKind.classify(media), let primary = softgramArchivePrimaryResource(media) else {
                continue
            }
            let expected = softgramArchiveExpectedResourceSizes([media])[primary.id].flatMap { $0 >= 0 ? $0 : nil }
            var attachment = SoftgramChatLocalCopyAttachmentRecord(descriptorIndex: descriptorIndex, mediaIndex: Int32(mediaIndex), kind: kind.rawValue, state: self.state(.pending), savedBytes: 0, expectedSize: expected)
            switch policy.decideAttachment(kind: kind, byteSize: expected, messageDate: message.timestamp, isPinned: isPinned, storedBytes: running) {
            case .save:
                running = running.addingReportingOverflow(expected ?? 0).overflow ? Int64.max : running + (expected ?? 0)
                pending.append(SoftgramChatLocalCopyMedia.Item(descriptorIndex: descriptorIndex, kind: kind, resource: primary, expectedSize: expected))
            case .skip(.sizeLimitReached):
                attachment.state = self.state(.skippedSizeLimit)
                event = .sizeLimitReached
            case .skip:
                attachment.state = self.state(.skippedKindDisabled)
            }
            attachments.append(attachment)
        }

        let attemptId = pending.isEmpty ? nil : UUID().uuidString
        var record = SoftgramChatLocalCopyRecord(message: SoftgramArchivedMessage(message: message, authorIdFallback: transaction.getMessageAuthorId(message.id)), attachments: attachments, textBytes: 0, editDate: SoftgramMessageArchive.editTimestamp(message.attributes), isPinned: isPinned, pendingAttemptId: attemptId)
        record.textBytes = Int64(SoftgramMessageArchive.encodeRecords([record]).data.count)
        SoftgramChatLocalCopyStore.writeRecord(transaction: transaction, record: record, isNew: true)
        SoftgramChatLocalCopyStore.adjustLedger(transaction: transaction, peerId: peerId) { $0.adjust(textBytes: record.textBytes) }
        if let event {
            SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: event)
        }
        if let attemptId {
            SoftgramChatLocalCopyMedia.schedule(postbox: postbox, messageId: message.id, attemptId: attemptId, items: pending, messageDate: message.timestamp)
        }
    }

    /// A later capture of an already copied message changes nothing, unless it carries a newer edit date with the same
    /// media: then text and metadata follow the edit (the previous versions are the edit-history feature's business).
    private static func refreshEdited(transaction: Transaction, record: inout SoftgramChatLocalCopyRecord, message: Message) {
        guard let newEdit = SoftgramMessageArchive.editTimestamp(message.attributes), newEdit > (record.editDate ?? 0) else {
            return
        }
        // "Same media" is judged on the authored content of the original descriptors, independent of saved/bound state.
        let storedDescriptors = (record.message.mediaDescriptors ?? []).compactMap { $0.decode() }
        guard softgramArchiveMediaContent(message.media.filter { SoftgramArchivedMedia($0) != nil }) == softgramArchiveMediaContent(storedDescriptors) else {
            return
        }
        let fresh = SoftgramArchivedMessage(message: message, authorIdFallback: transaction.getMessageAuthorId(message.id))
        // Keep the save state of the attachments (saved files, capture id, storage generation) and the original descriptors.
        let archived = fresh.refreshingText(from: record.message)
        // Step I: the version being replaced is kept as an earlier revision (dated when it was sent or last edited).
        SoftgramChatLocalCopyRevisions.append(transaction: transaction, previous: record.message, date: record.editDate ?? record.message.timestamp)
        let old = record.textBytes
        record.message = archived
        record.editDate = newEdit
        record.textBytes = Int64(SoftgramMessageArchive.encodeRecords([record]).data.count)
        SoftgramChatLocalCopyStore.writeRecord(transaction: transaction, record: record, isNew: false)
        let delta = record.textBytes - old
        if delta != 0 {
            SoftgramChatLocalCopyStore.adjustLedger(transaction: transaction, peerId: message.id.peerId) { $0.adjust(textBytes: delta) }
        }
    }

    /// Re-decides and re-schedules every attachment of the peer's copy that is not saved (unavailable, skipped by size
    /// limit or low space or a kind toggle, or pending from a previous process), with the current policy and from the
    /// descriptors stored in the record (the original message need not exist any more).
    /// `only` (step E) restricts the pass to those ids of the peer (in ascending id order); nil = the whole copy.
    static func retryAttachments(transaction: Transaction, postbox: Postbox, peerId: PeerId, only: Set<MessageId>? = nil) {
        guard let policy = SoftgramChatLocalCopyStore.enabledPolicy(transaction: transaction, peerId: peerId) else { return }
        var running = SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId).totalBytes
        let ids = only.map { $0.filter { $0.peerId == peerId }.sorted() } ?? SoftgramChatLocalCopyStore.messageIds(transaction: transaction, peerId: peerId)
        for id in ids {
            guard var record = SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: id) else { continue }
            if let attempt = record.pendingAttemptId, SoftgramChatLocalCopyMedia.isInFlight(attempt) { continue }
            let timestamp = record.message.timestamp
            guard policy.decideMessage(messageDate: timestamp, isPinned: record.isPinned) == .save else { continue }
            var pending: [SoftgramChatLocalCopyMedia.Item] = []
            var changed = record.pendingAttemptId != nil
            var event: SoftgramChatLocalCopySpaceStatus.Reason?
            let descriptors = record.message.mediaDescriptors ?? []
            for index in 0 ..< record.attachments.count {
                let current = record.attachments[index]
                guard current.state != SoftgramChatLocalCopyAttachment.Status.saved.rawValue,
                      let kind = SoftgramChatLocalCopyAttachmentKind(rawValue: current.kind),
                      Int(current.descriptorIndex) < descriptors.count,
                      let media = descriptors[Int(current.descriptorIndex)].decode(),
                      let primary = softgramArchivePrimaryResource(media) else { continue }
                switch policy.decideAttachment(kind: kind, byteSize: current.expectedSize, messageDate: timestamp, isPinned: record.isPinned, storedBytes: running) {
                case .save:
                    running = running.addingReportingOverflow(current.expectedSize ?? 0).overflow ? Int64.max : running + (current.expectedSize ?? 0)
                    pending.append(SoftgramChatLocalCopyMedia.Item(descriptorIndex: current.descriptorIndex, kind: kind, resource: primary, expectedSize: current.expectedSize))
                    record.attachments[index].state = SoftgramChatLocalCopyAttachment.Status.pending.rawValue
                case .skip(.sizeLimitReached):
                    record.attachments[index].state = SoftgramChatLocalCopyAttachment.Status.skippedSizeLimit.rawValue
                    event = .sizeLimitReached
                case .skip:
                    record.attachments[index].state = SoftgramChatLocalCopyAttachment.Status.skippedKindDisabled.rawValue
                }
                changed = true
            }
            guard changed else { continue }
            let attemptId = pending.isEmpty ? nil : UUID().uuidString
            record.pendingAttemptId = attemptId
            SoftgramChatLocalCopyStore.writeRecord(transaction: transaction, record: record, isNew: false)
            if let event {
                SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: event)
            }
            if let attemptId {
                SoftgramChatLocalCopyMedia.schedule(postbox: postbox, messageId: id, attemptId: attemptId, items: pending, messageDate: timestamp)
            }
        }
    }
}

/// Hook entry points. Cheap for peers without a copy.
func softgramChatLocalCopyCapture(transaction: Transaction, postbox: Postbox, ids: [MessageId]) {
    guard !ids.isEmpty else { return }
    SoftgramChatLocalCopyCapture.capture(transaction: transaction, postbox: postbox, ids: ids)
}

func softgramChatLocalCopyCapture(transaction: Transaction, postbox: Postbox, stored messages: [StoreMessage]) {
    guard !messages.isEmpty else { return }
    var ids: [MessageId] = []
    for message in messages {
        if case let .Id(id) = message.id {
            ids.append(id)
        }
    }
    softgramChatLocalCopyCapture(transaction: transaction, postbox: postbox, ids: ids)
}
