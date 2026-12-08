import Foundation
import CryptoKit
import Postbox
import SwiftSignalKit

/// A synthetic resource belongs to exactly one archived message generation. It is never
/// written back to Postbox: archive records keep their original, decodable media payload.
private final class SoftgramShadowResource: TelegramMediaResource {
    let id: MediaResourceId
    let size: Int64?

    init(id: MediaResourceId, size: Int64?) {
        self.id = id
        self.size = size
    }

    init(decoder: PostboxDecoder) {
        self.id = MediaResourceId(decoder.decodeStringForKey("id", orElse: ""))
        self.size = decoder.decodeOptionalInt64ForKey("size")
    }

    func encode(_ encoder: PostboxEncoder) {
        encoder.encodeString(self.id.stringRepresentation, forKey: "id")
        if let size = self.size { encoder.encodeInt64(size, forKey: "size") } else { encoder.encodeNil(forKey: "size") }
    }

    func isEqual(to other: MediaResource) -> Bool {
        guard let other = other as? SoftgramShadowResource else { return false }
        return self.id == other.id && self.size == other.size
    }
}

/// Original attachment descriptors, with legacy image/file payloads kept readable.
struct SoftgramArchivedMedia: Codable, Equatable {
    private let kind: Int32
    private let payload: Data

    init?(_ media: Media) {
        if media is TelegramMediaImage {
            self.kind = 0
        } else if media is TelegramMediaFile {
            self.kind = 1
        } else if media is TelegramMediaWebpage {
            self.kind = 2
        } else {
            return nil
        }
        self.payload = PostboxEncoder().encodeObjectToRawData(media).data
    }

    var hasValidPostboxPayload: Bool {
        return SoftgramArchiveInventory.validatePostboxObjectData(self.payload)
    }

    func decode() -> Media? {
        let decoder = PostboxDecoder(buffer: MemoryBuffer(data: self.payload))
        switch self.kind {
        case 0: return TelegramMediaImage(decoder: decoder)
        case 1: return TelegramMediaFile(decoder: decoder)
        case 2: return TelegramMediaWebpage(decoder: decoder)
        default: return nil
        }
    }
}

/// Only the attempt that is still attached to a snapshot can finish it. Older attempts
/// may finish after a replacement or a local deletion and must not change its status.
func softgramMediaCaptureMatches(currentAttempt: String?, completedAttempt: String) -> Bool {
    return currentAttempt == completedAttempt
}

func softgramMergedMediaIsIncomplete(hadRecords: Bool, wasIncomplete: Bool, captureIncomplete: Bool) -> Bool {
    // A previous partial capture with records may have missed other resources which the
    // current snapshot does not describe. Never claim that those older resources are complete.
    return captureIncomplete || (hadRecords && wasIncomplete)
}

enum SoftgramMediaCaptureTarget {
    case deleted
    case revision(String)
}

/// The attempt identity is checked in the same transaction that publishes its bytes.
private func softgramUpdateMediaCapture(transaction: Transaction, message: Message, target: SoftgramMediaCaptureTarget, attemptId: String, update: (SoftgramArchivedMessage) -> SoftgramArchivedMessage?) {
    guard !SoftgramMessageArchive.isSuppressed(message.id, transaction: transaction) else { return }
    switch target {
    case .deleted:
        let key = SoftgramMessageArchive.deletedKey(message.id.peerId)
        var records = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: key))
        guard let index = records.firstIndex(where: { $0.id == message.id }),
              softgramMediaCaptureMatches(currentAttempt: records[index].mediaCaptureId, completedAttempt: attemptId),
              let updated = update(records[index]) else { return }
        records[index] = updated
        transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(records))
        SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: message.id.peerId, messages: records)
    case let .revision(revisionId):
        let key = SoftgramMessageArchive.revisionsKey(message.id)
        var revisions = SoftgramMessageArchive.readRecords(SoftgramMessageRevision.self, from: transaction.retrieveItemCacheEntry(id: key))
        guard let index = revisions.firstIndex(where: { $0.revisionId == revisionId }),
              let previous = revisions[index].snapshot,
              softgramMediaCaptureMatches(currentAttempt: previous.mediaCaptureId, completedAttempt: attemptId),
              let updated = update(previous) else { return }
        revisions[index] = revisions[index].withSnapshot(updated)
        transaction.putItemCacheEntry(id: key, entry: SoftgramMessageArchive.encodeRecords(revisions))
        SoftgramArchiveIndex.updateRevisions(transaction: transaction, id: message.id, timestamp: message.timestamp, revisions: revisions)
    }
}

