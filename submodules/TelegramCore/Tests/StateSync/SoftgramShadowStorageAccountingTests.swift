import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramShadowStorageAccountingTests: StateSyncTestCase {
    func testIndexedUsageIncludesCompletedMediaAcrossPeers() throws {
        let firstPeer = StateSyncFixture.userPeerId(790)
        let secondPeer = StateSyncFixture.userPeerId(791)
        let first = MessageId(peerId: firstPeer, namespace: Namespaces.Message.Cloud, id: 1)
        let second = MessageId(peerId: secondPeer, namespace: Namespaces.Message.Cloud, id: 2)
        let mediaBox = self.fixture.postbox.mediaBox
        let directory = mediaBox.basePath + "-shadow/\(first.peerId.toInt64())_\(first.namespace)_\(first.id)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try Data(repeating: 1, count: 100).write(to: URL(fileURLWithPath: directory + "/resource"))
        try Data(repeating: 2, count: 50).write(to: URL(fileURLWithPath: directory + "/.stage-test"))

        self.fixture.transaction { transaction -> Void in
            for id in [first, second] {
                let record = SoftgramArchivedMessage(id: id, stableId: 1, timestamp: self.baseDate, threadId: nil, authorId: id.peerId, text: "saved", isIncoming: true, isNotificationPreview: false)
                transaction.putItemCacheEntry(id: SoftgramMessageArchive.deletedKey(id.peerId), entry: SoftgramMessageArchive.encodeRecords([record]))
                SoftgramArchiveIndex.updateDeleted(transaction: transaction, peerId: id.peerId, messages: [record])
            }
            let firstBytes = SoftgramArchiveIndex.entries(transaction: transaction, peerId: firstPeer)[0].deletedBytes
            let secondBytes = SoftgramArchiveIndex.entries(transaction: transaction, peerId: secondPeer)[0].deletedBytes
            XCTAssertEqual(SoftgramArchiveIndex.totalBytes(transaction: transaction, mediaBox: mediaBox), firstBytes + secondBytes + 100)
        }
    }

    func testMediaAccountingRejectsInvalidDirectoryAndAllowsAbsentEmptyArchive() throws {
        let peer = StateSyncFixture.userPeerId(792)
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 1)
        let mediaBox = self.fixture.postbox.mediaBox
        let root = mediaBox.basePath + "-shadow"
        let path = root + "/\(id.peerId.toInt64())_\(id.namespace)_\(id.id)"
        XCTAssertEqual(SoftgramShadowMedia.verifiedSize(messageId: id, mediaBox: mediaBox, requireDirectory: false), 0)
        XCTAssertNil(SoftgramShadowMedia.verifiedSize(messageId: id, mediaBox: mediaBox, requireDirectory: true))
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try Data([1]).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertNil(SoftgramShadowMedia.verifiedSize(messageId: id, mediaBox: mediaBox, requireDirectory: false))
    }
}
