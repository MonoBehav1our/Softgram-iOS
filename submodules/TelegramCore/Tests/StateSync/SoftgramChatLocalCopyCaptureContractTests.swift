import Foundation
import XCTest
import SwiftSignalKit
import Postbox
import TelegramApi
@testable import TelegramCore

/// Black-box tests of docs/contracts/step-c1-chat-local-copy-capture.md, written from the contract alone.
final class SoftgramChatLocalCopyCaptureContractTests: StateSyncTestCase {
    typealias Support = SoftgramChatLocalCopySupport
    typealias Policy = SoftgramChatLocalCopyPolicy
    typealias Kind = SoftgramChatLocalCopyAttachmentKind
    typealias Store = SoftgramChatLocalCopyStore
    typealias Status = SoftgramChatLocalCopyAttachment.Status

    private var savedReserve: Int64 = 0

    override func setUpWithError() throws {
        try super.setUpWithError()
        self.savedReserve = SoftgramChatLocalCopySpaceProbe.reserveBytes
        SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = nil
        // Tests are about attachments, not the real disk: no reserve unless a test says so.
        SoftgramChatLocalCopySpaceProbe.reserveBytes = 0
    }

    override func tearDown() {
        SoftgramChatLocalCopySpaceProbe.freeSpaceOverride = nil
        SoftgramChatLocalCopySpaceProbe.reserveBytes = self.savedReserve
        super.tearDown()
    }

    // MARK: - Helpers