/// The archive lives outside MediaBox's cache cleanup tree. Each message owns its copies so
/// deleting one archive cannot remove a resource still used by a different archived message.
enum SoftgramShadowMedia {
    private static let cleanupLock = NSLock()
    private static var cleanedRoots = Set<String>()
    private static let captureQueue = Queue(name: "SoftgramShadowMediaCapture")
    // Restoring a saved file can copy gigabytes. Never perform it on the Postbox
    // queue (where the archive view is delivered) or the UI queue.
    static let restoreQueue = Queue(name: "SoftgramShadowMediaRestore")
    private struct StagedItem {
        let record: SoftgramArchivedMedia
        let resources: [(source: String, destination: String, isPrimary: Bool)]
        let missing: Bool
        let isAttachment: Bool
        let requiresPrimary: Bool
    }

    private struct CopiedItem {
        let record: SoftgramArchivedMedia
        let primarySaved: Bool
        let incomplete: Bool
        let isAttachment: Bool
    }

    private static func messageDirectory(_ id: MessageId, generation: String? = nil, mediaBox: MediaBox) -> String? {
        let path = mediaBox.basePath + "-shadow/\(id.peerId.toInt64())_\(id.namespace)_\(id.id)"
        guard let generation else { return path }
        // The persisted field can be damaged; do not allow it to escape the archive root.
        guard UUID(uuidString: generation) != nil else { return nil }
        return path + ".gen-" + generation
    }

