import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveInventoryTests: StateSyncTestCase {
    func testUnindexedRevisionsCountUniqueGenerationsAndRetainOrphans() throws {
        let peer = StateSyncFixture.userPeerId(1901)
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 7)
        let root = self.fixture.postbox.mediaBox.basePath + "-shadow"
        let secret = self.fixture.postbox.mediaBox.basePath + "-shadow-secret"
        let first = UUID().uuidString
        let second = UUID().uuidString
        let base = "\(peer.toInt64())_\(id.namespace)_\(id.id)"
        func write(_ path: String, _ count: Int) throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try Data(repeating: 1, count: count).write(to: URL(fileURLWithPath: path + "/data"))
        }
        try write(root + "/" + base + ".gen-" + first, 11)
        try write(root + "/" + base + ".gen-" + second, 13)
        try write(root + "/orphan", 17)
        try write(root + "/.stage-test", 19)
        try write(secret, 23)
        defer { try? FileManager.default.removeItem(atPath: root); try? FileManager.default.removeItem(atPath: secret) }
        let record = SoftgramArchivedMessage(id: id, stableId: 1, timestamp: 100, threadId: nil, authorId: peer, text: "original", isIncoming: true, isNotificationPreview: false)
        let one = record.withMediaRecords([], incomplete: false, mediaStorageGeneration: first)
        let two = record.withMediaRecords([], incomplete: true, mediaCaptureId: "pending", mediaStorageGeneration: second)
        let versions = [SoftgramMessageRevision(text: "one", timestamp: 101, snapshot: one, revisionId: "1"), SoftgramMessageRevision(text: "two", timestamp: 102, snapshot: two, revisionId: "2"), SoftgramMessageRevision(text: "again", timestamp: 103, snapshot: one, revisionId: "3")]
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords(versions))
            guard let inventory = SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox) else { return XCTFail("inventory failed") }
            let expected = Int64(SoftgramMessageArchive.encodeRecords(versions).data.count + 11 + 13)
            XCTAssertEqual(inventory.candidates.count, 1)
            XCTAssertEqual(inventory.candidates[0].bytes, expected)
            XCTAssertTrue(inventory.candidates[0].pinned)
            XCTAssertEqual(inventory.references[id]?.count, 2)
            XCTAssertGreaterThanOrEqual(inventory.retainedBytes, 17 + 19 + 23)
            XCTAssertEqual(inventory.totalBytes, inventory.retainedBytes + expected)
        }
    }

    func testMalformedArrayEnvelopesFailWithoutDecoding() {
        let hugeCount = CodableEntry(data: Data([1, 95, 8, 255, 255, 255, 127]))
        let truncatedObject = CodableEntry(data: Data([1, 95, 8, 1, 0, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0, 1]))
        let trailingBytes = CodableEntry(data: Data([1, 95, 8, 0, 0, 0, 0, 0]))
        XCTAssertNil(SoftgramArchiveInventory.decodeRecords(SoftgramMessageRevision.self, from: hugeCount))
        XCTAssertNil(SoftgramArchiveInventory.decodeRecords(SoftgramMessageRevision.self, from: truncatedObject))
        XCTAssertNil(SoftgramArchiveInventory.decodeRecords(SoftgramMessageRevision.self, from: trailingBytes))
        // A valid outer envelope must not hide an invalid keyed object or nested count.
        let negativeKey = CodableEntry(data: Data([1, 95, 8, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 255]))
        let hugeNestedArray = CodableEntry(data: Data([1, 95, 8, 1, 0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 1, 120, 8, 255, 255, 255, 127]))
        XCTAssertNil(SoftgramArchiveInventory.decodeRecords(SoftgramMessageRevision.self, from: negativeKey))
        XCTAssertNil(SoftgramArchiveInventory.decodeRecords(SoftgramMessageRevision.self, from: hugeNestedArray))
    }

    func testMalformedOpaqueAttributePayloadFailsValidation() throws {
        let metadata = try JSONDecoder().decode(SoftgramArchiveMessageMetadata.self, from: Data("{\"attributeData\":[\"/w==\"],\"peerData\":[],\"associatedMediaData\":[]}".utf8))
        XCTAssertFalse(metadata.hasValidPostboxPayloads)
    }

    func testMalformedOpaqueMediaPayloadFailsInventory() throws {
        let peer = StateSyncFixture.userPeerId(1903)
        let id = MessageId(peerId: peer, namespace: Namespaces.Message.Cloud, id: 8)
        let media = try JSONDecoder().decode(SoftgramArchivedMedia.self, from: Data("{\"kind\":0,\"payload\":\"/w==\"}".utf8))
        let snapshot = SoftgramArchivedMessage(id: id, stableId: 1, timestamp: 100, threadId: nil, authorId: peer, text: "bad", isIncoming: true, isNotificationPreview: false).withMediaRecords([media], incomplete: true)
        let revision = SoftgramMessageRevision(text: "bad", timestamp: 100, snapshot: snapshot, revisionId: "1")
        self.fixture.transaction { transaction -> Void in
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords([revision]))
            XCTAssertNil(SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox))
        }
    }

    func testMalformedRowAndSymlinkFailClosed() throws {
        let id = MessageId(peerId: StateSyncFixture.userPeerId(1902), namespace: Namespaces.Message.Cloud, id: 8)
        let root = self.fixture.postbox.mediaBox.basePath + "-shadow"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: "/tmp")
        defer { try? FileManager.default.removeItem(atPath: root) }
        self.fixture.transaction { transaction -> Void in
            XCTAssertNil(SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox))
        }
        try FileManager.default.removeItem(atPath: root + "/link")
        self.fixture.transaction { transaction -> Void in
            let other = MessageId(peerId: id.peerId, namespace: id.namespace, id: id.id + 1)
            let snapshot = SoftgramArchivedMessage(id: other, stableId: 1, timestamp: 100, threadId: nil, authorId: id.peerId, text: "bad owner", isIncoming: true, isNotificationPreview: false)
            let revision = SoftgramMessageRevision(text: "bad", timestamp: 100, snapshot: snapshot, revisionId: "1")
            transaction.putItemCacheEntry(id: SoftgramMessageArchive.revisionsKey(id), entry: SoftgramMessageArchive.encodeRecords([revision]))
            XCTAssertNil(SoftgramArchiveInventory.read(transaction: transaction, mediaBox: self.fixture.postbox.mediaBox))
        }
    }
}
