import Foundation
import CryptoKit
import Darwin

/// Authenticated, bounded-memory secret-media storage. Source bytes are read through an
/// already-open resource reader: no plaintext staging file or hard link is created.
/// Each independently authenticated chunk binds its position, full size and caller-supplied
/// identity, so chunks cannot be swapped between files, messages or sessions.
enum SoftgramSecretMediaVault {
    private static let magic = Data("SGSMV001".utf8)
    static let chunkSize = 256 * 1024
    private static let headerSize: UInt64 = 16
    private static let overhead: UInt64 = 28 // AES-GCM nonce + tag

    private static func encoded(_ value: UInt64) -> Data {
        var value = value.bigEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }

    private static func metadata(size: UInt64, index: UInt64, identity: Data) -> Data {
        var result = Data("softgram.secret.media.v1".utf8)
        result.append(encoded(UInt64(identity.count)))
        result.append(identity)
        result.append(encoded(size))
        result.append(encoded(index))
        return result
    }

    private static func chunkCount(size: UInt64) -> UInt64 {
        return size == 0 ? 1 : 1 + (size - 1) / UInt64(chunkSize)
    }

    private static func physicalSize(size: UInt64) -> UInt64? {
        let (extra, overflow1) = chunkCount(size: size).multipliedReportingOverflow(by: overhead)
        let (payload, overflow2) = size.addingReportingOverflow(extra)
        let (total, overflow3) = payload.addingReportingOverflow(headerSize)
        return overflow1 || overflow2 || overflow3 ? nil : total
    }

    /// `read` must return precisely the requested number of bytes, or nil on failure.
    /// A complete encrypted temporary file is atomically linked to a new destination;
    /// an existing vault entry is never replaced.
    static func seal(size: Int64, key: SymmetricKey, identity: Data, destination: URL,
                     read: (_ offset: Int64, _ count: Int) -> Data?) -> Bool {
        guard size >= 0, let expectedSize = physicalSize(size: UInt64(size)), expectedSize <= UInt64(Int64.max) else { return false }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".vault-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return false }
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            let file = try FileHandle(forWritingTo: temporary)
            defer { try? file.close() }
            try file.write(contentsOf: magic + encoded(UInt64(size)))
            var offset: Int64 = 0
            for index in 0 ..< chunkCount(size: UInt64(size)) {
                let count = Int(min(Int64(chunkSize), size - offset))
                guard let plaintext = read(offset, count), plaintext.count == count,
                      let encrypted = try AES.GCM.seal(plaintext, using: key, authenticating: metadata(size: UInt64(size), index: index, identity: identity)).combined,
                      encrypted.count == count + Int(overhead) else { return false }
                try file.write(contentsOf: encrypted)
                offset += Int64(count)
            }
            try file.synchronize()
            guard link(temporary.path, destination.path) == 0 else { return false }
            return true
        } catch {
            return false
        }
    }

    /// Delivers authenticated chunks in order without ever writing decrypted media to disk.
    /// The caller must discard any partial output if this returns false.
    static func open(source: URL, key: SymmetricKey, identity: Data,
                     consume: (_ plaintext: Data) -> Bool) -> Bool {
        do {
            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            guard let header = try file.read(upToCount: Int(headerSize)), header.count == Int(headerSize),
                  header.prefix(magic.count) == magic else { return false }
            let size = header.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            var fileStat = stat()
            guard size <= UInt64(Int64.max), let expected = physicalSize(size: size),
                  fstat(file.fileDescriptor, &fileStat) == 0, fileStat.st_size >= 0,
                  UInt64(fileStat.st_size) == expected else { return false }
            var remaining = size
            for index in 0 ..< chunkCount(size: size) {
                let count = Int(min(UInt64(chunkSize), remaining))
                guard let encrypted = try file.read(upToCount: count + Int(overhead)), encrypted.count == count + Int(overhead),
                      let box = try? AES.GCM.SealedBox(combined: encrypted),
                      let plaintext = try? AES.GCM.open(box, using: key, authenticating: metadata(size: size, index: index, identity: identity)),
                      plaintext.count == count, consume(plaintext) else { return false }
                remaining -= UInt64(count)
            }
            return remaining == 0
        } catch {
            return false
        }
    }
}
