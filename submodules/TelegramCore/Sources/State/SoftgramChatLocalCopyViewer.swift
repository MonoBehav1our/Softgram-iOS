import Foundation
import Postbox
import SwiftSignalKit

// Step H: read-only chat viewer of a peer's local copy. This file only prepares what the viewer needs: for a window of
// the newest copied messages it builds synthetic, read-only `Message` values (never inserted into Postbox history) and
// restores the saved attachment files into the media box under the stage 2 isolated resource ids, so the real chat item
// classes can display them. See docs/contracts/step-h-copy-viewer.md.
//
// Rules:
//  - A message the stage 2 deleted archive knows to be deleted (the stage 4 / step E snapshots) is built in the
//    `SoftgramArchived` namespace, which makes the chat item draw the usual deleted mark. Every other message keeps its
//    original id.
//  - An attachment is shown only when its saved file exists and could be restored. Otherwise the media is dropped from
//    the message and an italic placeholder line ("Photo: not available in this copy") is put in front of the text.
//  - Nothing here writes to Postbox or deletes any file.

public final class SoftgramChatLocalCopyViewerMessage {
    /// Synthetic read-only message, media restored where possible.
    public let message: Message
    /// The stored copy record of the message (status of every attachment).
    public let copy: SoftgramChatLocalCopyMessage
    /// True when the deleted archive knows this message was deleted.
    public let isDeleted: Bool

    init(message: Message, copy: SoftgramChatLocalCopyMessage, isDeleted: Bool) {
        self.message = message
        self.copy = copy
        self.isDeleted = isDeleted
    }
}

public final class SoftgramChatLocalCopyViewerWindow {
    /// Number of messages in the whole copy.
    public let totalCount: Int
    /// The window: the newest `messages.count` copied messages, oldest first.
    public let messages: [SoftgramChatLocalCopyViewerMessage]

    /// True when older copied messages exist beyond the window.
    public var hasOlder: Bool {
        return self.messages.count < self.totalCount
    }

    init(totalCount: Int, messages: [SoftgramChatLocalCopyViewerMessage]) {
        self.totalCount = totalCount
        self.messages = messages
    }
}

enum SoftgramChatLocalCopyViewer {
    private struct Prepared {
        let totalCount: Int
        let records: [SoftgramChatLocalCopyRecord]
        let deletedIds: Set<MessageId>
        let peers: [PeerId: Peer]
    }

    private static func kindTitle(_ kind: SoftgramChatLocalCopyAttachmentKind) -> String {
        switch kind {
        case .photo: return "Photo"
        case .video: return "Video"
        case .file: return "File"
        case .voiceOrRoundVideo: return "Voice or video message"
        case .audio: return "Audio"
        case .stickerOrGif: return "Sticker or GIF"
        case .other: return "Attachment"
        }
    }

    private static func placeholderReason(_ state: SoftgramChatLocalCopyAttachment.Status?) -> String {
        switch state {
        case .pending:
            return "still being saved"
        case .skippedKindDisabled:
            return "not kept (this type was turned off)"
        case .skippedSizeLimit:
            return "not kept (size limit)"
        case .skippedLowSpace:
            return "not kept (low device space)"
        case .unavailable:
            return "not downloaded yet (it was not in the cache when saved)"
        case .saved, .none:
            return "not available in this copy"
        }
    }

