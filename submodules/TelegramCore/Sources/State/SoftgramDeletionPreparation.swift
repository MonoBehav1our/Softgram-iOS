import Foundation
import Darwin
import Postbox
import SwiftSignalKit

public enum SoftgramShadowDeletionPreparationState: Equatable {
    case preparing(completed: Int, total: Int)
    case committing
    case queued(operationId: String)
    case failed(reason: String)
}

/// The cancellation boundary is independent of UI delivery: after beginCommit the durable
/// operation finishes even when its subscriber disappears. Before it, no RPC can be enqueued.
final class SoftgramDeletionPreparationCancellation {
    private let lock = NSLock()
    private var cancelled = false
    private var committing = false

    func cancel() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.committing else { return false }
        self.cancelled = true
        return true
    }

    var isCancelled: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.cancelled
    }

    func beginCommit() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.cancelled, !self.committing else { return false }
        self.committing = true
        return true
    }
}

private final class SoftgramDeletionPreparationContext {
    private struct Resource {
        let resource: TelegramMediaResource
        let reference: MediaResourceReference
        let expectedSize: Int64?
        let directory: String
        let name: String
    }
    private struct Copy {
        let expected: SoftgramArchivedMessage
        let prepared: SoftgramArchivedMessage
        let directory: String?
        let destination: String?
    }

    private let account: Account
    private let peerId: PeerId
    private let messageIds: [MessageId]
    private let subscriber: Subscriber<SoftgramShadowDeletionPreparationState, NoError>
    private let queue = Queue(name: "SoftgramDeletionPreparation")
    private let operation = MetaDisposable()
    private let cancellation = SoftgramDeletionPreparationCancellation()
    private let operationId = UUID().uuidString
    private var copies: [Copy] = []
    private var resources: [Resource] = []
    private var staging: String?
    private var published: [SoftgramShadowMediaReference] = []
    // Step L: pooled files of this operation, per staged copy directory, and the blobs held until the commit resolved.
    private var poolEntries: [String: [SoftgramMediaPoolManifestEntry]] = [:]
    private var heldHashes: [String] = []
    private var terminal = false

    init(account: Account, peerId: PeerId, messageIds: [MessageId], subscriber: Subscriber<SoftgramShadowDeletionPreparationState, NoError>) {
        self.account = account
        self.peerId = peerId
        self.messageIds = messageIds
        self.subscriber = subscriber
    }

