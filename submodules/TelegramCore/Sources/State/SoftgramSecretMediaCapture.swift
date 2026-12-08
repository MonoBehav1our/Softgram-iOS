import Foundation
import CryptoKit
import Postbox
import SwiftSignalKit

/// Private secret-media generations. Resource data is never copied to a plaintext
/// staging path; the open MediaBox reader keeps the original inode alive across purge.
/// This primitive is intentionally not wired to expiration or the UI yet.
enum SoftgramSecretMediaCapture {
    private static let queue = Queue(name: "SoftgramSecretMediaVaultCapture")

    private static func identity(messageId: MessageId, resourceId: MediaResourceId, generation: String) -> Data {
        let fields = [String(messageId.peerId.toInt64()), String(messageId.namespace), String(messageId.id), generation, resourceId.stringRepresentation]
        var result = Data()
        for field in fields {
            let bytes = Data(field.utf8)
            var size = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &size) { result.append(contentsOf: $0) }
            result.append(bytes)
        }
        return result
    }

    private static func directory(messageId: MessageId, generation: String, mediaBox: MediaBox) -> URL? {
        guard messageId.peerId.namespace == Namespaces.Peer.SecretChat, UUID(uuidString: generation) != nil else { return nil }
        return URL(fileURLWithPath: mediaBox.basePath + "-shadow-secret", isDirectory: true)
            .appendingPathComponent("\(messageId.peerId.toInt64())_\(messageId.namespace)_\(messageId.id).gen-\(generation)", isDirectory: true)
    }

    private static func destination(messageId: MessageId, resourceId: MediaResourceId, generation: String, mediaBox: MediaBox) -> URL? {
        guard let directory = directory(messageId: messageId, generation: generation, mediaBox: mediaBox) else { return nil }
        let hash = SHA256.hash(data: Data(resourceId.stringRepresentation.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash, isDirectory: false)
    }

    /// Enqueue before MediaBox's purge on its data queue. The completion runs on a
    /// background queue. Missing resources or a short read report failure.
    static func capture(messageId: MessageId, resourceId: MediaResourceId, generation: String,
                        mediaBox: MediaBox, key: SymmetricKey, completion: @escaping (Bool) -> Void) {
        guard let path = destination(messageId: messageId, resourceId: resourceId, generation: generation, mediaBox: mediaBox) else {
            completion(false)
            return
        }
        mediaBox.dataQueue.async {
            guard let reader = mediaBox.openCompleteResourceForShadow(resourceId) else {
                completion(false)
                return
            }
            queue.async {
                do {
                    let root = URL(fileURLWithPath: mediaBox.basePath + "-shadow-secret", isDirectory: true)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                } catch {
                    completion(false)
                    return
                }
                let saved = SoftgramSecretMediaVault.seal(size: reader.contentSize, key: key, identity: identity(messageId: messageId, resourceId: resourceId, generation: generation), destination: path) { offset, count in
                    if count == 0 { return Data() }
                    var data = Data(count: count)
                    let actual = data.withUnsafeMutableBytes { bytes in reader.read(bytes.baseAddress!, count: count, at: offset) }
                    return actual == count ? data : nil
                }
                completion(saved)
            }
        }
    }

    /// Provides authenticated bytes directly to a consumer; it creates no decrypted
    /// file. A caller must discard partial output on failure.
    static func read(messageId: MessageId, resourceId: MediaResourceId, generation: String,
                     mediaBox: MediaBox, key: SymmetricKey, consume: (Data) -> Bool) -> Bool {
        guard let path = destination(messageId: messageId, resourceId: resourceId, generation: generation, mediaBox: mediaBox) else { return false }
        return SoftgramSecretMediaVault.open(source: path, key: key, identity: identity(messageId: messageId, resourceId: resourceId, generation: generation), consume: consume)
    }

    static func remove(messageId: MessageId, generation: String, mediaBox: MediaBox) {
        guard let directory = directory(messageId: messageId, generation: generation, mediaBox: mediaBox) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    static func size(messageId: MessageId, generation: String, mediaBox: MediaBox) -> Int64 {
        guard let directory = directory(messageId: messageId, generation: generation, mediaBox: mediaBox),
              let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return urls.reduce(Int64(0)) { total, url in
            guard !url.lastPathComponent.hasPrefix(".vault-"),
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0 else { return total }
            let (sum, overflow) = total.addingReportingOverflow(Int64(size))
            return overflow ? Int64.max : sum
        }
    }
}