    static func window(postbox: Postbox, peerId: PeerId, limit: Int) -> Signal<SoftgramChatLocalCopyViewerWindow, NoError> {
        let limit = max(1, limit)
        return postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyStore.metaKey(peerId)), .cachedItem(SoftgramMessageArchive.deletedKey(peerId))])
        |> mapToSignal { _ -> Signal<SoftgramChatLocalCopyViewerWindow, NoError> in
            return postbox.transaction { transaction -> Prepared in
                let ids = SoftgramChatLocalCopyStore.messageIds(transaction: transaction, peerId: peerId)
                let start = max(0, ids.count - limit)
                let records = ids[start...].compactMap { SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: $0) }
                let deleted = SoftgramMessageArchive.readRecords(SoftgramArchivedMessage.self, from: transaction.retrieveItemCacheEntry(id: SoftgramMessageArchive.deletedKey(peerId)))
                var peers: [PeerId: Peer] = [:]
                func add(_ id: PeerId?) {
                    if let id, peers[id] == nil, let peer = transaction.getPeer(id) {
                        peers[id] = peer
                    }
                }
                add(peerId)
                if let secret = transaction.getPeer(peerId) as? TelegramSecretChat {
                    add(secret.regularPeerId)
                }
                for record in records {
                    add(record.message.authorId)
                }
                return Prepared(totalCount: ids.count, records: records, deletedIds: Set(deleted.map { $0.id }), peers: peers)
            }
            // Restoring a saved file can copy a lot of bytes: never on the Postbox queue or the UI queue.
            |> deliverOn(SoftgramShadowMedia.restoreQueue)
            |> map { prepared -> SoftgramChatLocalCopyViewerWindow in
                let messages = prepared.records.map { record -> SoftgramChatLocalCopyViewerMessage in
                    return self.build(record: record, prepared: prepared, mediaBox: postbox.mediaBox)
                }
                return SoftgramChatLocalCopyViewerWindow(totalCount: prepared.totalCount, messages: messages)
            }
        }
    }

    private static func build(record: SoftgramChatLocalCopyRecord, prepared: Prepared, mediaBox: MediaBox) -> SoftgramChatLocalCopyViewerMessage {
        let archived = record.message
        let copy = SoftgramChatLocalCopyStore.publicMessage(record)
        let isDeleted = prepared.deletedIds.contains(archived.id)

        // Isolated descriptors in descriptor order. Index = `descriptorIndex` of the attachment records.
        let isolatedMedia = archived.media
        var attachmentByIndex: [Int: SoftgramChatLocalCopyAttachmentRecord] = [:]
        for attachment in record.attachments {
            attachmentByIndex[Int(attachment.descriptorIndex)] = attachment
        }

        var keptMedia: [Media] = []
        var placeholders: [String] = []
        for (index, media) in isolatedMedia.enumerated() {
            guard let attachment = attachmentByIndex[index] else {
                // No saved-file bookkeeping (a web page preview): keep it as the descriptor describes it.
                keptMedia.append(media)
                continue
            }
            let kind = SoftgramChatLocalCopyAttachmentKind(rawValue: attachment.kind)
            let state = SoftgramChatLocalCopyAttachment.Status(rawValue: attachment.state)
            var restored = false
            if state == .saved, let primary = softgramArchivePrimaryResource(media) {
                // Step L: a pooled attachment is read from the pool file, a legacy one from its per-message path.
                let path = SoftgramChatLocalCopyMedia.resolvedPath(mediaBox: mediaBox, id: archived.id, attachment: attachment)
                if FileManager.default.fileExists(atPath: path) {
                    restored = mediaBox.restoreResourceFromShadow(primary.id, sourcePath: path)
                }
            }
            if restored {
                keptMedia.append(media)
            } else {
                // A `saved` attachment whose file is gone or cannot be restored is a different case from "never saved".
                let reason = state == .saved ? "the saved file is missing" : placeholderReason(state)
                placeholders.append("\(kind.map(kindTitle) ?? "Attachment"): \(reason)")
            }
        }

        var prefix = ""
        for line in placeholders {
            prefix += line + "\n"
        }
        if archived.text.isEmpty && keptMedia.isEmpty && placeholders.isEmpty {
            prefix = "Content that is not saved in this copy\n"
        }
        // The prefix always ends with a line break; when there is nothing after it the break is dropped below.
        let hasBody = !archived.text.isEmpty
        var message = archived.restoredMessage(peers: prepared.peers, textPrefix: prefix)
        if !hasBody, !prefix.isEmpty {
            message = message.withUpdatedText(String(prefix.dropLast()))
        }
        message = message.withUpdatedMedia(keptMedia)
        if !isDeleted {
            message = message.withUpdatedId(id: archived.id)
        }
        // The chat peer must be known to the bubble (title, avatar rules, secret chat styling).
        if let chatPeer = prepared.peers[archived.id.peerId], message.peers[chatPeer.id] == nil {
            var peers = message.peers
            peers[chatPeer.id] = chatPeer
            message = message.withUpdatedPeers(peers)
        }
        if !prefix.isEmpty {
            let length = hasBody ? prefix.utf16.count - 1 : prefix.utf16.count
            if length > 0 {
                let italic = MessageTextEntity(range: 0 ..< length, type: .Italic)
                var attributes = message.attributes
                if let index = attributes.firstIndex(where: { $0 is TextEntitiesMessageAttribute }), let existing = attributes[index] as? TextEntitiesMessageAttribute {
                    attributes[index] = TextEntitiesMessageAttribute(entities: [italic] + existing.entities)
                } else {
                    attributes.append(TextEntitiesMessageAttribute(entities: [italic]))
                }
                message = message.withUpdatedAttributes(attributes)
            }
        }
        return SoftgramChatLocalCopyViewerMessage(message: message, copy: copy, isDeleted: isDeleted)
    }
}

public extension TelegramEngine.Messages {
    /// The newest `limit` messages of the peer's local copy as read-only synthetic messages with their saved attachments
    /// restored for display, updated live (copy changes and deleted-archive changes). A copy without messages gives an
    /// empty window. Windowed loading: ask again with a larger `limit` to page in older messages.
    func chatLocalCopyViewerWindow(peerId: PeerId, limit: Int) -> Signal<SoftgramChatLocalCopyViewerWindow, NoError> {
        return SoftgramChatLocalCopyViewer.window(postbox: self.account.postbox, peerId: peerId, limit: limit)
    }
}