    private let base: Int32 = 1_700_000_000
    private var peer: PeerId { return StateSyncFixture.userPeerId(2201) }
    private var otherPeer: PeerId { return StateSyncFixture.userPeerId(2202) }
    private var secretPeer: PeerId { return PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(77)) }

    private func on(_ peerId: PeerId? = nil, _ policy: Policy = Policy(enabled: true)) {
        Support.setPolicy(self.fixture, peerId: peerId ?? self.peer, policy)
    }

    private func bytes(_ count: Int, _ seed: UInt8 = 7) -> Data {
        return Data(repeating: seed, count: count)
    }

    /// Stores (no capture) one message.
    @discardableResult
    private func put(_ id: Int32, peer: PeerId? = nil, namespace: Int32 = Namespaces.Message.Cloud, ts: Int32? = nil, text: String? = nil, incoming: Bool = true, media: [Media] = [], attributes: [MessageAttribute] = [], flags: StoreMessageFlags = [], tags: MessageTags = []) -> MessageId {
        let p = peer ?? self.peer
        return Support.store(self.fixture, peerId: p, namespace: namespace, id: id, timestamp: ts ?? (self.base + id), authorId: incoming ? p : StateSyncFixture.accountPeerId, text: text ?? "text \(id)", incoming: incoming, media: media, attributes: attributes, flags: flags, tags: tags)
    }

    /// Stores and captures one message.
    @discardableResult
    private func cap(_ id: Int32, peer: PeerId? = nil, namespace: Int32 = Namespaces.Message.Cloud, ts: Int32? = nil, text: String? = nil, incoming: Bool = true, media: [Media] = [], attributes: [MessageAttribute] = [], flags: StoreMessageFlags = [], tags: MessageTags = []) -> MessageId {
        let messageId = self.put(id, peer: peer, namespace: namespace, ts: ts, text: text, incoming: incoming, media: media, attributes: attributes, flags: flags, tags: tags)
        Support.capture(self.fixture, ids: [messageId])
        return messageId
    }

    private func msgs(_ peerId: PeerId? = nil) -> [SoftgramChatLocalCopyMessage] {
        return Support.messages(self.fixture, peerId: peerId ?? self.peer)
    }

    private func count(_ peerId: PeerId? = nil) -> Int {
        return Support.count(self.fixture, peerId: peerId ?? self.peer)
    }

    private func ledger(_ peerId: PeerId? = nil) -> SoftgramChatLocalCopyLedger {
        return Support.state(self.fixture, peerId: peerId ?? self.peer)?.ledger ?? SoftgramChatLocalCopyLedger()
    }

    private func status(_ peerId: PeerId? = nil) -> SoftgramChatLocalCopySpaceStatus {
        return Support.spaceStatus(self.fixture, peerId: peerId ?? self.peer)
    }

    private func wait(_ peerId: PeerId? = nil) {
        Support.waitForAttachments(self.fixture, peerId: peerId ?? self.peer)
    }

    private func only(_ peerId: PeerId? = nil, file: StaticString = #filePath, line: UInt = #line) -> SoftgramChatLocalCopyMessage {
        let all = self.msgs(peerId)
        XCTAssertEqual(all.count, 1, file: file, line: line)
        return all.first!
    }

    private func entryKeys(collection: Int8) -> [String] {
        return self.fixture.transaction { t -> [String] in
            return t.getItemCacheEntries(collectionId: collection).map { $0.0.key.stringValue }
        } ?? []
    }

    private func entryData(_ key: String) -> Data? {
        return self.fixture.transaction { t -> Data? in
            return t.retrieveItemCacheEntry(id: ItemCacheEntryId(collectionId: -3, key: ValueBoxKey(key))).map { $0.data }
        } ?? nil
    }

    private func hasEntry(_ key: String) -> Bool {
        return self.entryKeys(collection: -3).contains(key)
    }

    private func attachmentDirectory(_ id: MessageId) -> String {
        return Support.attachmentDirectoryRoot(self.fixture) + "/\(id.peerId.toInt64())/\(id.namespace)_\(id.id)"
    }

    private func attachmentFiles(_ id: MessageId) -> [(name: String, data: Data)] {
        let dir = self.attachmentDirectory(id)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.hasPrefix("att-") }.sorted().map { ($0, FileManager.default.contents(atPath: dir + "/" + $0) ?? Data()) }
    }

    private func stageDirectoriesExist() -> Bool {
        let root = Support.attachmentDirectoryRoot(self.fixture)
        guard let enumerator = FileManager.default.enumerator(atPath: root) else { return false }
        for case let path as String in enumerator {
            if (path as NSString).lastPathComponent.hasPrefix(".stage-") { return true }
        }
        return false
    }

    private func file(_ id: Int64, kind: Kind = .file, bytes: Data?, size: Int64?? = nil) -> TelegramMediaFile {
        let resource = LocalFileMediaResource(fileId: id)
        if let bytes {
            self.fixture.postbox.mediaBox.storeResourceData(resource.id, data: bytes, synchronous: true)
        }
        var attributes: [TelegramMediaFileAttribute] = [.FileName(fileName: "f\(id)")]
        var mime = "application/octet-stream"
        switch kind {
        case .video:
            attributes.append(.Video(duration: 2.0, size: PixelDimensions(width: 100, height: 100), flags: [], preloadSize: nil, coverTime: nil, videoCodec: nil))
            mime = "video/mp4"
        case .voiceOrRoundVideo:
            attributes.append(.Audio(isVoice: true, duration: 3, title: nil, performer: nil, waveform: nil))
        case .audio:
            attributes.append(.Audio(isVoice: false, duration: 3, title: "t", performer: "p", waveform: nil))
        case .stickerOrGif:
            attributes.append(.Animated)
        default:
            break
        }
        let declared: Int64?
        if let size {
            declared = size
        } else {
            declared = bytes.map { Int64($0.count) }
        }
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: id), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: mime, size: declared, attributes: attributes, alternativeRepresentations: [])
    }

    private func image(_ id: Int64, bytes: Data?) -> TelegramMediaImage {
        return Support.makeImage(self.fixture, imageId: id, bytes: bytes)
    }

    private func rewrite(_ id: MessageId, text: String, ts: Int32? = nil, media: [Media] = [], attributes: [MessageAttribute] = [], incoming: Bool = true) {
        let timestamp = ts ?? (self.base + id.id)
        self.fixture.transaction { t -> Void in
            t.updateMessage(id, update: { _ in
                var flags: StoreMessageFlags = []
                if incoming { flags.insert(.Incoming) }
                return .update(StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: timestamp, flags: flags, tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: incoming ? id.peerId : StateSyncFixture.accountPeerId, text: text, attributes: attributes, media: media))
            })
        }
    }

    private func runToCompletion(_ signal: Signal<Never, NoError>, timeout: Double = 15.0) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let disposable = signal.start(completed: { done.signal() })
        let result = done.wait(timeout: .now() + timeout) == .success
        disposable.dispose()
        return result
    }

    private func retry(_ peerId: PeerId? = nil) {
        let p = peerId ?? self.peer
        let postbox = self.fixture.postbox!
        self.fixture.transaction { t -> Void in
            SoftgramChatLocalCopyCapture.retryAttachments(transaction: t, postbox: postbox, peerId: p)
        }
    }

    private func setPolicy(_ policy: Policy, peerId: PeerId? = nil) {
        Support.setPolicy(self.fixture, peerId: peerId ?? self.peer, policy)
    }

    private func policyJSON(_ json: String) throws -> Policy {
        return try JSONDecoder().decode(Policy.self, from: Data(json.utf8))
    }

    // MARK: - Policy extension

    func testLegacyPolicyPayloadWithoutBackfillDecodesToOn() throws {
        // Step K: an old append-only payload (enabled, no flag) decodes to ON (full copy).
        let p = try self.policyJSON("{\"enabled\":true,\"limit\":{\"type\":\"none\"},\"savePhotos\":true}")
        XCTAssertTrue(p.enabled)
        XCTAssertEqual(p.mode, .full)
    }

    func testLegacyAppendOnlyAndFullPayloadsBothDecodeToOn() throws {
        XCTAssertEqual(try self.policyJSON("{\"enabled\":true,\"backfillsHistory\":false}").mode, .full)
        XCTAssertEqual(try self.policyJSON("{\"enabled\":true,\"backfillsHistory\":true}").mode, .full)
        XCTAssertEqual(try self.policyJSON("{\"enabled\":false,\"backfillsHistory\":true}").mode, .off)
    }

    func testEmptyPolicyPayloadIsOff() throws {
        let p = try self.policyJSON("{}")
        XCTAssertFalse(p.enabled)
        XCTAssertEqual(p.mode, .off)
    }

    func testLegacyBackfillKeyIsStillWrittenAsEnabled() throws {
        for enabled in [true, false] {
            let data = try JSONEncoder().encode(Policy(enabled: enabled))
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["backfillsHistory"] as? Bool, enabled)
        }
    }

    func testPolicyRoundTrips() throws {
        let original = Policy(enabled: true, limit: .bytes(123), savePhotos: false, pinnedOverride: true)
        let decoded = try JSONDecoder().decode(Policy.self, from: try JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }

    func testBackfillWrongTypeThrows() {
        XCTAssertThrowsError(try self.policyJSON("{\"backfillsHistory\":\"yes\"}"))
    }

    func testModeGetterTable() {
        XCTAssertEqual(Policy(enabled: false).mode, .off)
        XCTAssertEqual(Policy(enabled: true).mode, .full)
    }

    func testModeSetterOff() {
        var p = Policy(enabled: true)
        p.mode = .off
        XCTAssertFalse(p.enabled)
        XCTAssertEqual(p.mode, .off)
    }

    func testModeSetterFull() {
        var p = Policy()
        p.mode = .full
        XCTAssertTrue(p.enabled)
        XCTAssertEqual(p.mode, .full)
    }

    func testModeSetterKeepsLimitTogglesAndPinnedOverride() {
        var p = Policy(enabled: false, limit: .fromDate(500), savePhotos: false, saveStickersAndGifs: true, pinnedOverride: true)
        for mode in [SoftgramChatLocalCopyMode.full, .off, .full] {
            p.mode = mode
            XCTAssertEqual(p.limit, .fromDate(500))
            XCTAssertFalse(p.savePhotos)
            XCTAssertTrue(p.saveStickersAndGifs)
            XCTAssertTrue(p.pinnedOverride)
        }
    }

    func testModeRoundTripsThroughSetters() {
        for mode in [SoftgramChatLocalCopyMode.off, .full] {
            var p = Policy()
            p.mode = mode
            XCTAssertEqual(p.mode, mode)
        }
    }

    func testOnPersistsThroughTheStore() {
        self.setPolicy(Policy(enabled: true))
        let stored = self.fixture.transaction { t in Store.policy(transaction: t, peerId: self.peer) }
        XCTAssertEqual(stored?.mode, .full)
    }

    // MARK: - Eligibility

    func testNeverConfiguredPeerCapturesNothing() {
        self.cap(1)
        XCTAssertEqual(self.count(), 0)
        XCTAssertTrue(self.msgs().isEmpty)
        XCTAssertEqual(self.ledger(), SoftgramChatLocalCopyLedger())
        let known = self.fixture.transaction { t in Store.peerIdsWithCopy(transaction: t) }
        XCTAssertEqual(known ?? [], [])
        XCTAssertTrue(self.entryKeys(collection: -3).isEmpty)
    }

    func testNeverConfiguredPeerCreatesNoMetaKeyAndNoDirectory() {
        self.cap(1, media: [self.file(1, bytes: self.bytes(10))])
        XCTAssertFalse(self.hasEntry("shadow.copy.v1.meta.\(self.peer.toInt64())"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: Support.attachmentDirectoryRoot(self.fixture) + "/\(self.peer.toInt64())"))
    }

    func testDisabledPolicyCapturesNothing() {
        self.on(self.peer, Policy(enabled: false))
        self.cap(1)
        XCTAssertEqual(self.count(), 0)
        XCTAssertEqual(self.ledger().totalBytes, 0)
    }

    func testEnabledPeerCapturesIncomingText() {
        self.on()
        let id = self.cap(1, text: "hello")
        let m = self.only()
        XCTAssertEqual(m.id, id)
        XCTAssertEqual(m.text, "hello")
        XCTAssertTrue(m.isIncoming)
        XCTAssertEqual(m.timestamp, self.base + 1)
        XCTAssertEqual(m.authorId, self.peer)
        XCTAssertTrue(m.attachments.isEmpty)
        XCTAssertFalse(m.hasIncompleteAttachments)
        XCTAssertGreaterThan(m.textBytes, 0)
    }

    func testEnabledPeerCapturesOutgoingText() {
        self.on()
        self.cap(1, text: "mine", incoming: false)
        let m = self.only()
        XCTAssertFalse(m.isIncoming)
        XCTAssertEqual(m.text, "mine")
        XCTAssertEqual(m.authorId, StateSyncFixture.accountPeerId)
    }

    func testServiceMessageIsCaptured() {
        self.on()
        self.cap(1, text: "", media: [TelegramMediaAction(action: .historyCleared)])
        let m = self.only()
        XCTAssertEqual(m.text, "")
        XCTAssertTrue(m.attachments.isEmpty)
    }

    func testTextWithEntitiesIsCaptured() {
        self.on()
        self.cap(1, text: "bold text", attributes: [TextEntitiesMessageAttribute(entities: [MessageTextEntity(range: 0..<4, type: .Bold)])])
        XCTAssertEqual(self.only().text, "bold text")
    }

    func testEmptyTextMessageIsCaptured() {
        self.on()
        self.cap(1, text: "")
        XCTAssertEqual(self.count(), 1)
    }

    func testUnicodeTextRoundTrips() {
        self.on()
        let text = "Привет 👋🏽 мир \u{0301}\n второй"
        self.cap(1, text: text)
        XCTAssertEqual(self.only().text, text)
    }

    func testUnsentSendingAndFailedAreSkipped() {
        self.on()
        self.cap(1, flags: [.Unsent])
        self.cap(2, flags: [.Sending])
        self.cap(3, flags: [.Failed])
        XCTAssertEqual(self.count(), 0)
        XCTAssertEqual(self.ledger().textBytes, 0)
    }

    func testUnsentOutgoingSkippedThenCapturedOnceItIsASentCloudMessage() {
        self.on()
        self.cap(1, incoming: false, flags: [.Unsent])
        XCTAssertEqual(self.count(), 0)
        self.cap(2, incoming: false)
        XCTAssertEqual(self.count(), 1)
    }

    func testLocalNamespaceOfCloudChatIsIgnored() {
        self.on()
        self.cap(1, namespace: Namespaces.Message.Local, incoming: false)
        XCTAssertEqual(self.count(), 0)
    }

    func testScheduledQuickReplyAndEphemeralNamespacesAreIgnored() {
        self.on()
        self.cap(1, namespace: Namespaces.Message.ScheduledCloud)
        self.cap(2, namespace: Namespaces.Message.ScheduledLocal)
        self.cap(3, namespace: Namespaces.Message.QuickReplyCloud)
        self.cap(4, namespace: Namespaces.Message.QuickReplyLocal)
        self.cap(5, namespace: Namespaces.Message.EphemeralLocal)
        self.cap(6, namespace: Namespaces.Message.WelcomeMessageCloud)
        XCTAssertEqual(self.count(), 0)
        XCTAssertEqual(self.ledger().totalBytes, 0)
    }

    func testCopyProtectedFlagSkipsTheWholeMessageIncludingText() {
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(10))], flags: [.CopyProtected])
        XCTAssertEqual(self.count(), 0)
        XCTAssertEqual(self.ledger().totalBytes, 0)
    }

    func testRestrictedContentAttributeSkipsTheWholeMessage() {
        self.on()
        self.cap(1, attributes: [RestrictedContentMessageAttribute(rules: [RestrictionRule(platform: "all", reason: "x", text: "restricted")])])
        XCTAssertEqual(self.count(), 0)
    }

    func testProtectedGroupPeerSkipsMessagesAndUnprotectedGroupIsCaptured() {
        let protected = PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(901))
        let open = PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(902))
        func group(_ id: PeerId, flags: TelegramGroupFlags) -> TelegramGroup {
            return TelegramGroup(id: id, title: "g", photo: [], participantCount: 2, role: .member, membership: .Member, flags: flags, defaultBannedRights: nil, migrationReference: nil, creationDate: 0, version: 0)
        }
        self.fixture.seedPeers([group(protected, flags: [.copyProtectionEnabled]), group(open, flags: [])])
        self.on(protected)
        self.on(open)
        self.cap(1, peer: protected)
        self.cap(1, peer: open)
        XCTAssertEqual(self.count(protected), 0)
        XCTAssertEqual(self.count(open), 1)
    }

    func testNormalChannelPeerIsCaptured() {
        let channelId = StateSyncFixture.channelPeerId(903)
        let channel = StateSyncFixture.makeChannel(id: channelId, accessHash: 1, title: "c")
        // makeChannel has no flags parameter; the copy-protected variant is built by the group test above.
        // Here only a normal channel is captured (control).
        self.fixture.seedPeers([channel])
        self.on(channelId)
        self.cap(1, peer: channelId)
        XCTAssertEqual(self.count(channelId), 1)
    }

    func testProtectedMessageDoesNotBlockUnprotectedNeighbours() {
        self.on()
        let a = self.put(1, flags: [.CopyProtected])
        let b = self.put(2)
        Support.capture(self.fixture, ids: [a, b])
        XCTAssertEqual(self.msgs().map { $0.id.id }, [2])
    }

    func testMessageNotStoredIsSilentlyIgnored() {
        self.on()
        Support.capture(self.fixture, ids: [MessageId(peerId: self.peer, namespace: Namespaces.Message.Cloud, id: 999)])
        Support.capture(self.fixture, ids: [])
        XCTAssertEqual(self.count(), 0)
    }

    func testMessageDeletedBeforeCaptureIsNotCaptured() {
        self.on()
        let id = self.put(1)
        Support.deleteFromHistory(self.fixture, ids: [id])
        Support.capture(self.fixture, ids: [id])
        XCTAssertEqual(self.count(), 0)
    }

    func testOnlyEnabledPeersOfOneCallAreCaptured() {
        self.on(self.peer)
        let a = self.put(1, peer: self.peer)
        let b = self.put(1, peer: self.otherPeer)
        Support.capture(self.fixture, ids: [a, b])
        XCTAssertEqual(self.count(self.peer), 1)
        XCTAssertEqual(self.count(self.otherPeer), 0)
        let known = self.fixture.transaction { t in Store.peerIdsWithCopy(transaction: t) } ?? []
        XCTAssertEqual(known, [self.peer])
    }

    func testTwoEnabledPeersInOneCallAreCapturedIndependently() {
        self.on(self.peer)
        self.on(self.otherPeer)
        let a = self.put(1, peer: self.peer, text: "a")
        let b = self.put(1, peer: self.otherPeer, text: "b")
        Support.capture(self.fixture, ids: [a, b])
        XCTAssertEqual(self.msgs(self.peer).map { $0.text }, ["a"])
        XCTAssertEqual(self.msgs(self.otherPeer).map { $0.text }, ["b"])
    }

    // MARK: - Secret chats

    func testSecretIncomingIsCapturedUnderTheSecretPeer() {
        self.on(self.secretPeer)
        self.cap(1, peer: self.secretPeer, namespace: Namespaces.Message.SecretIncoming, text: "psst")
        let m = self.only(self.secretPeer)
        XCTAssertEqual(m.text, "psst")
        XCTAssertEqual(m.id.peerId, self.secretPeer)
        XCTAssertEqual(m.id.namespace, Namespaces.Message.SecretIncoming)
    }

    func testSecretLocalOutgoingIsCaptured() {
        self.on(self.secretPeer)
        self.cap(1, peer: self.secretPeer, namespace: Namespaces.Message.Local, text: "out", incoming: false)
        let m = self.only(self.secretPeer)
        XCTAssertFalse(m.isIncoming)
        XCTAssertEqual(m.id.namespace, Namespaces.Message.Local)
    }

    func testSecretChatDisabledCapturesNothing() {
        self.cap(1, peer: self.secretPeer, namespace: Namespaces.Message.SecretIncoming)
        XCTAssertEqual(self.count(self.secretPeer), 0)
    }

    func testSecretIncomingIsNotCapturedForACloudPeer() {
        self.on()
        self.cap(1, namespace: Namespaces.Message.SecretIncoming)
        XCTAssertEqual(self.count(), 0)
    }

    func testSecretAndLocalMessagesOfSecretChatCoexistAndAreOrdered() {
        self.on(self.secretPeer)
        self.cap(1, peer: self.secretPeer, namespace: Namespaces.Message.SecretIncoming, ts: self.base + 10, text: "in")
        self.cap(1, peer: self.secretPeer, namespace: Namespaces.Message.Local, ts: self.base + 5, text: "out", incoming: false)
        XCTAssertEqual(self.msgs(self.secretPeer).map { $0.text }, ["out", "in"])
    }

    func testSecretChatAttachmentIsCopied() {
        self.on(self.secretPeer)
        let data = self.bytes(64, 3)
        let id = self.cap(1, peer: self.secretPeer, namespace: Namespaces.Message.SecretIncoming, media: [self.file(1, bytes: data)])
        self.wait(self.secretPeer)
        let m = self.only(self.secretPeer)
        XCTAssertEqual(m.attachments.first?.status, .saved)
        XCTAssertEqual(self.attachmentFiles(id).map { $0.data }, [data])
    }

    // MARK: - Idempotency

    func testSameIdTwiceInOneCallLeavesOneRecord() {
        self.on()
        let id = self.put(1)
        Support.capture(self.fixture, ids: [id, id])
        XCTAssertEqual(self.count(), 1)
        XCTAssertEqual(self.msgs().count, 1)
    }

    func testRepeatedCallsLeaveOneRecordAndUnchangedLedger() {
        self.on()
        let id = self.put(1, text: "once")
        Support.capture(self.fixture, ids: [id])
        let before = self.ledger()
        let content = self.msgs()
        Support.capture(self.fixture, ids: [id])
        Support.capture(self.fixture, ids: [id])
        XCTAssertEqual(self.count(), 1)
        XCTAssertEqual(self.ledger(), before)
        XCTAssertEqual(self.msgs(), content)
    }

    func testLedgerTextBytesEqualsRecordTextBytesAfterRepeatedCapture() {
        self.on()
        let id = self.put(1, text: "abc")
        for _ in 0..<3 { Support.capture(self.fixture, ids: [id]) }
        XCTAssertEqual(self.ledger().textBytes, self.msgs().map { $0.textBytes }.reduce(0, +))
        XCTAssertGreaterThan(self.ledger().textBytes, 0)
    }

    func testRecaptureDoesNotScheduleASecondMediaCopy() {
        self.on()
        let data = self.bytes(100, 9)
        let id = self.put(1, media: [self.file(1, bytes: data)])
        Support.capture(self.fixture, ids: [id])
        Support.capture(self.fixture, ids: [id])
        self.wait()
        Support.capture(self.fixture, ids: [id])
        self.wait()
        XCTAssertEqual(self.ledger().bytes(for: .file), 100)
        XCTAssertEqual(self.attachmentFiles(id).count, 1)
        XCTAssertEqual(self.only().attachments.count, 1)
        XCTAssertFalse(self.stageDirectoriesExist())
    }

    func testConcurrentCapturesLeaveOneRecord() {
        self.on()
        let id = self.put(1, media: [self.file(1, bytes: self.bytes(40))])
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            Support.capture(self.fixture, ids: [id])
        }
        self.wait()
        XCTAssertEqual(self.count(), 1)
        XCTAssertEqual(self.ledger().bytes(for: .file), 40)
        XCTAssertEqual(self.ledger().textBytes, self.only().textBytes)
    }

    func testRecaptureKeepsAttachmentStatusSaved() {
        self.on()
        let id = self.put(1, media: [self.file(1, bytes: self.bytes(10))])
        Support.capture(self.fixture, ids: [id])
        self.wait()
        Support.capture(self.fixture, ids: [id])
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
    }

    // MARK: - Edits

    func testNewerEditUpdatesTextAndLedgerDelta() {
        self.on()
        let id = self.cap(1, text: "short")
        let before = self.only()
        let ledgerBefore = self.ledger()
        self.rewrite(id, text: "a considerably longer edited text of the message", attributes: [EditedMessageAttribute(date: self.base + 100, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        let after = self.only()
        XCTAssertEqual(after.text, "a considerably longer edited text of the message")
        XCTAssertNotEqual(after.textBytes, before.textBytes)
        XCTAssertEqual(self.ledger().textBytes - ledgerBefore.textBytes, after.textBytes - before.textBytes)
        XCTAssertEqual(self.ledger().textBytes, after.textBytes)
        XCTAssertEqual(self.count(), 1)
    }

    func testEditToShorterTextShrinksTheLedger() {
        self.on()
        let id = self.cap(1, text: String(repeating: "long ", count: 40))
        let before = self.only()
        self.rewrite(id, text: "x", attributes: [EditedMessageAttribute(date: self.base + 100, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        let after = self.only()
        XCTAssertEqual(after.text, "x")
        XCTAssertLessThan(after.textBytes, before.textBytes)
        XCTAssertEqual(self.ledger().textBytes, after.textBytes)
    }

    func testEqualEditDateChangesNothing() {
        self.on()
        let id = self.put(1, text: "v1", attributes: [EditedMessageAttribute(date: self.base + 100, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        let snapshot = self.msgs()
        let ledgerBefore = self.ledger()
        self.rewrite(id, text: "v2 different", attributes: [EditedMessageAttribute(date: self.base + 100, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        XCTAssertEqual(self.msgs(), snapshot)
        XCTAssertEqual(self.ledger(), ledgerBefore)
    }

    func testOlderEditDateChangesNothing() {
        self.on()
        let id = self.put(1, text: "v1", attributes: [EditedMessageAttribute(date: self.base + 100, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        let snapshot = self.msgs()
        self.rewrite(id, text: "v0 older", attributes: [EditedMessageAttribute(date: self.base + 50, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        XCTAssertEqual(self.msgs(), snapshot)
        XCTAssertEqual(self.only().text, "v1")
    }

    func testSecondNewerEditRefreshesAgain() {
        self.on()
        let id = self.put(1, text: "v1", attributes: [EditedMessageAttribute(date: self.base + 100, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        self.rewrite(id, text: "v2", attributes: [EditedMessageAttribute(date: self.base + 200, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        XCTAssertEqual(self.only().text, "v2")
        self.rewrite(id, text: "v3", attributes: [EditedMessageAttribute(date: self.base + 300, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        XCTAssertEqual(self.only().text, "v3")
        XCTAssertEqual(self.ledger().textBytes, self.only().textBytes)
    }

    func testNewerEditThatChangesMediaChangesNothing() {
        self.on()
        let id = self.cap(1, text: "plain")
        let snapshot = self.msgs()
        let ledgerBefore = self.ledger()
        self.rewrite(id, text: "plain with a file now", media: [self.file(5, bytes: self.bytes(10))], attributes: [EditedMessageAttribute(date: self.base + 100, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        self.wait()
        XCTAssertEqual(self.msgs(), snapshot)
        XCTAssertEqual(self.ledger(), ledgerBefore)
    }

    func testNewerEditWithSameMediaRefreshesTextAndKeepsAttachment() {
        self.on()
        let media = self.file(1, bytes: self.bytes(30))
        let id = self.cap(1, text: "caption", media: [media])
        self.wait()
        self.rewrite(id, text: "caption edited", media: [media], attributes: [EditedMessageAttribute(date: self.base + 100, isHidden: false)])
        Support.capture(self.fixture, ids: [id])
        self.wait()
        let m = self.only()
        XCTAssertEqual(m.text, "caption edited")
        XCTAssertEqual(m.attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.ledger().bytes(for: .file), 30)
        XCTAssertEqual(self.ledger().textBytes, m.textBytes)
        XCTAssertEqual(self.attachmentFiles(id).count, 1)
    }

    func testEditRefreshDoesNotChangeTimestampOrOrdering() {
        self.on()
        self.cap(1)
        let second = self.cap(2)
        self.cap(3)
        self.rewrite(second, text: "edited", attributes: [EditedMessageAttribute(date: self.base + 500, isHidden: false)])
        Support.capture(self.fixture, ids: [second])
        XCTAssertEqual(self.msgs().map { $0.id.id }, [1, 2, 3])
        XCTAssertEqual(self.msgs()[1].timestamp, self.base + 2)
    }

    // MARK: - Policy interaction

    func testDateLimitSkipsOlderTextAndKeepsBoundaryInclusive() {
        self.on(self.peer, Policy(enabled: true, limit: .fromDate(self.base + 1000)))
        self.cap(1, ts: self.base + 999)
        self.cap(2, ts: self.base + 1000)
        self.cap(3, ts: self.base + 1001)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [2, 3])
    }

    func testDateLimitSkippedMessageHasNoLedgerAndNoAttachments() {
        self.on(self.peer, Policy(enabled: true, limit: .fromDate(self.base + 1000)))
        let id = self.cap(1, ts: self.base + 10, media: [self.file(1, bytes: self.bytes(20))])
        self.wait()
        XCTAssertEqual(self.count(), 0)
        XCTAssertEqual(self.ledger().totalBytes, 0)
        XCTAssertTrue(self.attachmentFiles(id).isEmpty)
    }

    func testPinnedOverrideBeatsTheDateLimit() {
        self.on(self.peer, Policy(enabled: true, limit: .fromDate(self.base + 1000), pinnedOverride: true))
        self.cap(1, ts: self.base + 10, tags: [.pinned])
        self.cap(2, ts: self.base + 11)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [1])
    }

    func testPinnedWithoutOverrideIsStillSkippedByDateLimit() {
        self.on(self.peer, Policy(enabled: true, limit: .fromDate(self.base + 1000), pinnedOverride: false))
        self.cap(1, ts: self.base + 10, tags: [.pinned])
        XCTAssertEqual(self.count(), 0)
    }

    func testSizeLimitDoesNotStopText() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(0)))
        self.cap(1, text: "kept")
        self.cap(2, text: "kept too")
        XCTAssertEqual(self.count(), 2)
    }

    func testBytesLimitReachedStopsAttachmentButKeepsText() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(10)))
        let id = self.cap(1, text: "caption", media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        let m = self.only()
        XCTAssertEqual(m.text, "caption")
        XCTAssertEqual(m.attachments.map { $0.status }, [.skippedSizeLimit])
        XCTAssertEqual(m.attachments.first?.byteSize, 0)
        XCTAssertTrue(m.hasIncompleteAttachments)
        XCTAssertEqual(self.status(), SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached))
        XCTAssertEqual(self.ledger().bytes(for: .file), 0)
        XCTAssertTrue(self.attachmentFiles(id).isEmpty)
    }

    func testKindDisabledKeepsTextSkipsAttachmentAndIsNotIncomplete() {
        self.on(self.peer, Policy(enabled: true, saveFiles: false))
        self.cap(1, text: "caption", media: [self.file(1, bytes: self.bytes(50))])
        self.wait()
        let m = self.only()
        XCTAssertEqual(m.text, "caption")
        XCTAssertEqual(m.attachments.map { $0.status }, [.skippedKindDisabled])
        XCTAssertFalse(m.hasIncompleteAttachments)
        XCTAssertEqual(self.status(), .none)
        XCTAssertEqual(self.ledger().bytes(for: .file), 0)
    }

    func testStickerOrGifIsOffByDefault() {
        self.on()
        self.cap(1, media: [self.file(1, kind: .stickerOrGif, bytes: self.bytes(50))])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.skippedKindDisabled])
        XCTAssertEqual(self.only().attachments.first?.kind, .stickerOrGif)
    }

    func testEachKindToggleAffectsOnlyItsOwnKind() {
        let kinds: [Kind] = [.photo, .video, .file, .voiceOrRoundVideo, .audio, .stickerOrGif]
        for disabled in kinds {
            var policy = Policy(enabled: true, savePhotos: true, saveVideos: true, saveFiles: true, saveVoiceAndRoundVideo: true, saveAudio: true, saveStickersAndGifs: true)
            switch disabled {
            case .photo: policy.savePhotos = false
            case .video: policy.saveVideos = false
            case .file: policy.saveFiles = false
            case .voiceOrRoundVideo: policy.saveVoiceAndRoundVideo = false
            case .audio: policy.saveAudio = false
            case .stickerOrGif: policy.saveStickersAndGifs = false
            case .other: break
            }
            let p = StateSyncFixture.userPeerId(3000 + Int64(kinds.firstIndex(of: disabled)!))
            self.on(p, policy)
            var media: [Media] = []
            for (i, k) in kinds.enumerated() {
                if k == .photo {
                    media.append(self.image(Int64(100 + i), bytes: self.bytes(10 + i)))
                } else {
                    media.append(self.file(Int64(100 + i), kind: k, bytes: self.bytes(10 + i)))
                }
            }
            self.cap(1, peer: p, media: media)
            self.wait(p)
            let attachments = self.msgs(p).first?.attachments ?? []
            XCTAssertEqual(attachments.count, kinds.count, "disabled \(disabled)")
            for a in attachments {
                if a.kind == disabled {
                    XCTAssertEqual(a.status, .skippedKindDisabled, "disabled \(disabled)")
                } else {
                    XCTAssertEqual(a.status, .saved, "kind \(a.kind) with \(disabled) disabled")
                }
            }
        }
    }

    func testPinnedOverrideBeatsKindToggleAndSizeLimit() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(1), saveFiles: false, pinnedOverride: true))
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(200))], tags: [.pinned])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.attachmentFiles(id).first?.data.count, 200)
        XCTAssertEqual(self.ledger().bytes(for: .file), 200)
        XCTAssertEqual(self.status(), .none)
    }

    func testPinnedWithoutOverrideGetsNoSpecialTreatment() {
        self.on(self.peer, Policy(enabled: true, saveFiles: false, pinnedOverride: false))
        self.cap(1, media: [self.file(1, bytes: self.bytes(20))], tags: [.pinned])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.skippedKindDisabled])
    }

    func testUnpinnedMessageWithOverrideOnBehavesAsUnpinned() {
        self.on(self.peer, Policy(enabled: true, saveFiles: false, pinnedOverride: true))
        self.cap(1, media: [self.file(1, bytes: self.bytes(20))])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.skippedKindDisabled])
    }

    func testDisablingRecordingStopsFutureCaptureOnly() {
        self.on()
        self.cap(1)
        var p = Policy(enabled: true)
        p.mode = .off
        self.setPolicy(p)
        self.cap(2)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [1])
    }

    func testReEnablingRecordingResumesAppendingToTheSameCopy() {
        self.on()
        self.cap(1)
        self.setPolicy(Policy(enabled: false))
        self.cap(2)
        self.setPolicy(Policy(enabled: true))
        self.cap(3)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [1, 3])
    }

    func testTwoOnPoliciesCaptureIdentically() {
        let a = StateSyncFixture.userPeerId(3101)
        let b = StateSyncFixture.userPeerId(3102)
        var pa = Policy(); pa.mode = .full
        var pb = Policy(); pb.mode = .full
        self.on(a, pa)
        self.on(b, pb)
        for p in [a, b] {
            self.cap(1, peer: p, text: "same", media: [self.file(Int64(p.toInt64()), bytes: self.bytes(33))])
            self.cap(2, peer: p, text: "also")
        }
        self.wait(a)
        self.wait(b)
        let ma = self.msgs(a)
        let mb = self.msgs(b)
        XCTAssertEqual(ma.map { $0.text }, mb.map { $0.text })
        XCTAssertEqual(ma.map { $0.attachments.map { $0.status } }, mb.map { $0.attachments.map { $0.status } })
        XCTAssertEqual(ma.map { $0.textBytes }.count, 2)
        XCTAssertEqual(self.ledger(a).bytes(for: .file), self.ledger(b).bytes(for: .file))
    }

    // MARK: - Never deleted

    func testDeletingTheMessageKeepsTheRecordLedgerAndFiles() {
        self.on()
        let data = self.bytes(70, 5)
        let id = self.cap(1, text: "keep me", media: [self.file(1, bytes: data)])
        self.wait()
        let snapshot = self.msgs()
        let ledgerBefore = self.ledger()
        Support.deleteFromHistory(self.fixture, ids: [id])
        XCTAssertNil(self.fixture.message(id))
        XCTAssertEqual(self.msgs(), snapshot)
        XCTAssertEqual(self.count(), 1)
        XCTAssertEqual(self.ledger(), ledgerBefore)
        XCTAssertEqual(self.attachmentFiles(id).map { $0.data }, [data])
    }

    func testClearingWholeHistoryKeepsEverything() {
        self.on()
        let ids = (1...5).map { self.cap(Int32($0)) }
        let ledgerBefore = self.ledger()
        Support.deleteFromHistory(self.fixture, ids: ids)
        XCTAssertEqual(self.count(), 5)
        XCTAssertEqual(self.ledger(), ledgerBefore)
    }

    func testChatRestartAppendsToTheSameCopyInOrder() {
        self.on()
        let first = (1...3).map { self.cap(Int32($0)) }
        Support.deleteFromHistory(self.fixture, ids: first)
        self.cap(10)
        self.cap(11)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [1, 2, 3, 10, 11])
        XCTAssertEqual(self.count(), 5)
    }

    func testTurningRecordingOffKeepsRecordsLedgerAndFiles() {
        self.on()
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(25))])
        self.wait()
        let snapshot = self.msgs()
        let ledgerBefore = self.ledger()
        var p = Policy(enabled: true)
        p.mode = .off
        self.setPolicy(p)
        XCTAssertEqual(self.msgs(), snapshot)
        XCTAssertEqual(self.ledger(), ledgerBefore)
        XCTAssertEqual(self.attachmentFiles(id).count, 1)
    }

    func testTighteningTheLimitsKeepsEverything() {
        self.on()
        let id = self.cap(1, ts: self.base + 1, media: [self.file(1, bytes: self.bytes(25))])
        self.cap(2, ts: self.base + 2)
        self.wait()
        let snapshot = self.msgs()
        let ledgerBefore = self.ledger()
        self.setPolicy(Policy(enabled: true, limit: .fromDate(self.base + 1_000_000), saveFiles: false))
        self.setPolicy(Policy(enabled: true, limit: .bytes(0), saveFiles: false))
        XCTAssertEqual(self.msgs(), snapshot)
        XCTAssertEqual(self.ledger(), ledgerBefore)
        XCTAssertEqual(self.attachmentFiles(id).count, 1)
    }

    func testChangingThePolicyDoesNotChangeStoredAttachmentStatuses() {
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(25))])
        self.wait()
        self.setPolicy(Policy(enabled: true, saveFiles: false))
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
    }

    // MARK: - Ordered reading

    func testReadingIsAscendingByTimestampAcrossIds() {
        self.on()
        self.cap(5, ts: self.base + 300)
        self.cap(3000, ts: self.base + 100)
        self.cap(1030, ts: self.base + 200)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [3000, 1030, 5])
    }

    func testReadingAcrossManyBuckets() {
        self.on()
        let ids: [Int32] = [5, 1023, 1024, 1025, 2047, 2048, 4096, 5000, 100_000, 1_000_000]
        for id in ids.shuffled() { self.cap(id, ts: self.base + id) }
        XCTAssertEqual(self.msgs().map { $0.id.id }, ids)
        XCTAssertEqual(self.count(), ids.count)
    }

    func testEqualTimestampsOrderByIdWithinANamespace() {
        self.on()
        self.cap(3000, ts: self.base)
        self.cap(5, ts: self.base)
        self.cap(1100, ts: self.base)
        XCTAssertEqual(self.msgs().map { $0.id.id }, [5, 1100, 3000])
    }

    func testEqualTimestampsOrderByNamespaceBeforeId() {
        self.on(self.secretPeer)
        self.cap(1, peer: self.secretPeer, namespace: Namespaces.Message.SecretIncoming, ts: self.base)
        self.cap(9, peer: self.secretPeer, namespace: Namespaces.Message.Local, ts: self.base, incoming: false)
        XCTAssertEqual(self.msgs(self.secretPeer).map { $0.id.namespace }, [Namespaces.Message.Local, Namespaces.Message.SecretIncoming])
    }

    func testOffsetAndLimitWindows() {
        self.on()
        for i in 1...10 { self.cap(Int32(i)) }
        let all = Support.messages(self.fixture, peerId: self.peer)
        XCTAssertEqual(all.map { $0.id.id }, Array(1...10))
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peer, offset: 3, limit: 4).map { $0.id.id }, [4, 5, 6, 7])
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peer, offset: 8).map { $0.id.id }, [9, 10])
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peer, offset: 0, limit: 3).map { $0.id.id }, [1, 2, 3])
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peer, offset: 8, limit: 100).map { $0.id.id }, [9, 10])
        XCTAssertTrue(Support.messages(self.fixture, peerId: self.peer, offset: 10).isEmpty)
        XCTAssertTrue(Support.messages(self.fixture, peerId: self.peer, offset: 50, limit: 3).isEmpty)
        XCTAssertTrue(Support.messages(self.fixture, peerId: self.peer, offset: 2, limit: 0).isEmpty)
    }

    func testWindowsSpanBucketBoundaries() {
        self.on()
        let ids: [Int32] = [1000, 1023, 1024, 1500, 2048, 2049]
        for id in ids { self.cap(id) }
        XCTAssertEqual(Support.messages(self.fixture, peerId: self.peer, offset: 1, limit: 3).map { $0.id.id }, [1023, 1024, 1500])
    }

    func testCountMatchesListing() {
        self.on()
        for i in 1...7 { self.cap(Int32(i) * 700) }
        XCTAssertEqual(self.count(), 7)
        XCTAssertEqual(self.msgs().count, 7)
    }

    func testMessageIdsAndSingleLookup() {
        self.on()
        let a = self.cap(4)
        let b = self.cap(2000)
        let ids = self.fixture.transaction { t in Store.messageIds(transaction: t, peerId: self.peer) } ?? []
        XCTAssertEqual(Set(ids), Set([a, b]))
        XCTAssertEqual(ids.count, 2)
        let found = self.fixture.transaction { t in Store.message(transaction: t, id: b) } ?? nil
        XCTAssertEqual(found?.id, b)
        let missing = self.fixture.transaction { t in Store.message(transaction: t, id: MessageId(peerId: self.peer, namespace: Namespaces.Message.Cloud, id: 77)) } ?? nil
        XCTAssertNil(missing)
    }

    func testEmptyPeerReadsAreEmpty() {
        XCTAssertEqual(self.count(), 0)
        XCTAssertTrue(self.msgs().isEmpty)
        let ids = self.fixture.transaction { t in Store.messageIds(transaction: t, peerId: self.peer) } ?? [MessageId(peerId: self.peer, namespace: 0, id: 1)]
        XCTAssertTrue(ids.isEmpty)
    }

    func testPeersAreIndependent() {
        self.on(self.peer)
        self.on(self.otherPeer)
        self.cap(1, peer: self.peer, text: "p")
        self.cap(1, peer: self.otherPeer, text: "q")
        self.cap(2, peer: self.otherPeer, text: "r")
        XCTAssertEqual(self.count(self.peer), 1)
        XCTAssertEqual(self.count(self.otherPeer), 2)
        XCTAssertEqual(self.ledger(self.peer).textBytes, self.msgs(self.peer).map { $0.textBytes }.reduce(0, +))
    }

    // MARK: - Storage keys

    func testRecordIndexBucketsAndMetaKeysLiveInCollectionMinusThree() {
        self.on()
        self.cap(5)
        self.cap(1030)
        let p = self.peer.toInt64()
        let keys = self.entryKeys(collection: -3)
        XCTAssertTrue(keys.contains("shadow.copy.v1.msg.\(p).0.5"))
        XCTAssertTrue(keys.contains("shadow.copy.v1.msg.\(p).0.1030"))
        XCTAssertTrue(keys.contains("shadow.copy.v1.idx.\(p).0.0"))
        XCTAssertTrue(keys.contains("shadow.copy.v1.idx.\(p).0.1"))
        XCTAssertTrue(keys.contains("shadow.copy.v1.buckets.\(p)"))
        XCTAssertTrue(keys.contains("shadow.copy.v1.meta.\(p)"))
        XCTAssertTrue(keys.contains("shadow.copy.v1.policy.\(p)"))
        XCTAssertTrue(keys.contains("shadow.copy.v1.ledger.\(p)"))
        XCTAssertFalse(keys.contains("shadow.copy.v1.status.\(p)"))
    }

    func testSecretChatRecordKeyUsesItsNamespace() {
        self.on(self.secretPeer)
        self.cap(7, peer: self.secretPeer, namespace: Namespaces.Message.SecretIncoming)
        self.cap(8, peer: self.secretPeer, namespace: Namespaces.Message.Local, incoming: false)
        let p = self.secretPeer.toInt64()
        XCTAssertTrue(self.hasEntry("shadow.copy.v1.msg.\(p).\(Namespaces.Message.SecretIncoming).7"))
        XCTAssertTrue(self.hasEntry("shadow.copy.v1.msg.\(p).\(Namespaces.Message.Local).8"))
    }

    func testMetaEntryChangesOnEveryRecordWrite() {
        self.on()
        self.cap(1)
        let key = "shadow.copy.v1.meta.\(self.peer.toInt64())"
        let first = self.entryData(key)
        XCTAssertNotNil(first)
        self.cap(2)
        let second = self.entryData(key)
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first, second)
        self.cap(3)
        XCTAssertNotEqual(second, self.entryData(key))
    }

    func testCollectionMinusOneGainsNothing() {
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(20))])
        self.cap(2, incoming: false)
        self.wait()
        Support.deleteFromHistory(self.fixture, ids: [MessageId(peerId: self.peer, namespace: Namespaces.Message.Cloud, id: 1)])
        XCTAssertTrue(self.entryKeys(collection: -1).isEmpty)
        XCTAssertFalse(self.entryKeys(collection: -3).isEmpty)
    }

    func testEveryCopyKeyBelongsToCollectionMinusThreeAndStartsWithTheCopyPrefix() {
        self.on()
        self.cap(1)
        for key in self.entryKeys(collection: -3) {
            XCTAssertTrue(key.hasPrefix("shadow.copy.v1."), key)
        }
    }

    func testPeerAppearsInCatalogOncePolicyIsSet() {
        self.on()
        XCTAssertEqual(self.fixture.transaction { t in Store.peerIdsWithCopy(transaction: t) } ?? [], [self.peer])
    }

    // MARK: - Ledger and attachments

    func testSavedAttachmentBytesAreInTheirKindBucket() {
        self.on(self.peer, Policy(enabled: true, saveStickersAndGifs: true))
        let kinds: [(Kind, Int)] = [(.video, 11), (.file, 22), (.voiceOrRoundVideo, 33), (.audio, 44), (.stickerOrGif, 55)]
        var media: [Media] = [self.image(900, bytes: self.bytes(66))]
        for (i, k) in kinds.enumerated() { media.append(self.file(Int64(500 + i), kind: k.0, bytes: self.bytes(k.1))) }
        self.cap(1, media: media)
        self.wait()
        let l = self.ledger()
        XCTAssertEqual(l.bytes(for: .photo), 66)
        for k in kinds { XCTAssertEqual(l.bytes(for: k.0), Int64(k.1), "\(k.0)") }
        XCTAssertEqual(l.textBytes, self.only().textBytes)
        XCTAssertEqual(l.totalBytes, l.textBytes + 66 + 11 + 22 + 33 + 44 + 55)
    }

    func testLedgerInvariantsHoldWithManyMessages() {
        self.on()
        for i in 1...6 {
            let media: [Media] = i % 2 == 0 ? [self.file(Int64(i), bytes: self.bytes(10 * i))] : []
            self.cap(Int32(i), media: media)
        }
        self.wait()
        let all = self.msgs()
        let l = self.ledger()
        XCTAssertEqual(l.textBytes, all.map { $0.textBytes }.reduce(0, +))
        var savedFileBytes: Int64 = 0
        for message in all {
            for a in message.attachments where a.kind == .file && a.status == .saved {
                savedFileBytes += a.byteSize
            }
        }
        XCTAssertEqual(l.bytes(for: .file), savedFileBytes)
        XCTAssertEqual(savedFileBytes, 10 * (2 + 4 + 6))
    }

    func testSavedAttachmentHasByteSizeAndMediaIndex() {
        self.on()
        self.cap(1, media: [TelegramMediaAction(action: .historyCleared), self.file(1, bytes: self.bytes(17))])
        self.wait()
        let a = self.only().attachments
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(a.first?.status, .saved)
        XCTAssertEqual(a.first?.byteSize, 17)
        XCTAssertEqual(a.first?.mediaIndex, 1)
        XCTAssertEqual(a.first?.kind, .file)
    }

    func testTwoAttachmentsOfOneMessage() {
        self.on()
        let d1 = self.bytes(12, 1)
        let d2 = self.bytes(34, 2)
        let id = self.cap(1, media: [self.file(1, bytes: d1), self.image(2, bytes: d2)])
        self.wait()
        let m = self.only()
        XCTAssertEqual(m.attachments.map { $0.status }, [.saved, .saved])
        XCTAssertEqual(m.attachments.map { $0.kind }, [.file, .photo])
        XCTAssertEqual(m.attachments.map { $0.mediaIndex }, [0, 1])
        XCTAssertEqual(Set(self.attachmentFiles(id).map { $0.data }), Set([d1, d2]))
        XCTAssertEqual(self.attachmentFiles(id).count, 2)
        XCTAssertFalse(m.hasIncompleteAttachments)
    }

    func testCopiedFileHasExactContentUnderTheDocumentedDirectory() {
        self.on()
        var data = Data()
        for i in 0..<1000 { data.append(UInt8(i % 251)) }
        let id = self.cap(1, media: [self.file(1, bytes: data)])
        self.wait()
        let files = self.attachmentFiles(id)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.data, data)
        XCTAssertTrue(files.first?.name.hasPrefix("att-") ?? false)
        XCTAssertFalse(self.stageDirectoriesExist())
    }

    func testPhotoPrimaryResourceIsStored() {
        self.on()
        let data = self.bytes(80, 4)
        let id = self.cap(1, media: [self.image(1, bytes: data)])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.kind }, [.photo])
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.attachmentFiles(id).map { $0.data }, [data])
        XCTAssertEqual(self.ledger().bytes(for: .photo), 80)
    }

    func testSourceFileIsLeftIntactInTheMediaBox() {
        self.on()
        let data = self.bytes(40, 6)
        let media = self.file(1, bytes: data)
        self.cap(1, media: [media])
        self.wait()
        let stored = self.fixture.postbox.mediaBox.resourceData(id: media.resource.id, pathExtension: nil, option: .complete(waitUntilFetchStatus: false), attemptSynchronously: true)
        let read = self.fixture.wait(stored)
        XCTAssertEqual(read?.complete, true)
        XCTAssertEqual(read.flatMap { FileManager.default.contents(atPath: $0.path) }, data)
    }

    func testNotDownloadedResourceBecomesUnavailableWithNoFabricatedBytes() {
        self.on()
        let id = self.cap(1, text: "caption", media: [self.file(1, bytes: nil, size: .some(100))])
        self.wait()
        let m = self.only()
        XCTAssertEqual(m.text, "caption")
        XCTAssertEqual(m.attachments.map { $0.status }, [.unavailable])
        XCTAssertEqual(m.attachments.first?.byteSize, 0)
        XCTAssertTrue(m.hasIncompleteAttachments)
        XCTAssertTrue(self.attachmentFiles(id).isEmpty)
        XCTAssertEqual(self.ledger().bytes(for: .file), 0)
        XCTAssertEqual(self.ledger().totalBytes, self.ledger().textBytes)
    }

    func testDeclaredSizeDifferingFromStoredLengthIsUnavailable() {
        self.on()
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(5), size: .some(9))])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.unavailable])
        XCTAssertTrue(self.attachmentFiles(id).isEmpty)
        XCTAssertEqual(self.ledger().bytes(for: .file), 0)
    }

    func testUnavailableAttachmentDoesNotSetASpaceStatus() {
        self.on()
        self.cap(1, media: [self.file(1, bytes: nil, size: .some(100))])
        self.wait()
        XCTAssertEqual(self.status(), .none)
    }

    func testUnknownDeclaredSizeIsCopiedWithActualLength() {
        self.on()
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(48), size: .some(nil))])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.only().attachments.first?.byteSize, 48)
        XCTAssertEqual(self.attachmentFiles(id).first?.data.count, 48)
        XCTAssertEqual(self.ledger().bytes(for: .file), 48)
    }

    func testBindTimeSizeLimitRecheckDeletesTheCopiedFile() {
        // Unknown declared size passes the capture-time decision while the stored total is below the limit;
        // the actual size exceeds it at bind time.
        self.on(self.peer, Policy(enabled: true, limit: .bytes(100_000)))
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(200_000), size: .some(nil))])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.skippedSizeLimit])
        XCTAssertTrue(self.attachmentFiles(id).isEmpty)
        XCTAssertEqual(self.ledger().bytes(for: .file), 0)
        XCTAssertEqual(self.status(), SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached))
        XCTAssertTrue(self.only().hasIncompleteAttachments)
    }

    func testBindTimeSizeLimitIsExemptForPinnedOverride() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(100_000), pinnedOverride: true))
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(200_000), size: .some(nil))], tags: [.pinned])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.attachmentFiles(id).first?.data.count, 200_000)
        XCTAssertEqual(self.status(), .none)
    }

    func testSecondAttachmentOfAMessageCountsTheFirstExpectedSize() {
        // limit leaves room for exactly one of the two attachments after the text.
        self.on(self.peer, Policy(enabled: true, limit: .bytes(5000)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(3000, 1)), self.file(2, bytes: self.bytes(3000, 2))])
        self.wait()
        let statuses = self.only().attachments.map { $0.status }
        XCTAssertEqual(statuses.filter { $0 == .saved }.count, 1)
        XCTAssertEqual(statuses.filter { $0 == .skippedSizeLimit }.count, 1)
        XCTAssertEqual(self.status(), SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached))
        XCTAssertEqual(self.ledger().bytes(for: .file), 3000)
    }

    func testSecondMessageSeesLedgerTotalForSizeLimit() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(5000)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(3000))])
        self.wait()
        self.cap(2, media: [self.file(2, bytes: self.bytes(3000))])
        self.wait()
        XCTAssertEqual(self.msgs().map { $0.attachments.map { $0.status } }, [[.saved], [.skippedSizeLimit]])
    }

    func testDeletedMessageBytesStillCountAgainstTheLimit() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(5000)))
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(3000))])
        self.wait()
        Support.deleteFromHistory(self.fixture, ids: [id])
        self.cap(2, media: [self.file(2, bytes: self.bytes(3000))])
        self.wait()
        XCTAssertEqual(self.msgs().last?.attachments.map { $0.status }, [.skippedSizeLimit])
    }

    // MARK: - Space status

    func testStatusIsNoneByDefault() {
        XCTAssertEqual(self.status(), .none)
        XCTAssertFalse(self.status().needsSpaceAttention)
        XCTAssertNil(self.status().reason)
        self.on()
        XCTAssertEqual(self.status(), .none)
    }

    func testSpaceStatusStructure() {
        let s = SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace)
        XCTAssertTrue(s.needsSpaceAttention)
        XCTAssertEqual(s.reason, .lowDeviceSpace)
        XCTAssertEqual(SoftgramChatLocalCopySpaceStatus(reason: nil), .none)
        XCTAssertFalse(SoftgramChatLocalCopySpaceStatus.none.needsSpaceAttention)
        XCTAssertNotEqual(SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached), SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace))
    }

    func testLowDeviceSpaceSkipsAttachmentKeepsTextAndSetsStatus() {
        Support.overrideFreeSpace(100)
        Support.setSpaceReserve(0)
        self.on()
        let id = self.cap(1, text: "kept", media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        let m = self.only()
        XCTAssertEqual(m.text, "kept")
        XCTAssertEqual(m.attachments.map { $0.status }, [.skippedLowSpace])
        XCTAssertTrue(m.hasIncompleteAttachments)
        XCTAssertTrue(self.attachmentFiles(id).isEmpty)
        XCTAssertEqual(self.ledger().bytes(for: .file), 0)
        XCTAssertEqual(self.status(), SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace))
        XCTAssertTrue(self.hasEntry("shadow.copy.v1.status.\(self.peer.toInt64())"))
    }

    func testFreeSpaceMustCoverSizePlusReserveExactlyInclusive() {
        Support.setSpaceReserve(64)
        self.on()
        Support.overrideFreeSpace(563)
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.skippedLowSpace])
        Support.overrideFreeSpace(564)
        self.cap(2, media: [self.file(2, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.msgs().last?.attachments.map { $0.status }, [.saved])
    }

    func testLowSpaceStatusClearsWhenALaterCopyIsSaved() {
        Support.overrideFreeSpace(100)
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.status(), SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace))
        Support.overrideFreeSpace(1 << 40)
        self.cap(2, media: [self.file(2, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.msgs().last?.attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.status(), .none)
        XCTAssertFalse(self.hasEntry("shadow.copy.v1.status.\(self.peer.toInt64())"))
    }

    func testLowSpaceStatusRemainsWhenALaterMessageHasNoSavedAttachment() {
        Support.overrideFreeSpace(100)
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        self.cap(2, text: "text only")
        XCTAssertEqual(self.status(), SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace))
    }

    func testSetPolicyClearsLowSpaceWhenFreeSpaceCoversReserve() {
        Support.overrideFreeSpace(100)
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        Support.overrideFreeSpace(10_000)
        Support.setSpaceReserve(1000)
        self.setPolicy(Policy(enabled: true))
        XCTAssertEqual(self.status(), .none)
    }

    func testSetPolicyKeepsLowSpaceWhileFreeSpaceBelowReserve() {
        Support.overrideFreeSpace(100)
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        Support.setSpaceReserve(1000)
        self.setPolicy(Policy(enabled: true, limit: .bytes(1)))
        XCTAssertEqual(self.status(), SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace))
    }

    func testSetPolicyDisablingClearsAnyStatus() {
        Support.overrideFreeSpace(100)
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertTrue(self.status().needsSpaceAttention)
        self.setPolicy(Policy(enabled: false))
        XCTAssertEqual(self.status(), .none)
    }

    func testSetPolicyDisablingClearsSizeLimitStatus() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(10)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.status().reason, .sizeLimitReached)
        var p = Policy(enabled: true, limit: .bytes(10))
        p.mode = .off
        self.setPolicy(p)
        XCTAssertEqual(self.status(), .none)
    }

    func testRaisingTheLimitClearsSizeLimitStatus() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(10)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.status().reason, .sizeLimitReached)
        self.setPolicy(Policy(enabled: true, limit: .bytes(10_000_000)))
        XCTAssertEqual(self.status(), .none)
    }

    func testRemovingTheBytesLimitClearsSizeLimitStatus() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(10)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        self.setPolicy(Policy(enabled: true, limit: .none))
        XCTAssertEqual(self.status(), .none)
    }

    func testSwitchingToADateLimitClearsSizeLimitStatus() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(10)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        self.setPolicy(Policy(enabled: true, limit: .fromDate(self.base)))
        XCTAssertEqual(self.status(), .none)
    }

    func testKeepingATightBytesLimitKeepsSizeLimitStatus() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(10)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertGreaterThanOrEqual(self.ledger().totalBytes, 10, "precondition: the text alone reaches the limit")
        self.setPolicy(Policy(enabled: true, limit: .bytes(10), saveFiles: false))
        XCTAssertEqual(self.status(), SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached))
    }

    func testSetPolicyNeverCreatesAStatus() {
        self.setPolicy(Policy(enabled: true, limit: .bytes(0)))
        XCTAssertEqual(self.status(), .none)
        self.cap(1, text: "text only")
        self.setPolicy(Policy(enabled: true, limit: .bytes(0)))
        self.setPolicy(Policy(enabled: false))
        XCTAssertEqual(self.status(), .none)
        XCTAssertFalse(self.hasEntry("shadow.copy.v1.status.\(self.peer.toInt64())"))
    }

    func testLaterLowSpaceEventReplacesSizeLimitReason() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(100_000)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(200_000))])
        self.wait()
        XCTAssertEqual(self.status().reason, .sizeLimitReached)
        Support.overrideFreeSpace(100)
        self.cap(2, media: [self.file(2, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.status().reason, .lowDeviceSpace)
    }

    func testLaterSizeLimitEventReplacesLowSpaceReason() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(100_000)))
        Support.overrideFreeSpace(100)
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.status().reason, .lowDeviceSpace)
        Support.overrideFreeSpace(nil)
        self.cap(2, media: [self.file(2, bytes: self.bytes(200_000))])
        self.wait()
        XCTAssertEqual(self.status().reason, .sizeLimitReached)
    }

    func testSizeLimitStatusIsNotClearedBySavingASmallerAttachment() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(100_000)))
        self.cap(1, media: [self.file(1, bytes: self.bytes(200_000))])
        self.wait()
        self.cap(2, media: [self.file(2, bytes: self.bytes(100))])
        self.wait()
        XCTAssertEqual(self.msgs().last?.attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.status().reason, .sizeLimitReached)
    }

    func testStatusIsPerPeer() {
        Support.overrideFreeSpace(100)
        self.on(self.peer)
        self.on(self.otherPeer)
        self.cap(1, peer: self.peer, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.status(self.peer).reason, .lowDeviceSpace)
        XCTAssertEqual(self.status(self.otherPeer), .none)
    }

    func testSpaceStatusIsNotAffectedByTextOnlyCapture() {
        self.on()
        self.cap(1)
        XCTAssertEqual(self.status(), .none)
    }

    // MARK: - Retry

    func testRetryAfterBytesArriveSavesTheAttachment() {
        self.on()
        let media = self.file(1, bytes: nil, size: .some(30))
        let id = self.cap(1, media: [media])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.unavailable])
        let data = self.bytes(30, 8)
        self.fixture.postbox.mediaBox.storeResourceData(media.resource.id, data: data, synchronous: true)
        self.retry()
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.attachmentFiles(id).map { $0.data }, [data])
        XCTAssertEqual(self.ledger().bytes(for: .file), 30)
        XCTAssertFalse(self.only().hasIncompleteAttachments)
    }

    func testRetryWithoutBytesKeepsItUnavailable() {
        self.on()
        self.cap(1, media: [self.file(1, bytes: nil, size: .some(30))])
        self.wait()
        self.retry()
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.unavailable])
        XCTAssertEqual(self.ledger().bytes(for: .file), 0)
    }

    func testRetryWorksAfterTheLiveMessageWasDeleted() {
        self.on()
        let media = self.file(1, bytes: nil, size: .some(20))
        let id = self.cap(1, media: [media])
        self.wait()
        Support.deleteFromHistory(self.fixture, ids: [id])
        let data = self.bytes(20, 2)
        self.fixture.postbox.mediaBox.storeResourceData(media.resource.id, data: data, synchronous: true)
        self.retry()
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.attachmentFiles(id).map { $0.data }, [data])
    }

    func testRetryRedecidesWithTheCurrentPolicyKindToggle() {
        self.on()
        self.cap(1, media: [self.file(1, bytes: nil, size: .some(20))])
        self.wait()
        self.setPolicy(Policy(enabled: true, saveFiles: false))
        self.retry()
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.skippedKindDisabled])
        XCTAssertFalse(self.only().hasIncompleteAttachments)
    }

    func testRetryRedecidesSizeSkippedAttachmentAfterLimitIsRaised() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(10)))
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.skippedSizeLimit])
        self.setPolicy(Policy(enabled: true, limit: .none))
        self.retry()
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.attachmentFiles(id).first?.data.count, 500)
        XCTAssertEqual(self.ledger().bytes(for: .file), 500)
    }

    func testRetryRetriesLowSpaceSkippedAttachmentOnceSpaceIsBack() {
        Support.overrideFreeSpace(100)
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.skippedLowSpace])
        Support.overrideFreeSpace(1 << 40)
        self.retry()
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
        XCTAssertEqual(self.status(), .none)
    }

    func testRetryLeavesSavedAttachmentsAndLedgerUntouched() {
        self.on()
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(15))])
        self.wait()
        let snapshot = self.msgs()
        let ledgerBefore = self.ledger()
        self.retry()
        self.retry()
        self.wait()
        XCTAssertEqual(self.msgs(), snapshot)
        XCTAssertEqual(self.ledger(), ledgerBefore)
        XCTAssertEqual(self.attachmentFiles(id).count, 1)
    }

    func testRetryOfAPeerWithoutACopyIsHarmless() {
        self.retry(self.otherPeer)
        XCTAssertEqual(self.count(self.otherPeer), 0)
    }

    func testRetryDeletesNothingOfOtherRecords() {
        self.on()
        self.cap(1, text: "plain")
        self.cap(2, media: [self.file(1, bytes: nil, size: .some(9))])
        self.wait()
        self.retry()
        self.wait()
        XCTAssertEqual(self.count(), 2)
    }

    func testEngineRetrySignalCompletes() {
        self.on()
        let media = self.file(1, bytes: nil, size: .some(12))
        self.cap(1, media: [media])
        self.wait()
        let data = self.bytes(12, 1)
        self.fixture.postbox.mediaBox.storeResourceData(media.resource.id, data: data, synchronous: true)
        XCTAssertTrue(self.runToCompletion(_internal_retryChatLocalCopyAttachments(postbox: self.fixture.postbox, peerId: self.peer)))
        self.wait()
        XCTAssertEqual(self.only().attachments.map { $0.status }, [.saved])
    }

    // MARK: - Observers

    func testMessageListSignalEmitsInitialAndReEmitsOnCapture() {
        self.on()
        self.cap(1)
        let recorder = self.fixture.observe(_internal_chatLocalCopyMessages(postbox: self.fixture.postbox, peerId: self.peer, offset: 0, limit: nil))
        recorder.wait { $0.last?.count == 1 }
        self.cap(2)
        let values = recorder.wait { $0.last?.count == 2 }
        XCTAssertEqual(values.last?.map { $0.id.id }, [1, 2])
    }

    func testMessageListSignalHonoursOffsetAndLimit() {
        self.on()
        for i in 1...5 { self.cap(Int32(i)) }
        let list = self.fixture.wait(_internal_chatLocalCopyMessages(postbox: self.fixture.postbox, peerId: self.peer, offset: 1, limit: 2))
        XCTAssertEqual(list?.map { $0.id.id }, [2, 3])
    }

    func testMessageListSignalReEmitsWhenAnAttachmentStatusChanges() {
        self.on()
        self.cap(1, media: [self.file(1, bytes: self.bytes(20))])
        let recorder = self.fixture.observe(_internal_chatLocalCopyMessages(postbox: self.fixture.postbox, peerId: self.peer, offset: 0, limit: nil))
        let values = recorder.wait { $0.last?.first?.attachments.first?.status == .saved }
        XCTAssertEqual(values.last?.first?.attachments.first?.status, .saved)
    }

    func testCountSignalTracksCapturesWithoutConsecutiveDuplicates() {
        self.on()
        let recorder = self.fixture.observe(_internal_chatLocalCopyMessageCount(postbox: self.fixture.postbox, peerId: self.peer))
        recorder.wait { $0.last == 0 }
        self.cap(1)
        recorder.wait { $0.last == 1 }
        let id = self.cap(2)
        Support.capture(self.fixture, ids: [id])
        let values = recorder.wait { $0.last == 2 }
        for pair in zip(values, values.dropFirst()) {
            XCTAssertNotEqual(pair.0, pair.1)
        }
        XCTAssertEqual(values.last, 2)
    }

    func testCountSignalIsUnchangedByDeletionOfHistory() {
        self.on()
        let id = self.cap(1)
        let recorder = self.fixture.observe(_internal_chatLocalCopyMessageCount(postbox: self.fixture.postbox, peerId: self.peer))
        recorder.wait { $0.last == 1 }
        Support.deleteFromHistory(self.fixture, ids: [id])
        self.cap(2)
        XCTAssertEqual(recorder.wait { $0.last == 2 }.last, 2)
        XCTAssertFalse(recorder.values.contains(0) && recorder.values.dropFirst().contains(0))
    }

    func testSpaceStatusSignalEmitsAndClears() {
        self.on(self.peer, Policy(enabled: true, limit: .bytes(10)))
        let recorder = self.fixture.observe(_internal_chatLocalCopySpaceStatus(postbox: self.fixture.postbox, peerId: self.peer))
        recorder.wait { $0.last == SoftgramChatLocalCopySpaceStatus.none }
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        recorder.wait { $0.last == SoftgramChatLocalCopySpaceStatus(reason: .sizeLimitReached) }
        self.setPolicy(Policy(enabled: true, limit: .none))
        let values = recorder.wait { $0.last == SoftgramChatLocalCopySpaceStatus.none && $0.count >= 3 }
        for pair in zip(values, values.dropFirst()) {
            XCTAssertNotEqual(pair.0, pair.1)
        }
    }

    func testSpaceStatusSignalSeesLowDeviceSpace() {
        Support.overrideFreeSpace(1)
        self.on()
        let recorder = self.fixture.observe(_internal_chatLocalCopySpaceStatus(postbox: self.fixture.postbox, peerId: self.peer))
        self.cap(1, media: [self.file(1, bytes: self.bytes(500))])
        recorder.wait { $0.last == SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace) }
    }

    // MARK: - Old archive is unaffected

    func testOldArchiveInventoryDoesNotCountCopyBytes() {
        let postbox = self.fixture.postbox!
        let before = self.fixture.transaction { t in SoftgramArchiveInventory.read(transaction: t, mediaBox: postbox.mediaBox)?.totalBytes } ?? nil
        self.on()
        self.cap(1, text: "some text", media: [self.file(1, bytes: self.bytes(10_000))])
        self.wait()
        let after = self.fixture.transaction { t in SoftgramArchiveInventory.read(transaction: t, mediaBox: postbox.mediaBox)?.totalBytes } ?? nil
        XCTAssertEqual(before, after)
        XCTAssertGreaterThan(self.ledger().totalBytes, 0)
    }

    func testCopyDirectoryIsOutsideTheOldShadowRoot() {
        self.on()
        let id = self.cap(1, media: [self.file(1, bytes: self.bytes(10))])
        self.wait()
        XCTAssertTrue(self.attachmentDirectory(id).hasPrefix(self.fixture.postbox.mediaBox.basePath + "-shadow-copy/"))
        XCTAssertFalse(self.attachmentDirectory(id).hasPrefix(self.fixture.postbox.mediaBox.basePath + "-shadow/"))
        XCTAssertEqual(self.attachmentFiles(id).count, 1)
    }

    // MARK: - End to end through the scripted server

    func testPushedIncomingMessageIsCopiedAndRemoteDeletionKeepsIt() {
        let user = self.seedUserChat(200)
        self.on(user)
        self.launchIdle()

        self.server.push(StateSyncApi.updateShortMessage(id: 101, userId: 200, pts: 101, date: self.baseDate + 2, text: "pushed text"))
        self.fixture.eventually { Support.count(self.fixture, peerId: user) == 1 }
        self.drainOperationQueue()
        let copied = Support.messages(self.fixture, peerId: user)
        XCTAssertEqual(copied.map { $0.text }, ["pushed text"])
        XCTAssertEqual(copied.first?.id, self.messageId(user, 101))
        XCTAssertTrue(copied.first?.isIncoming ?? false)
        XCTAssertNotNil(self.fixture.message(self.messageId(user, 101)))

        self.server.push(StateSyncApi.updates([
            .updateDeleteMessages(.init(messages: [101], pts: 102, ptsCount: 1))
        ], date: self.baseDate + 3, seq: 0))
        self.fixture.eventually { self.fixture.message(self.messageId(user, 101)) == nil }
        self.drainOperationQueue()
        XCTAssertEqual(Support.messages(self.fixture, peerId: user).map { $0.text }, ["pushed text"])
        XCTAssertEqual(Support.count(self.fixture, peerId: user), 1)
        let ledger = Support.state(self.fixture, peerId: user)?.ledger
        XCTAssertEqual(ledger?.textBytes, copied.first?.textBytes)
    }

    func testPushedMessageForAPeerWithoutACopyIsNotCopied() {
        let user = self.seedUserChat(200)
        self.launchIdle()
        self.server.push(StateSyncApi.updateShortMessage(id: 101, userId: 200, pts: 101, date: self.baseDate + 2, text: "nobody copies"))
        self.fixture.eventually { self.fixture.message(self.messageId(user, 101)) != nil }
        self.drainOperationQueue()
        XCTAssertEqual(Support.count(self.fixture, peerId: user), 0)
        XCTAssertTrue(self.entryKeys(collection: -3).isEmpty)
    }

    func testPushedMessagesAppendAcrossSeveralUpdates() {
        let user = self.seedUserChat(200)
        self.on(user)
        self.launchIdle()
        self.server.push(StateSyncApi.updateShortMessage(id: 101, userId: 200, pts: 101, date: self.baseDate + 2, text: "one"))
        self.fixture.eventually { Support.count(self.fixture, peerId: user) == 1 }
        self.drainOperationQueue()
        self.server.push(StateSyncApi.updateShortMessage(id: 102, userId: 200, pts: 102, date: self.baseDate + 3, text: "two"))
        self.fixture.eventually { Support.count(self.fixture, peerId: user) == 2 }
        XCTAssertEqual(Support.messages(self.fixture, peerId: user).map { $0.text }, ["one", "two"])
    }
}