    func start() {
        let postbox = self.account.postbox
        SoftgramDeletionActiveOperations.begin(self.operationId)
        self.operation.set(postbox.transaction { transaction -> [Message]? in
            guard !self.messageIds.isEmpty, Set(self.messageIds).count == self.messageIds.count,
                  self.messageIds.allSatisfy({ $0.peerId == self.peerId && $0.namespace == Namespaces.Message.Cloud }),
                  self.peerId.namespace == Namespaces.Peer.CloudUser || self.peerId.namespace == Namespaces.Peer.CloudGroup || self.peerId.namespace == Namespaces.Peer.CloudChannel else { return nil }
            let archiveEntry = transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(self.peerId))
            let archived: [SoftgramArchivedMessage]
            if let archiveEntry {
                guard let decoded = SoftgramArchiveInventory.decodeRecords(SoftgramArchivedMessage.self, from: archiveEntry),
                      decoded.allSatisfy({ $0.id.peerId == self.peerId }) else { return nil }
                archived = decoded
            } else {
                archived = []
            }
            let selected = Set(self.messageIds)
            guard !archived.contains(where: { selected.contains($0.id) }) else { return nil }
            var messages: [Message] = []
            for id in self.messageIds {
                guard let message = transaction.getMessage(id),
                      SoftgramMessageArchive.allowsMessage(message, transaction: transaction, incomingOnly: false, allowEmptyText: !message.media.isEmpty),
                      !SoftgramMessageArchive.isSuppressed(id, transaction: transaction),
                      !ShadowDeletionTracking.isPending(transaction: transaction, id: id) else { return nil }
                messages.append(message)
            }
            // Ownership is durable before the first staged byte exists, so a crash can be recovered
            // without guessing that unassigned files are disposable.
            guard SoftgramDeletionJournal.begin(transaction: transaction, entry: SoftgramDeletionJournalEntry(operationId: self.operationId, peerId: self.peerId, messageIds: self.messageIds)) else { return nil }
            return messages
        }.start(next: { messages in
            self.queue.justDispatch {
                self.operation.set(nil)
                guard let messages else { self.fail("This selection cannot be safely preserved."); return }
                self.prepare(messages)
            }
        }))
    }

    func dispose() {
        guard self.cancellation.cancel() else { return }
        self.operation.dispose()
        self.queue.justDispatch { self.finishFailure(nil) }
    }

    private static func synchronizeDirectory(_ path: String) -> Bool {
        let descriptor = Darwin.open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        return Darwin.fsync(descriptor) == 0
    }

    private func freeBytes() -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: self.account.postbox.mediaBox.basePath),
              let size = (attributes[.systemFreeSize] as? NSNumber)?.int64Value, size >= 0 else { return nil }
        return size
    }

    private func prepare(_ messages: [Message]) {
        guard !self.cancellation.isCancelled else { self.finishFailure(nil); return }
        let root = self.account.postbox.mediaBox.basePath + "-shadow"
        let stage = root + "/.stage-delete-" + self.operationId
        do {
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            let attributes = try FileManager.default.attributesOfItem(atPath: root)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { self.fail("Archive storage is unavailable."); return }
            try FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            self.staging = stage
            for message in messages {
                let expected = SoftgramArchivedMessage(message: message)
                guard !expected.isMediaIncomplete, expected.mediaDescriptors?.count == message.media.count else {
                    self.fail("This message contains media that cannot be completely preserved."); return
                }
                let inline = Array((expected.metadata?.associatedMedia ?? [:]).values)
                let allMedia = message.media + inline
                for item in allMedia {
                    if let webpage = item as? TelegramMediaWebpage {
                        guard !softgramArchiveWebpageIsIncomplete(webpage) else { self.fail("The webpage cannot be completely preserved."); return }
                    } else if !(item is TelegramMediaImage || item is TelegramMediaFile) || softgramArchivePrimaryResource(item) == nil {
                        self.fail("This attachment cannot be completely preserved."); return
                    }
                }
                let graph = softgramArchiveMediaResources(allMedia)
                let sizes = softgramArchiveExpectedResourceSizes(allMedia)
                guard !sizes.values.contains(where: { $0 < 0 }) else { self.fail("The attachment size could not be verified."); return }
                let hasResources = !graph.isEmpty
                let directory = hasResources ? stage + "/" + String(self.copies.count) : nil
                if let directory { try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false) }
                let destination = hasResources ? root + "/\(message.id.peerId.toInt64())_\(message.id.namespace)_\(message.id.id).gen-" + self.operationId : nil
                let prepared = expected.withMediaRecords(expected.mediaDescriptors ?? [], incomplete: false, mediaStorageGeneration: hasResources ? self.operationId : nil)
                self.copies.append(Copy(expected: expected, prepared: prepared, directory: directory, destination: destination))
                for resource in graph {
                    guard let directory else { self.fail("Archive storage is unavailable."); return }
                    let owner = allMedia.first { item in softgramArchiveMediaResources([item]).contains { $0.id == resource.id } }
                    guard let owner else { self.fail("The attachment reference is unavailable."); return }
                    let reference: AnyMediaReference
                    if inline.contains(where: { $0 === owner }) {
                        reference = .customEmoji(media: owner)
                    } else {
                        reference = .message(message: MessageReference(message), media: owner)
                    }
                    let name = Data(resource.id.stringRepresentation.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
                    self.resources.append(Resource(resource: resource, reference: .media(media: reference, resource: resource), expectedSize: sizes[resource.id], directory: directory, name: name))
                }
            }
        } catch {
            self.fail("There is not enough writable space to prepare the local copy."); return
        }
        self.subscriber.putNext(.preparing(completed: 0, total: self.resources.count))
        self.copyResource(0)
    }

    private func copyResource(_ index: Int) {
        guard !self.cancellation.isCancelled else { self.finishFailure(nil); return }
        guard index < self.resources.count else { self.commit(); return }
        let resource = self.resources[index]
        let mediaBox = self.account.postbox.mediaBox
        var available = false
        mediaBox.dataQueue.sync {
            if let reader = mediaBox.openCompleteResourceForShadow(resource.resource.id) {
                available = resource.expectedSize.map { $0 == reader.contentSize } ?? true
            }
        }
        if available {
            self.copyAvailableResource(index)
        } else {
            self.operation.set(fetchedMediaResource(mediaBox: mediaBox, userLocation: .peer(self.peerId), userContentType: .other, reference: resource.reference, reportResultStatus: true).start(error: { _ in
                self.queue.justDispatch { self.fail("An attachment could not be downloaded. Nothing was deleted.") }
            }, completed: {
                self.queue.justDispatch {
                    self.operation.set(nil)
                    self.copyAvailableResource(index)
                }
            }))
        }
    }

    private func copyAvailableResource(_ index: Int) {
        guard !self.cancellation.isCancelled else { self.finishFailure(nil); return }
        let resource = self.resources[index]
        let mediaBox = self.account.postbox.mediaBox
        let source = resource.directory + "/source-" + UUID().uuidString
        let destination = resource.directory + "/" + resource.name
        var staged = false
        mediaBox.dataQueue.sync {
            guard let reader = mediaBox.openCompleteResourceForShadow(resource.resource.id), reader.contentSize >= 0,
                  resource.expectedSize.map({ $0 == reader.contentSize }) ?? true else { return }
            staged = mediaBox.stageCompleteResourceForShadow(resource.resource.id, stagedPath: source, requireEncryption: false)
        }
        defer { try? FileManager.default.removeItem(atPath: source) }
        guard staged else {
            self.fail("The attachment could not be safely copied. Nothing was deleted."); return
        }
        // Step L: only NEW bytes need free space; a file already in the pool is just linked.
        let placement = SoftgramMediaPool.place(mediaBox: mediaBox, stagedPath: source, hasSpace: { length in
            guard let free = self.freeBytes(), free > 16 * 1024 * 1024, length < free - 16 * 1024 * 1024 else { return false }
            return true
        })
        switch placement {
        case let .placed(hash, length, _):
            self.heldHashes.append(hash)
            guard SoftgramMediaPool.linkBlob(mediaBox: mediaBox, hash: hash, to: destination) else {
                self.fail("The attachment could not be safely copied. Nothing was deleted."); return
            }
            self.poolEntries[resource.directory, default: []].append(SoftgramMediaPoolManifestEntry(name: resource.name, hash: hash, length: length))
        case .lowSpace:
            self.fail("The attachment could not be safely copied. Nothing was deleted."); return
        case .failed:
            // The pool is unusable: private copy inside the generation directory, as before step L.
            guard let free = self.freeBytes(), free > 16 * 1024 * 1024, (resource.expectedSize ?? 0) < free - 16 * 1024 * 1024,
                  mediaBox.finishShadowResource(stagedPath: source, destinationPath: destination, requireEncryption: false) else {
                self.fail("The attachment could not be safely copied. Nothing was deleted."); return
            }
        }
        do {
            let file = try FileHandle(forUpdating: URL(fileURLWithPath: destination))
            defer { try? file.close() }
            try file.synchronize()
        } catch { self.fail("The saved attachment could not be made durable."); return }
        guard Self.synchronizeDirectory(resource.directory) else { self.fail("The saved attachment could not be made durable."); return }
        self.subscriber.putNext(.preparing(completed: index + 1, total: self.resources.count))
        self.queue.justDispatch { self.copyResource(index + 1) }
    }

    private func commit() {
        // UI cancellation also runs on main. deliverOnMainQueue delivers inline here,
        // so its cancel control is disabled before any commit work can begin.
        Queue.mainQueue().async {
            guard self.cancellation.beginCommit() else {
                self.queue.justDispatch { self.finishFailure(nil) }
                return
            }
            self.subscriber.putNext(.committing)
            self.queue.justDispatch { self.publishAndCommit() }
        }
    }

    private func publishAndCommit() {
        let postbox = self.account.postbox
        self.operation.set(postbox.transaction { transaction -> String? in
            for copy in self.copies {
                if let directory = copy.directory, let destination = copy.destination {
                    let entries = self.poolEntries[directory] ?? []
                    let ownerKey = (destination as NSString).lastPathComponent
                    let manifestWritten = entries.isEmpty || SoftgramMediaPool.writeManifest(mediaBox: postbox.mediaBox, ownerKey: ownerKey, entries: entries)
                    guard manifestWritten, !FileManager.default.fileExists(atPath: destination), rename(directory, destination) == 0 else {
                        if !entries.isEmpty { SoftgramMediaPool.removeManifestFile(mediaBox: postbox.mediaBox, ownerKey: ownerKey) }
                        _ = SoftgramArchiveCleanup.register(transaction: transaction, references: self.published)
                        return nil
                    }
                    if !entries.isEmpty { SoftgramMediaPool.addRefs(transaction: transaction, entries: entries) }
                    self.published.append(SoftgramShadowMediaReference(messageId: copy.expected.id, generation: self.operationId))
                }
            }
            let root = postbox.mediaBox.basePath + "-shadow"
            guard Self.synchronizeDirectory(root), let free = self.freeBytes(),
                  let id = softgramCommitPreparedShadowDeletion(transaction: transaction, postbox: postbox, peerId: self.peerId, expected: self.copies.map { $0.expected }, prepared: self.copies.map { $0.prepared }, freeBytes: free, operationId: self.operationId) else {
                _ = SoftgramArchiveCleanup.register(transaction: transaction, references: self.published)
                return nil
            }
            return id
        }.start(next: { id in
            self.queue.justDispatch {
                self.operation.set(nil)
                if let id {
                    self.terminal = true
                    self.releaseOwnership()
                    self.subscriber.putNext(.queued(operationId: id))
                    self.subscriber.putCompletion()
                } else {
                    self.fail("The message or storage changed during preparation. Nothing was deleted.")
                }
            }
        }))
    }

    private func fail(_ reason: String) {
        guard !self.terminal else { return }
        if self.published.isEmpty {
            self.finishFailure(reason)
        } else {
            self.operation.set(SoftgramArchiveCleanup.finish(postbox: self.account.postbox, references: self.published).start(completed: {
                self.queue.justDispatch { self.finishFailure(reason) }
            }))
        }
    }

    /// Removes this operation's staging and then its journal entry. If the unlink fails, the entry
    /// stays so recovery retries exactly these paths. The ownership lives until the transaction ran.
    private func releaseOwnership() {
        var removed = true
        if let staging = self.staging {
            try? FileManager.default.removeItem(atPath: staging)
            removed = (try? FileManager.default.attributesOfItem(atPath: staging)) == nil
        }
        let id = self.operationId
        let held = self.heldHashes
        self.heldHashes = []
        SoftgramMediaPool.endHolds(held)
        let mediaBox = self.account.postbox.mediaBox
        let _ = self.account.postbox.transaction { transaction -> Void in
            if removed { SoftgramDeletionJournal.end(transaction: transaction, operationId: id) }
            // Blobs of a failed or cancelled operation (no references) are unlinked now; committed ones stay.
            SoftgramMediaPool.collect(transaction: transaction, mediaBox: mediaBox, hashes: held)
        }.start(completed: {
            SoftgramDeletionActiveOperations.finish(id)
        })
    }

    private func finishFailure(_ reason: String?) {
        guard !self.terminal else { return }
        self.terminal = true
        self.operation.set(nil)
        self.releaseOwnership()
        if let reason { self.subscriber.putNext(.failed(reason: reason)) }
        self.subscriber.putCompletion()
    }
}

public extension TelegramEngine.Messages {
    func prepareShadowDeletion(peerId: PeerId, messageIds: [MessageId]) -> Signal<SoftgramShadowDeletionPreparationState, NoError> {
        return Signal { subscriber in
            let context = SoftgramDeletionPreparationContext(account: self.account, peerId: peerId, messageIds: messageIds, subscriber: subscriber)
            context.start()
            return ActionDisposable { context.dispose() }
        }
    }
}
