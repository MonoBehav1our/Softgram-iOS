import Foundation
import CryptoKit
import XCTest
@testable import TelegramCore

final class SoftgramSecretMediaVaultTests: XCTestCase {
    func testAuthenticatedChunkRoundTripAndFailures() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("vault")
        let key = SymmetricKey(size: .bits256)
        let identity = Data("account/session/message/resource".utf8)
        let bytes = Data((0 ..< (SoftgramSecretMediaVault.chunkSize * 2 + 19)).map { UInt8(truncatingIfNeeded: $0) })
        XCTAssertTrue(SoftgramSecretMediaVault.seal(size: Int64(bytes.count), key: key, identity: identity, destination: file) { offset, count in
            return bytes.subdata(in: Int(offset) ..< Int(offset) + count)
        })
        let encrypted = try Data(contentsOf: file)
        XCTAssertNil(encrypted.range(of: bytes.prefix(128)))
        var decoded = Data()
        XCTAssertTrue(SoftgramSecretMediaVault.open(source: file, key: key, identity: identity) { data in decoded.append(data); return true })
        XCTAssertEqual(decoded, bytes)
        XCTAssertFalse(SoftgramSecretMediaVault.open(source: file, key: key, identity: Data("other".utf8)) { _ in true })
        XCTAssertFalse(SoftgramSecretMediaVault.open(source: file, key: SymmetricKey(size: .bits256), identity: identity) { _ in true })
        XCTAssertFalse(SoftgramSecretMediaVault.seal(size: 0, key: key, identity: identity, destination: file) { _, _ in Data() })
        var damaged = encrypted
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: file)
        XCTAssertFalse(SoftgramSecretMediaVault.open(source: file, key: key, identity: identity) { _ in true })
        try Data(encrypted.dropLast()).write(to: file)
        XCTAssertFalse(SoftgramSecretMediaVault.open(source: file, key: key, identity: identity) { _ in true })
    }

    func testZeroLengthAndShortRead() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let identity = Data("identity".utf8)
        let empty = root.appendingPathComponent("empty")
        XCTAssertTrue(SoftgramSecretMediaVault.seal(size: 0, key: key, identity: identity, destination: empty) { _, _ in Data() })
        XCTAssertTrue(SoftgramSecretMediaVault.open(source: empty, key: key, identity: identity) { $0.isEmpty })
        let short = root.appendingPathComponent("short")
        XCTAssertFalse(SoftgramSecretMediaVault.seal(size: 100, key: key, identity: identity, destination: short) { _, _ in Data() })
        XCTAssertFalse(FileManager.default.fileExists(atPath: short.path))
    }
}
