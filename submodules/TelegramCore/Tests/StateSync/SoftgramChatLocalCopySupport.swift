import Foundation
import XCTest
import Postbox
import SwiftSignalKit
@testable import TelegramCore

/// Test-support helpers for the step C1 local-copy capture (documented in docs/contracts/step-c1-chat-local-copy-capture.md).
/// They only call public/internal API of the feature and the fixture; they contain no assertions about the feature.
enum SoftgramChatLocalCopySupport {
    /// Enables (or sets) the peer's copy policy through the real store.
    static func setPolicy(_ fixture: StateSyncFixture, peerId: PeerId, _ policy: SoftgramChatLocalCopyPolicy) {
        fixture.transaction { transaction -> Void in
            SoftgramChatLocalCopyStore.setPolicy(transaction: transaction, peerId: peerId, policy: policy)
        }
    }

    /// A file media whose bytes are optionally stored as a complete resource in the fixture's MediaBox.
    /// `bytes == nil` makes the resource "not downloaded yet".
    static func makeFile(_ fixture: StateSyncFixture, fileId: Int64, bytes: Data?, declaredSize: Int64? = nil, mimeType: String = "application/octet-stream") -> TelegramMediaFile {
        let resource = LocalFileMediaResource(fileId: fileId)
        if let bytes {
            fixture.postbox.mediaBox.storeResourceData(resource.id, data: bytes, synchronous: true)
        }
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: fileId), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: mimeType, size: declaredSize ?? bytes.map { Int64($0.count) }, attributes: [.FileName(fileName: "file-\(fileId).bin")], alternativeRepresentations: [])
    }

    /// A photo media with one representation backed by a local resource.
    static func makeImage(_ fixture: StateSyncFixture, imageId: Int64, bytes: Data?) -> TelegramMediaImage {
        let resource = LocalFileMediaResource(fileId: imageId)
        if let bytes {
            fixture.postbox.mediaBox.storeResourceData(resource.id, data: bytes, synchronous: true)
        }
        return TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: imageId), representations: [TelegramMediaImageRepresentation(dimensions: PixelDimensions(width: 100, height: 100), resource: resource, progressiveSizes: [], immediateThumbnailData: nil, hasVideo: false, isPersonal: false)], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
    }

    /// Stores one message in Postbox the way a replay does (no capture hook is called), returning its id.
    @discardableResult
    static func store(_ fixture: StateSyncFixture, peerId: PeerId, namespace: Int32 = Namespaces.Message.Cloud, id: Int32, timestamp: Int32, authorId: PeerId?, text: String, incoming: Bool = true, media: [Media] = [], attributes: [MessageAttribute] = [], flags extraFlags: StoreMessageFlags = [], tags: MessageTags = []) -> MessageId {
        let messageId = MessageId(peerId: peerId, namespace: namespace, id: id)
        let threadId: Int64? = peerId.namespace == Namespaces.Peer.CloudChannel ? 1 : nil
        var flags: StoreMessageFlags = extraFlags
        if incoming { flags.insert(.Incoming) }
        let message = StoreMessage(id: messageId, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: threadId, timestamp: timestamp, flags: flags, tags: tags, globalTags: [], localTags: [], forwardInfo: nil, authorId: authorId, text: text, attributes: attributes, media: media)
        fixture.transaction { transaction -> Void in
            let _ = transaction.addMessages([message], location: .Random)
        }
        return messageId
    }

    /// Calls the single capture function (the one every production hook calls) inside a transaction.
    static func capture(_ fixture: StateSyncFixture, ids: [MessageId]) {
        let postbox = fixture.postbox!
        fixture.transaction { transaction -> Void in
            softgramChatLocalCopyCapture(transaction: transaction, postbox: postbox, ids: ids)
        }
    }

    /// Deletes messages from Postbox without any copy involvement, as a local or remote deletion does to history.
    static func deleteFromHistory(_ fixture: StateSyncFixture, ids: [MessageId]) {
        fixture.transaction { transaction -> Void in
            transaction.deleteMessages(ids, forEachMedia: nil)
        }
    }

    static func messages(_ fixture: StateSyncFixture, peerId: PeerId, offset: Int = 0, limit: Int? = nil) -> [SoftgramChatLocalCopyMessage] {
        return fixture.transaction { transaction -> [SoftgramChatLocalCopyMessage] in
            return SoftgramChatLocalCopyStore.messages(transaction: transaction, peerId: peerId, offset: offset, limit: limit)
        } ?? []
    }

    static func count(_ fixture: StateSyncFixture, peerId: PeerId) -> Int {
        return fixture.transaction { transaction -> Int in
            return SoftgramChatLocalCopyStore.messageCount(transaction: transaction, peerId: peerId)
        } ?? -1
    }

    static func state(_ fixture: StateSyncFixture, peerId: PeerId) -> SoftgramChatLocalCopyState? {
        return fixture.transaction { transaction -> SoftgramChatLocalCopyState in
            return SoftgramChatLocalCopyStore.state(transaction: transaction, peerId: peerId)
        }
    }

    static func spaceStatus(_ fixture: StateSyncFixture, peerId: PeerId) -> SoftgramChatLocalCopySpaceStatus {
        return fixture.transaction { transaction -> SoftgramChatLocalCopySpaceStatus in
            return SoftgramChatLocalCopyStore.spaceStatus(transaction: transaction, peerId: peerId)
        } ?? .none
    }

    /// Polls until no message of the peer has a pending attachment (the asynchronous media copy finished).
    static func waitForAttachments(_ fixture: StateSyncFixture, peerId: PeerId, timeout: Double = 15.0, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let pending = self.messages(fixture, peerId: peerId).contains { message in
                message.attachments.contains { $0.status == .pending }
            }
            if !pending { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTFail("attachments still pending after \(timeout) s", file: file, line: line)
    }

    /// The directory under which attachment bytes are stored (for existence/size checks).
    static func attachmentDirectoryRoot(_ fixture: StateSyncFixture) -> String {
        return fixture.postbox.mediaBox.basePath + "-shadow-copy"
    }

    /// Overrides the free-space probe (bytes free on the MediaBox volume); nil restores the real probe. Always reset in tearDown.
    static func overrideFreeSpace(_ bytes: Int64?) {
        SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = bytes.map { value in { _ in value } }
    }

    static func setSpaceReserve(_ bytes: Int64) {
        SoftgramChatLocalCopySpaceProbe.reserveBytes = bytes
    }
}
