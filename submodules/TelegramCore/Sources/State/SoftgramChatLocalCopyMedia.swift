import Foundation
import Postbox
import SwiftSignalKit

/// Step L: new saves go through the shared content-addressed pool (`SoftgramMediaPool`): the bytes are stored once per
/// distinct content and `att-<descriptorIndex>` is a hard link to the pool file (no extra disk), so every reader of the
/// old path keeps working. Records of such attachments carry `poolHash`/`poolLength`; records without them are the
/// legacy per-message files and stay valid exactly as before.
/// Durable attachment copies of the local copy. Files live in `<mediaBox.basePath>-shadow-copy/<peer>/<ns>_<id>/att-<descriptorIndex>`,
/// outside the old archive root, so archive inventory, cleanup and eviction never see them. Flow: hard-link stage on the
/// MediaBox data queue (before a queued purge can unlink the cache file), copy on a background queue, fsync of files and
/// directories, validate lengths, then one transaction binds the result to the record and the ledger.
enum SoftgramChatLocalCopyMedia {
    struct Item {
        let descriptorIndex: Int32
        let kind: SoftgramChatLocalCopyAttachmentKind
        let resource: TelegramMediaResource
        let expectedSize: Int64?
    }

    private enum Outcome {
        case saved(Int64, String?)
        case unavailable
        case lowSpace
    }

    private static let copyQueue = Queue(name: "SoftgramChatLocalCopyMedia")
    private static let lock = NSLock()
    private static var inFlight = Set<String>()

    static func isInFlight(_ attemptId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return inFlight.contains(attemptId)
    }

    static func root(mediaBox: MediaBox) -> String {
        return mediaBox.basePath + "-shadow-copy"
    }

    static func messageDirectory(mediaBox: MediaBox, id: MessageId) -> String {
        return root(mediaBox: mediaBox) + "/\(id.peerId.toInt64())/\(id.namespace)_\(id.id)"
    }

    static func attachmentPath(mediaBox: MediaBox, id: MessageId, descriptorIndex: Int32) -> String {
        return messageDirectory(mediaBox: mediaBox, id: id) + "/att-\(descriptorIndex)"
    }

