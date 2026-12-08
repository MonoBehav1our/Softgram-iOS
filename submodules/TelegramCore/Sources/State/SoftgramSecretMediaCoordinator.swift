import Foundation
import CryptoKit
import Postbox
import SwiftSignalKit

/// Coordinates a single secret message generation. The caller must persist `attemptId`
/// in the encrypted record in the same transaction before scheduling this work. A late
/// result is discarded when the record was removed or superseded.
enum SoftgramSecretMediaCoordinator {
    private static let callbackQueue = DispatchQueue(label: "SoftgramSecretMediaCoordinator")

    static func schedule(message: Message, attemptId: String, key: SymmetricKey, postbox: Postbox) {
        struct Item {
            let record: SoftgramArchivedMedia
            let primaryId: MediaResourceId
            let resources: [MediaResource]
        }
        var items: [Item] = []
        var unsupported = false
        for media in message.media {
            guard let record = SoftgramArchivedMedia(media) else { unsupported = true; continue }
            let resources = outgoingMessageMediaResources(media: [media], attributes: [])
            let primary: MediaResource?
            if let file = media as? TelegramMediaFile {
                primary = file.resource
            } else if let image = media as? TelegramMediaImage {
                primary = image.representations.max { lhs, rhs in
                    Int64(lhs.dimensions.width) * Int64(lhs.dimensions.height) < Int64(rhs.dimensions.width) * Int64(rhs.dimensions.height)
                }?.resource
            } else {
                primary = nil
            }
            guard let primary, !resources.isEmpty, resources.contains(where: { $0.id == primary.id }) else { unsupported = true; continue }
            items.append(Item(record: record, primaryId: primary.id, resources: resources))
        }
        let capturedItems = items
        let hadUnsupported = unsupported
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [MediaResourceId: Bool] = [:]
        var resourcesById: [MediaResourceId: MediaResource] = [:]
        for item in capturedItems {
            for resource in item.resources { resourcesById[resource.id] = resource }
        }
        for resource in resourcesById.values {
            group.enter()
            SoftgramSecretMediaCapture.capture(messageId: message.id, resourceId: resource.id, generation: attemptId, mediaBox: postbox.mediaBox, key: key) { success in
                lock.lock()
                results[resource.id] = success
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: callbackQueue) {
            lock.lock()
            let completed = results
            lock.unlock()
            var records: [SoftgramArchivedMedia] = []
            var incomplete = hadUnsupported
            for item in capturedItems {
                if completed[item.primaryId] == true { records.append(item.record) } else { incomplete = true }
                if item.resources.contains(where: { completed[$0.id] != true }) { incomplete = true }
            }
            let savedRecords = records
            let captureIncomplete = incomplete
            let _ = postbox.transaction { transaction -> Bool in
                guard !SoftgramMessageArchive.isSuppressed(message.id, transaction: transaction),
                      var stored = SoftgramSecretChatArchive.read(transaction: transaction, peerId: message.id.peerId, key: key),
                      let index = stored.firstIndex(where: { $0.id == message.id }),
                      stored[index].mediaCaptureId == attemptId else { return false }
                let previous = stored[index]
                stored[index] = previous.withMediaRecords(savedRecords, incomplete: captureIncomplete, mediaCaptureId: nil, mediaStorageGeneration: savedRecords.isEmpty ? nil : attemptId)
                return SoftgramSecretChatArchive.write(transaction: transaction, peerId: message.id.peerId, records: stored, key: key)
            }.start(next: { applied in
                if !applied || savedRecords.isEmpty {
                    SoftgramSecretMediaCapture.remove(messageId: message.id, generation: attemptId, mediaBox: postbox.mediaBox)
                }
            })
        }
    }
}
