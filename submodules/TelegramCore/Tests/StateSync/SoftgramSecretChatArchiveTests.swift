import Foundation
import CryptoKit
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramSecretChatArchiveTests: StateSyncTestCase {
    func testVaultRejectsTamperingAndCrossSessionSubstitution() {
        let key = SymmetricKey(size: .bits256)
        let plaintext = Data("sensitive message".utf8)
        guard var ciphertext = SoftgramSecretVaultCipher.seal(plaintext, key: key, peerId: 10) else {
            XCTFail("Encryption failed")
            return
        }
        XCTAssertEqual(SoftgramSecretVaultCipher.open(ciphertext, key: key, peerId: 10), plaintext)
        XCTAssertNil(SoftgramSecretVaultCipher.open(ciphertext, key: key, peerId: 11))
        ciphertext[ciphertext.count - 1] ^= 1
        XCTAssertNil(SoftgramSecretVaultCipher.open(ciphertext, key: key, peerId: 10))
    }

    func testSessionsAndNamespacesAreDistinctAndManualRemovalIsFinal() {
        let key = SymmetricKey(size: .bits256)
        let contact = StateSyncFixture.userPeerId(850)
        let first = PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(851))
        let second = PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(852))
        self.fixture.seedPeers([
            StateSyncFixture.makeUser(id: contact, firstName: "Contact"),
            TelegramSecretChat(id: first, creationDate: self.baseDate, regularPeerId: contact, accessHash: 1, role: .creator, embeddedState: .active, messageAutoremoveTimeout: nil),
            TelegramSecretChat(id: second, creationDate: self.baseDate, regularPeerId: contact, accessHash: 2, role: .creator, embeddedState: .active, messageAutoremoveTimeout: nil)
        ])
        let incoming = MessageId(peerId: first, namespace: Namespaces.Message.SecretIncoming, id: 1)
        let outgoing = MessageId(peerId: first, namespace: Namespaces.Message.Local, id: 1)
        let otherSession = MessageId(peerId: second, namespace: Namespaces.Message.SecretIncoming, id: 1)
        self.fixture.transaction { transaction -> Void in
            for id in [incoming, outgoing, otherSession] {
                let message = StoreMessage(id: id, customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: self.baseDate, flags: [.Incoming], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: contact, text: "secret", attributes: [], media: [])
                let _ = transaction.addMessages([message], location: .Random)
            }
            let messages = [incoming, outgoing, otherSession].compactMap { transaction.getMessage($0) }
            XCTAssertEqual(messages.count, 3)
            SoftgramSecretChatArchive.scanAvailable(transaction: transaction, peerId: first, enabled: false, key: key)
            XCTAssertTrue(SoftgramSecretChatArchive.read(transaction: transaction, peerId: first, key: key)?.isEmpty == true)
            SoftgramSecretChatArchive.scanAvailable(transaction: transaction, peerId: first, enabled: true, key: key)
            SoftgramSecretChatArchive.scanAvailable(transaction: transaction, peerId: second, enabled: true, key: key)
            XCTAssertEqual(Set(SoftgramSecretChatArchive.catalog(transaction: transaction, key: key) ?? []), Set([first, second]))
            XCTAssertNotNil(SoftgramSecretChatArchive.remove(transaction: transaction, id: incoming, key: key))
            SoftgramSecretChatArchive.scanAvailable(transaction: transaction, peerId: first, enabled: true, key: key)
            let firstRecords = SoftgramSecretChatArchive.read(transaction: transaction, peerId: first, key: key) ?? []
            let secondRecords = SoftgramSecretChatArchive.read(transaction: transaction, peerId: second, key: key) ?? []
            let ciphertext = transaction.retrieveItemCacheEntry(id: SoftgramSecretChatArchive.vaultKey(first))!.data
            XCTAssertNil(ciphertext.range(of: Data("secret".utf8)))
            let wrongKey = SymmetricKey(size: .bits256)
            XCTAssertNil(SoftgramSecretChatArchive.read(transaction: transaction, peerId: first, key: wrongKey))
            XCTAssertNil(SoftgramSecretChatArchive.catalog(transaction: transaction, key: wrongKey))
            SoftgramSecretChatArchive.scanAvailable(transaction: transaction, peerId: first, enabled: true, key: wrongKey)
            XCTAssertEqual(transaction.retrieveItemCacheEntry(id: SoftgramSecretChatArchive.vaultKey(first))?.data, ciphertext)
            XCTAssertEqual(firstRecords.map(\.id), [outgoing])
            XCTAssertEqual(secondRecords.map(\.id), [otherSession])
        }
    }
}