    private static func sync(path: String) {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return }
        if fcntl(descriptor, F_FULLFSYNC) != 0 {
            _ = fsync(descriptor)
        }
        close(descriptor)
    }

    /// Where the bytes of a saved attachment are read from: the pool file when the record references one and it exists,
    /// else the legacy per-message path.
    static func resolvedPath(mediaBox: MediaBox, id: MessageId, attachment: SoftgramChatLocalCopyAttachmentRecord) -> String {
        if let hash = attachment.poolHash, SoftgramMediaPool.isValidHash(hash) {
            let path = SoftgramMediaPool.blobPath(mediaBox: mediaBox, hash: hash)
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return attachmentPath(mediaBox: mediaBox, id: id, descriptorIndex: attachment.descriptorIndex)
    }

    static func schedule(postbox: Postbox, messageId: MessageId, attemptId: String, items: [Item], messageDate: Int32) {
        lock.lock(); inFlight.insert(attemptId); lock.unlock()
        let mediaBox = postbox.mediaBox
        SoftgramMediaPool.scheduleReconcile(postbox: postbox)
        let peerDirectory = root(mediaBox: mediaBox) + "/\(messageId.peerId.toInt64())"
        let stage = peerDirectory + "/.stage-" + attemptId
        // The queue is the MediaBox data queue so that the hard links are taken before any purge queued later runs.
        mediaBox.dataQueue.async {
            var outcomes: [Int32: Outcome] = [:]
            var staged: [(item: Item, path: String, size: Int64)] = []
            do {
                try FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                for item in items { outcomes[item.descriptorIndex] = .unavailable }
                finish(postbox: postbox, messageId: messageId, attemptId: attemptId, stage: stage, outcomes: outcomes)
                return
            }
            for item in items {
                guard let reader = mediaBox.openCompleteResourceForShadow(item.resource.id) else {
                    outcomes[item.descriptorIndex] = .unavailable
                    continue
                }
                let size = reader.contentSize
                if let expected = item.expectedSize, expected != size {
                    outcomes[item.descriptorIndex] = .unavailable
                    continue
                }
                let path = stage + "/att-\(item.descriptorIndex)"
                if mediaBox.stageCompleteResourceForShadow(item.resource.id, stagedPath: path, requireEncryption: false) {
                    staged.append((item, path, size))
                } else {
                    outcomes[item.descriptorIndex] = .unavailable
                }
            }
            copyQueue.async {
                var heldHashes: [String] = []
                let directory = messageDirectory(mediaBox: mediaBox, id: messageId)
                try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for entry in staged {
                    defer { try? FileManager.default.removeItem(atPath: entry.path) }
                    let destination = attachmentPath(mediaBox: mediaBox, id: messageId, descriptorIndex: entry.item.descriptorIndex)
                    // Pool first: hashing the staged link is cheap and a file already in the pool costs no space and no copy.
                    let placement = SoftgramMediaPool.place(mediaBox: mediaBox, stagedPath: entry.path, hasSpace: { length in
                        // Free-space check for NEW bytes only: the copy plus the reserve must fit.
                        if let free = SoftgramChatLocalCopySpaceProbe.freeBytes(path: mediaBox.basePath), free < length.addingReportingOverflow(SoftgramChatLocalCopySpaceProbe.reserveBytes).partialValue {
                            return false
                        }
                        return true
                    })
                    switch placement {
                    case .lowSpace:
                        outcomes[entry.item.descriptorIndex] = .lowSpace
                    case let .placed(hash, length, _):
                        heldHashes.append(hash)
                        if length == entry.size, SoftgramMediaPool.linkBlob(mediaBox: mediaBox, hash: hash, to: destination) {
                            outcomes[entry.item.descriptorIndex] = .saved(length, hash)
                        } else {
                            try? FileManager.default.removeItem(atPath: destination)
                            outcomes[entry.item.descriptorIndex] = .unavailable
                        }
                    case .failed:
                        // The pool is unusable (directory, hashing): fall back to the legacy per-message file.
                        if let free = SoftgramChatLocalCopySpaceProbe.freeBytes(path: mediaBox.basePath), free < entry.size.addingReportingOverflow(SoftgramChatLocalCopySpaceProbe.reserveBytes).partialValue {
                            outcomes[entry.item.descriptorIndex] = .lowSpace
                            continue
                        }
                        if mediaBox.finishShadowResource(stagedPath: entry.path, destinationPath: destination, requireEncryption: false),
                           let stored = mediaBox.shadowResourceContentSize(path: destination), stored == entry.size {
                            sync(path: destination)
                            outcomes[entry.item.descriptorIndex] = .saved(stored, nil)
                        } else {
                            try? FileManager.default.removeItem(atPath: destination)
                            outcomes[entry.item.descriptorIndex] = .unavailable
                        }
                    }
                }
                sync(path: directory)
                sync(path: peerDirectory)
                finish(postbox: postbox, messageId: messageId, attemptId: attemptId, stage: stage, outcomes: outcomes, heldHashes: heldHashes)
            }
        }
    }

    private static func finish(postbox: Postbox, messageId: MessageId, attemptId: String, stage: String, outcomes: [Int32: Outcome], heldHashes: [String] = []) {
        try? FileManager.default.removeItem(atPath: stage)
        let mediaBox = postbox.mediaBox
        let _ = (postbox.transaction { transaction -> Void in
            let peerId = messageId.peerId
            guard var record = SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: messageId) else {
                // The record is gone (user cleanup): nothing may keep its bytes.
                try? FileManager.default.removeItem(atPath: messageDirectory(mediaBox: mediaBox, id: messageId))
                return
            }
            guard record.pendingAttemptId == attemptId else {
                // Superseded by a retry, which owns the same file names.
                return
            }
            let policy = SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId)
            var total = SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId).totalBytes
            var statusEvent: SoftgramChatLocalCopySpaceStatus.Reason?
            var savedAny = false
            for index in 0 ..< record.attachments.count where record.attachments[index].state == SoftgramChatLocalCopyAttachment.Status.pending.rawValue {
                let attachment = record.attachments[index]
                guard let kind = SoftgramChatLocalCopyAttachmentKind(rawValue: attachment.kind) else { continue }
                switch outcomes[attachment.descriptorIndex] ?? .unavailable {
                case let .saved(size, hash):
                    var overLimit = false
                    if case let .bytes(limit) = policy.limit, !(record.isPinned && policy.pinnedOverride) {
                        overLimit = total.addingReportingOverflow(size).overflow || total + size > limit
                    }
                    if overLimit {
                        try? FileManager.default.removeItem(atPath: attachmentPath(mediaBox: mediaBox, id: messageId, descriptorIndex: attachment.descriptorIndex))
                        record.attachments[index].state = SoftgramChatLocalCopyAttachment.Status.skippedSizeLimit.rawValue
                        statusEvent = .sizeLimitReached
                    } else {
                        record.attachments[index].state = SoftgramChatLocalCopyAttachment.Status.saved.rawValue
                        record.attachments[index].savedBytes = size
                        if let hash {
                            // Add-ref-before-publish: the reference is added in the transaction that binds the record.
                            record.attachments[index].poolHash = hash
                            record.attachments[index].poolLength = size
                            SoftgramMediaPool.addRef(transaction: transaction, hash: hash, length: size)
                            SoftgramMediaPool.adjustPeer(transaction: transaction, peerId: peerId, files: 1, bytes: size)
                        }
                        total += size
                        savedAny = true
                        SoftgramChatLocalCopyStore.adjustLedger(transaction: transaction, peerId: peerId) { $0.adjust(kind: kind, bytes: size) }
                    }
                case .unavailable:
                    record.attachments[index].state = SoftgramChatLocalCopyAttachment.Status.unavailable.rawValue
                case .lowSpace:
                    record.attachments[index].state = SoftgramChatLocalCopyAttachment.Status.skippedLowSpace.rawValue
                    statusEvent = .lowDeviceSpace
                }
            }
            record.pendingAttemptId = nil
            SoftgramChatLocalCopyStore.writeRecord(transaction: transaction, record: record, isNew: false)
            if let statusEvent {
                SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: statusEvent)
            } else if savedAny, SoftgramChatLocalCopyStore.spaceStatus(transaction: transaction, peerId: peerId).reason == .lowDeviceSpace {
                SoftgramChatLocalCopyStore.setSpaceStatus(transaction: transaction, peerId: peerId, reason: nil)
            }
        }).start(completed: {
            lock.lock(); inFlight.remove(attemptId); lock.unlock()
            // Unreferenced blobs (record gone, superseded, over the limit) are collected after the commit.
            SoftgramMediaPool.finishHolds(postbox: postbox, hashes: heldHashes)
        })
    }
}