    private static func scheduleStaleStageCleanup(mediaBox: MediaBox) {
        let root = mediaBox.basePath + "-shadow"
        self.cleanupLock.lock()
        let first = self.cleanedRoots.insert(root).inserted
        self.cleanupLock.unlock()
        guard first else { return }
        Queue.concurrentDefaultQueue().async {
            let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
            guard let enumerator = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.contentModificationDateKey], options: []) else { return }
            for case let url as URL in enumerator where url.lastPathComponent.hasPrefix(".stage-") || url.lastPathComponent.hasSuffix(".shadowtmp") || url.lastPathComponent.hasSuffix(".shadowtmp.mbtmp") {
                guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, date < cutoff else { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func resourceName(_ resource: MediaResource) -> String {
        let name = Data(resource.id.stringRepresentation.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        return name
    }

    static func isolatedResourceId(messageId: MessageId, generation: String?, resourceName: String) -> MediaResourceId {
        // Length-prefix the generation and original encoded name so different tuples cannot
        // collide by concatenation; SHA-256 also keeps the MediaBox filename within limits.
        let owner = "\(messageId.peerId.toInt64()):\(messageId.namespace):\(messageId.id):\(generation ?? "legacy")"
        let bytes = Data("\(owner.utf8.count):\(owner)\(resourceName.utf8.count):\(resourceName)".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return MediaResourceId("softgram-shadow-" + digest)
    }

    private static func isolatedResource(_ resource: TelegramMediaResource, messageId: MessageId, generation: String?) -> TelegramMediaResource {
        return SoftgramShadowResource(id: isolatedResourceId(messageId: messageId, generation: generation, resourceName: resourceName(resource)), size: resource.size)
    }

    private static func isolatedRepresentation(_ representation: TelegramMediaImageRepresentation, messageId: MessageId, generation: String?) -> TelegramMediaImageRepresentation {
        return TelegramMediaImageRepresentation(dimensions: representation.dimensions, resource: isolatedResource(representation.resource, messageId: messageId, generation: generation), progressiveSizes: representation.progressiveSizes, immediateThumbnailData: representation.immediateThumbnailData, hasVideo: representation.hasVideo, isPersonal: representation.isPersonal, typeHint: representation.typeHint)
    }

    static func isolatedMedia(_ media: Media, messageId: MessageId, generation: String?) -> Media {
        if let webpage = media as? TelegramMediaWebpage {
            return softgramIsolatedArchiveWebpage(webpage, messageId: messageId, generation: generation)
        }
        if let image = media as? TelegramMediaImage {
            return TelegramMediaImage(imageId: image.imageId, representations: image.representations.map { isolatedRepresentation($0, messageId: messageId, generation: generation) }, videoRepresentations: image.videoRepresentations.map { TelegramMediaImage.VideoRepresentation(dimensions: $0.dimensions, resource: isolatedResource($0.resource, messageId: messageId, generation: generation), startTimestamp: $0.startTimestamp) }, immediateThumbnailData: image.immediateThumbnailData, emojiMarkup: image.emojiMarkup, reference: image.reference, partialReference: image.partialReference, flags: image.flags, video: image.video.flatMap { isolatedMedia($0, messageId: messageId, generation: generation) as? TelegramMediaFile })
        }
        if let file = media as? TelegramMediaFile {
            return TelegramMediaFile(fileId: file.fileId, partialReference: file.partialReference, resource: isolatedResource(file.resource, messageId: messageId, generation: generation), previewRepresentations: file.previewRepresentations.map { isolatedRepresentation($0, messageId: messageId, generation: generation) }, videoThumbnails: file.videoThumbnails.map { TelegramMediaFile.VideoThumbnail(dimensions: $0.dimensions, resource: isolatedResource($0.resource, messageId: messageId, generation: generation)) }, videoCover: file.videoCover.flatMap { isolatedMedia($0, messageId: messageId, generation: generation) as? TelegramMediaImage }, immediateThumbnailData: file.immediateThumbnailData, mimeType: file.mimeType, size: file.size, attributes: file.attributes, alternativeRepresentations: file.alternativeRepresentations.compactMap { isolatedMedia($0, messageId: messageId, generation: generation) as? TelegramMediaFile })
        }
        return media
    }

    /// Enqueued before MediaBox's forced purge on the same serial queue. Only hard links and small
    /// metadata operations run there; the potentially large copies run on a background queue.
    static func scheduleCapture(message: Message, postbox: Postbox, attemptId: String, target: SoftgramMediaCaptureTarget = .deleted) {
        let mediaBox = postbox.mediaBox
        self.scheduleStaleStageCleanup(mediaBox: mediaBox)
        SoftgramMediaPool.scheduleReconcile(postbox: postbox)
        mediaBox.dataQueue.async {
            // Staging is per attempt, not in the published message directory. A superseded
            // attempt can therefore never overwrite a newer snapshot before its UUID is checked.
            let directory = mediaBox.basePath + "-shadow/.stage-" + UUID().uuidString
            var stagedItems: [StagedItem] = []
            let metadata = SoftgramArchiveMessageMetadata(message: message)
            var unsupported = metadata.isMediaIncomplete
            do {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                let _ = postbox.transaction { transaction -> Void in
                    softgramUpdateMediaCapture(transaction: transaction, message: message, target: target, attemptId: attemptId) { previous in
                        previous.withMediaRecords(previous.mediaRecords, incomplete: true, mediaStorageGeneration: previous.mediaStorageGeneration)
                    }
                }.start()
                return
            }
            let inlineMedia = metadata.associatedMedia.sorted { $0.key < $1.key }.map { $0.value }
            let items = message.media.map { (media: $0, isAttachment: true) } + inlineMedia.map { (media: $0, isAttachment: false) }
            let expectedSizes = softgramArchiveExpectedResourceSizes(items.map { $0.media })
            for sourceItem in items {
                let item = sourceItem.media
                guard let record = SoftgramArchivedMedia(item) else {
                    // A preview is media too: dropping it while reporting a complete
                    // snapshot would promise more than the archive can reconstruct.
                    unsupported = true
                    continue
                }
                let resources = softgramArchiveMediaResources([item])
                let primary = softgramArchivePrimaryResource(item)
                if let webpage = item as? TelegramMediaWebpage {
                    unsupported = unsupported || softgramArchiveWebpageIsIncomplete(webpage)
                    if primary == nil && !softgramArchiveWebpageMedia(webpage).isEmpty { unsupported = true }
                } else if primary == nil || resources.isEmpty {
                    unsupported = true
                    continue
                }
                var stages: [(source: String, destination: String, isPrimary: Bool)] = []
                var missing = false
                for resource in resources {
                    let destination = directory + "/" + self.resourceName(resource)
                    let stagedPath = directory + "/source-" + UUID().uuidString
                    let expectedSize = expectedSizes[resource.id]
                    let validSize: Bool
                    if let reader = mediaBox.openCompleteResourceForShadow(resource.id) {
                        if let expectedSize {
                            validSize = expectedSize >= 0 && reader.contentSize == expectedSize
                        } else {
                            validSize = true
                        }
                    } else {
                        validSize = false
                    }
                    if validSize && mediaBox.stageCompleteResourceForShadow(resource.id, stagedPath: stagedPath, requireEncryption: false) {
                        stages.append((stagedPath, destination, resource.id == primary?.id))
                    } else {
                        missing = true
                    }
                }
                stagedItems.append(StagedItem(record: record, resources: stages, missing: missing, isAttachment: sourceItem.isAttachment, requiresPrimary: primary != nil))
            }
            self.captureQueue.async {
                var copiedItems: [CopiedItem] = []
                // Step L: bytes go to the shared pool; the generation directory holds hard links to them.
                var collectedEntries: [SoftgramMediaPoolManifestEntry] = []
                var collectedHolds: [String] = []
                for item in stagedItems {
                    var primarySaved = !item.requiresPrimary
                    var incomplete = item.missing
                    for resource in item.resources {
                        var copied = false
                        switch SoftgramMediaPool.place(mediaBox: mediaBox, stagedPath: resource.source, hasSpace: { _ in true }) {
                        case let .placed(hash, length, _):
                            collectedHolds.append(hash)
                            if SoftgramMediaPool.linkBlob(mediaBox: mediaBox, hash: hash, to: resource.destination) {
                                collectedEntries.append(SoftgramMediaPoolManifestEntry(name: (resource.destination as NSString).lastPathComponent, hash: hash, length: length))
                                copied = true
                            }
                        case .lowSpace, .failed:
                            // Legacy path: a private copy inside the generation directory.
                            copied = mediaBox.finishShadowResource(stagedPath: resource.source, destinationPath: resource.destination, requireEncryption: false)
                        }
                        try? FileManager.default.removeItem(atPath: resource.source)
                        if copied && resource.isPrimary { primarySaved = true }
                        if !copied {
                            incomplete = true
                        }
                    }
                    copiedItems.append(CopiedItem(record: item.record, primarySaved: primarySaved, incomplete: incomplete, isAttachment: item.isAttachment))
                }
                let poolEntries = collectedEntries
                let heldHashes = collectedHolds
                let _ = postbox.transaction { transaction -> Void in
                    softgramUpdateMediaCapture(transaction: transaction, message: message, target: target, attemptId: attemptId) { previous in
                        guard let destinationDirectory = self.messageDirectory(message.id, generation: attemptId, mediaBox: mediaBox),
                              !FileManager.default.fileExists(atPath: destinationDirectory) else {
                            return previous.withMediaRecords(previous.mediaRecords, incomplete: true, mediaStorageGeneration: previous.mediaStorageGeneration)
                        }
                        var incomplete = unsupported
                        var records: [SoftgramArchivedMedia] = []
                        // Publication is generation-specific. A stale/removed revision is rejected
                        // before rename, so it cannot resurrect a manually removed local copy.
                        // The manifest is durable BEFORE the directory appears; the references are added in this transaction.
                        let ownerKey = SoftgramMediaPool.ownerKey(messageId: message.id, generation: attemptId)
                        let hasManifest = poolEntries.isEmpty || SoftgramMediaPool.writeManifest(mediaBox: mediaBox, ownerKey: ownerKey, entries: poolEntries)
                        let published = hasManifest && rename(directory, destinationDirectory) == 0
                        if published {
                            if !poolEntries.isEmpty { SoftgramMediaPool.addRefs(transaction: transaction, entries: poolEntries) }
                        } else if !poolEntries.isEmpty {
                            SoftgramMediaPool.removeManifestFile(mediaBox: mediaBox, ownerKey: ownerKey)
                        }
                        if !published {
                            incomplete = true
                        } else {
                            for item in copiedItems {
                                incomplete = incomplete || item.incomplete
                                if item.primarySaved {
                                    if item.isAttachment { records.append(item.record) }
                                } else { incomplete = true }
                            }
                        }
                        return previous.withMediaRecords(records, incomplete: incomplete, mediaStorageGeneration: published ? attemptId : nil)
                    }
                }.start(next: { _ in
                    try? FileManager.default.removeItem(atPath: directory)
                    SoftgramMediaPool.finishHolds(postbox: postbox, hashes: heldHashes)
                })
            }
        }
    }

    static func capture(message: Message, mediaBox: MediaBox) -> (records: [SoftgramArchivedMedia], incomplete: Bool) {
        var result: [SoftgramArchivedMedia] = []
        var incomplete = false
        guard let directory = self.messageDirectory(message.id, mediaBox: mediaBox) else { return ([], true) }
        for item in message.media {
            guard let record = SoftgramArchivedMedia(item) else {
                incomplete = true
                continue
            }
            let resources = softgramArchiveMediaResources([item])
            let primary: MediaResource?
            if let file = item as? TelegramMediaFile {
                primary = file.resource
            } else if let image = item as? TelegramMediaImage {
                primary = image.representations.max { lhs, rhs in
                    Int64(lhs.dimensions.width) * Int64(lhs.dimensions.height) < Int64(rhs.dimensions.width) * Int64(rhs.dimensions.height)
                }?.resource
            } else {
                primary = nil
            }
            guard !resources.isEmpty, let primary else { incomplete = true; continue }
            var primarySaved = false
            for resource in resources {
                let destination = directory + "/" + self.resourceName(resource)
                guard mediaBox.completedResourceStoragePath(resource) != nil else { incomplete = true; continue }
                do {
                    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                } catch {
                    incomplete = true
                    continue
                }
                if mediaBox.copyCompleteResourceToShadow(resource.id, destinationPath: destination, requireEncryption: false) {
                    if resource.id == primary.id { primarySaved = true }
                } else {
                    incomplete = true
                }
            }
            if primarySaved { result.append(record) } else { incomplete = true }
        }
        return (result, incomplete)
    }

    /// A remote deletion requires every supported descriptor and inline resource, not just
    /// a primary attachment. This checks owned bytes without restoring anything into cache.
    static func isDurableSnapshot(_ snapshot: SoftgramArchivedMessage, mediaBox: MediaBox) -> Bool {
        guard !snapshot.isMediaIncomplete, !snapshot.mediaRemoved, snapshot.mediaCaptureId == nil,
              !(snapshot.metadata?.isMediaIncomplete ?? false),
              snapshot.mediaRecords == (snapshot.mediaDescriptors ?? snapshot.mediaRecords),
              snapshot.mediaRecords.allSatisfy({ $0.hasValidPostboxPayload }),
              snapshot.metadata?.hasValidPostboxPayloads ?? true else { return false }
        let attachments = snapshot.mediaRecords.compactMap { $0.decode() }
        guard attachments.count == snapshot.mediaRecords.count else { return false }
        let inline = Array((snapshot.metadata?.associatedMedia ?? [:]).values)
        for item in attachments + inline {
            if let webpage = item as? TelegramMediaWebpage {
                if softgramArchiveWebpageIsIncomplete(webpage) { return false }
            } else if !(item is TelegramMediaImage || item is TelegramMediaFile) || softgramArchivePrimaryResource(item) == nil {
                return false
            }
        }
        let resources = softgramArchiveMediaResources(attachments + inline)
        if resources.isEmpty { return true }
        guard let generation = snapshot.mediaStorageGeneration, UUID(uuidString: generation) != nil,
              let directory = self.messageDirectory(snapshot.id, generation: generation, mediaBox: mediaBox),
              let rootAttributes = try? FileManager.default.attributesOfItem(atPath: mediaBox.basePath + "-shadow"),
              rootAttributes[.type] as? FileAttributeType == .typeDirectory,
              let directoryAttributes = try? FileManager.default.attributesOfItem(atPath: directory),
              directoryAttributes[.type] as? FileAttributeType == .typeDirectory else { return false }
        let sizes = softgramArchiveExpectedResourceSizes(attachments + inline)
        for resource in resources {
            let path = directory + "/" + self.resourceName(resource)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = mediaBox.shadowResourceContentSize(path: path), size >= 0 else { return false }
            if let expected = sizes[resource.id], expected < 0 || expected != size { return false }
        }
        return true
    }

    static func restore(message: SoftgramArchivedMessage, mediaBox: MediaBox, includeAttachments: Bool = true) {
        guard !message.mediaRemoved else { return }
        guard let directory = self.messageDirectory(message.id, generation: message.mediaStorageGeneration, mediaBox: mediaBox) else { return }
        let originalMedia = (includeAttachments ? message.mediaRecords.compactMap { $0.decode() } : []) + (message.metadata?.associatedMedia ?? [:]).values.map { $0 }
        for resource in softgramArchiveMediaResources(originalMedia) {
            let source = directory + "/" + self.resourceName(resource)
            if FileManager.default.fileExists(atPath: source) {
                let isolatedId = isolatedResourceId(messageId: message.id, generation: message.mediaStorageGeneration, resourceName: resourceName(resource))
                let _ = mediaBox.restoreResourceFromShadow(isolatedId, sourcePath: source)
            }
        }
    }

    /// Refuse to open an archive gallery when restoration failed (for example on a full disk).
    /// Never fall back to the live resource ID: it may belong to a newer edited attachment.
    static func preparedMessage(message: SoftgramArchivedMessage, mediaBox: MediaBox) -> Message? {
        guard !message.mediaRemoved else { return nil }
        self.restore(message: message, mediaBox: mediaBox)
        let restored = message.restoredMessage(savedMediaOnly: true)
        let sizes = softgramArchiveExpectedResourceSizes(restored.media)
        var ready: [Media] = []
        mediaBox.dataQueue.sync {
            for media in restored.media {
                guard let primary = softgramArchivePrimaryResource(media),
                      let reader = mediaBox.openCompleteResourceForShadow(primary.id) else { continue }
                if let size = sizes[primary.id], size < 0 || reader.contentSize != size { continue }
                ready.append(media)
            }
        }
        return ready.isEmpty ? nil : restored.withUpdatedMedia(ready)
    }

    static func remove(reference: SoftgramShadowMediaReference, mediaBox: MediaBox) {
        for generation in reference.generations {
            self.remove(messageId: reference.messageId, generation: generation, mediaBox: mediaBox)
        }
    }

    static func remove(messageId: MessageId, generation: String?, mediaBox: MediaBox) {
        guard let directory = self.messageDirectory(messageId, generation: generation, mediaBox: mediaBox),
              let rootAttributes = try? FileManager.default.attributesOfItem(atPath: mediaBox.basePath + "-shadow"),
              rootAttributes[.type] as? FileAttributeType == .typeDirectory,
              let attributes = try? FileManager.default.attributesOfItem(atPath: directory),
              attributes[.type] as? FileAttributeType == .typeDirectory else { return }
        // Invalidate before unlinking: a restore already holding a resource lease must finish
        // before purge, and a later stale restore cannot recreate the isolated cache entry.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: directory) {
            let ids = names.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".shadowtmp") && !$0.hasSuffix(".shadowtmp.mbtmp") }.map {
                isolatedResourceId(messageId: messageId, generation: generation, resourceName: $0)
            }
            mediaBox.purgeResourceStorage(ids, scanDirectories: true)
        }
        try? FileManager.default.removeItem(atPath: directory)
    }

    static func isRemoved(reference: SoftgramShadowMediaReference, mediaBox: MediaBox) -> Bool {
        let generations = reference.generations
        let paths = generations.compactMap { self.messageDirectory(reference.messageId, generation: $0, mediaBox: mediaBox) }
        guard paths.count == generations.count else { return false }
        let root = mediaBox.basePath + "-shadow"
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: root)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { return false }
        } catch let error as NSError {
            return error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
        }
        return paths.allSatisfy { path in
            do {
                _ = try FileManager.default.attributesOfItem(atPath: path)
                return false
            } catch let error as NSError {
                return error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
            }
        }
    }

    static func size(messageId: MessageId, generation: String? = nil, mediaBox: MediaBox) -> Int64 {
        guard let directory = self.messageDirectory(messageId, generation: generation, mediaBox: mediaBox) else { return 0 }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return 0 }
        return names.reduce(Int64(0)) { total, name in
            // Staging links and temporary copies are not durable archive entries. They can exist
            // while a capture runs and must not be charged as another saved attachment.
            guard !name.hasPrefix(".stage-"), !name.hasSuffix(".shadowtmp"), !name.hasSuffix(".shadowtmp.mbtmp") else { return total }
            let attributes = try? FileManager.default.attributesOfItem(atPath: directory + "/" + name)
            let size = max(0, (attributes?[.size] as? NSNumber)?.int64Value ?? 0)
            let (sum, overflow) = total.addingReportingOverflow(size)
            return overflow ? Int64.max : sum
        }
    }

    /// Strict accounting for a destructive operation: unknown sizes and overflow fail closed.
    static func verifiedSize(messageId: MessageId, generation: String? = nil, mediaBox: MediaBox, requireDirectory: Bool) -> Int64? {
        guard let directory = self.messageDirectory(messageId, generation: generation, mediaBox: mediaBox) else { return nil }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return requireDirectory ? nil : 0 }
            return nil
        }
        var total: Int64 = 0
        for name in names {
            if name.hasPrefix(".stage-") || name.hasSuffix(".shadowtmp") || name.hasSuffix(".shadowtmp.mbtmp") { continue }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory + "/" + name),
                  let number = attributes[.size] as? NSNumber, number.compare(0) != .orderedAscending,
                  number.compare(NSNumber(value: Int64.max)) != .orderedDescending else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(number.int64Value)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }
}
