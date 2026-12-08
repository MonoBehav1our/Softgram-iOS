import Foundation
import CryptoKit
import Postbox
import SwiftSignalKit

// Step L: ONE shared, content-addressed media pool for the whole Shadow Storage (per-chat local copies and the general
// deleted-message archive, ordinary and secret chats alike). Contract: docs/contracts/step-l-media-pool.md.
//
// Files: `<mediaBox.basePath>-shadow-pool/blobs/<first two hex>/<sha256 hex>`; archive manifests in
// `<mediaBox.basePath>-shadow-pool/manifests/<owner key>`. Reference counts: item-cache collection -3 (NEVER -1), keys
// `shadow.copy.v1.pool.b.<3 hex>` (bucket of entries), `shadow.copy.v1.pool.stats`, `shadow.copy.v1.pool.peer.<peer>`.
// Only values of Int32/Int64/String and flat arrays of flat structs are encoded (the CodableEntry encoder traps on
// Int and dictionaries).
//
// Protocol: a blob is written (and "held" in memory) BEFORE any reference exists; the reference is added in the very
// transaction that publishes the record / the generation directory (add-ref-before-publish); a reference is removed in
// the transaction that removes the record (or after the directory/manifest were deleted), and the blob file is unlinked
// only AFTER that transaction committed and only when its count is still zero and nobody holds it (remove-ref-after-
// delete). A crash can therefore only leave an orphan file or a too high count, both repaired by `reconcile`, never a
// reference to a missing file.

struct SoftgramMediaPoolEntry: Codable, Equatable {
    var hash: String
    var count: Int64
    var length: Int64
}

private struct SoftgramMediaPoolBucket: Codable {
    var entries: [SoftgramMediaPoolEntry]
}

struct SoftgramMediaPoolStats: Codable, Equatable {
    /// Distinct referenced blobs.
    var files: Int64
    /// Sum of their lengths: the real disk usage of the pool (every file counted once).
    var bytes: Int64
}

/// Per peer: logical bytes of the peer's saved attachments that live in the pool (a subset of its ledger).
struct SoftgramMediaPoolPeerStats: Codable, Equatable {
    var files: Int64
    var bytes: Int64
}

struct SoftgramMediaPoolManifestEntry: Codable, Equatable {
    var name: String
    var hash: String
    var length: Int64
}

private struct SoftgramMediaPoolManifest: Codable {
    var entries: [SoftgramMediaPoolManifestEntry]
}

struct SoftgramMediaPoolReconcileReport: Equatable {
    var orphanBlobsRemoved: Int
    var orphanManifestsRemoved: Int
    var countsCorrected: Int
    var referencedBlobs: Int
    var missingBlobs: Int
}

enum SoftgramMediaPool {
    enum Placement {
        case placed(hash: String, length: Int64, isNew: Bool)
        case lowSpace
        case failed
    }

    static let collectionId: ItemCacheCollectionId = -3
    static let statsKey = ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.pool.stats"))

    static func bucketKey(hash: String) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.pool.b." + String(hash.prefix(3))))
    }

    static func peerKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.pool.peer.\(peerId.toInt64())"))
    }

    // MARK: Paths

    static func root(mediaBox: MediaBox) -> String {
        return mediaBox.basePath + "-shadow-pool"
    }

    static func blobsRoot(mediaBox: MediaBox) -> String {
        return self.root(mediaBox: mediaBox) + "/blobs"
    }

    static func manifestsRoot(mediaBox: MediaBox) -> String {
        return self.root(mediaBox: mediaBox) + "/manifests"
    }

    static func isValidHash(_ hash: String) -> Bool {
        guard hash.utf8.count == 64 else { return false }
        return hash.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func blobPath(mediaBox: MediaBox, hash: String) -> String {
        return self.blobsRoot(mediaBox: mediaBox) + "/" + String(hash.prefix(2)) + "/" + hash
    }

    /// Name of the manifest of an archive generation; equals the last component of the generation directory.
    static func ownerKey(messageId: MessageId, generation: String) -> String {
        return "\(messageId.peerId.toInt64())_\(messageId.namespace)_\(messageId.id).gen-\(generation)"
    }

    static func archiveDirectory(mediaBox: MediaBox, ownerKey: String) -> String {
        return mediaBox.basePath + "-shadow/" + ownerKey
    }

    // MARK: Holds (in memory, protect a blob that was written but is not referenced yet)

    private static let lock = NSLock()
    private static var holds: [String: Int] = [:]
    private static var reconcileScheduled = Set<String>()

    private static func beginHold(_ hash: String) {
        self.lock.lock(); defer { self.lock.unlock() }
        self.holds[hash, default: 0] += 1
    }

    static func endHolds(_ hashes: [String]) {
        self.lock.lock(); defer { self.lock.unlock() }
        for hash in hashes {
            if let value = self.holds[hash] {
                if value <= 1 { self.holds.removeValue(forKey: hash) } else { self.holds[hash] = value - 1 }
            }
        }
    }

    static func isHeld(_ hash: String) -> Bool {
        self.lock.lock(); defer { self.lock.unlock() }
        return (self.holds[hash] ?? 0) > 0
    }

    // MARK: Files

    static func hashFile(path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            var finished = false
            let ok: Bool = autoreleasepool {
                guard let data = try? handle.read(upToCount: 1 << 20) else { return false }
                if data.isEmpty { finished = true } else { hasher.update(data: data) }
                return true
            }
            if !ok { return nil }
            if finished { break }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sync(path: String) {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return }
        if fcntl(descriptor, F_FULLFSYNC) != 0 {
            _ = fsync(descriptor)
        }
        close(descriptor)
    }

    /// Hashes the staged file (a hard link to a finished media box file) and makes sure the blob exists. A blob that is
    /// already there costs nothing: `hasSpace` is asked only for NEW bytes. On `.placed` the hash is HELD: the caller
    /// must call `endHolds` after the transaction that references (or abandons) it, then `collect`.
    static func place(mediaBox: MediaBox, stagedPath: String, hasSpace: (Int64) -> Bool) -> Placement {
        guard let hash = self.hashFile(path: stagedPath),
              let length = mediaBox.shadowResourceContentSize(path: stagedPath), length >= 0 else { return .failed }
        self.beginHold(hash)
        let blob = self.blobPath(mediaBox: mediaBox, hash: hash)
        if let existing = mediaBox.shadowResourceContentSize(path: blob), existing == length {
            return .placed(hash: hash, length: length, isNew: false)
        }
        guard hasSpace(length) else {
            self.endHolds([hash])
            return .lowSpace
        }
        let directory = (blob as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            self.endHolds([hash])
            return .failed
        }
        guard mediaBox.finishShadowResource(stagedPath: stagedPath, destinationPath: blob, requireEncryption: false),
              let stored = mediaBox.shadowResourceContentSize(path: blob), stored == length else {
            self.endHolds([hash])
            return .failed
        }
        self.sync(path: blob)
        self.sync(path: directory)
        return .placed(hash: hash, length: length, isNew: true)
    }

    /// Makes `path` another name of the blob (a hard link: no extra disk; a copy only when linking is impossible).
    static func linkBlob(mediaBox: MediaBox, hash: String, to path: String) -> Bool {
        let blob = self.blobPath(mediaBox: mediaBox, hash: hash)
        guard FileManager.default.fileExists(atPath: blob) else { return false }
        let directory = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.removeItem(atPath: path)
        if Darwin.link(blob, path) == 0 { return true }
        return (try? FileManager.default.copyItem(atPath: blob, toPath: path)) != nil
    }

    static func blobLength(mediaBox: MediaBox, hash: String) -> Int64? {
        guard self.isValidHash(hash) else { return nil }
        return mediaBox.shadowResourceContentSize(path: self.blobPath(mediaBox: mediaBox, hash: hash))
    }

    // MARK: Index (inside transactions)

    private static func readBucket(transaction: Transaction, hash: String) -> [SoftgramMediaPoolEntry] {
        return transaction.retrieveItemCacheEntry(id: self.bucketKey(hash: hash))?.get(SoftgramMediaPoolBucket.self)?.entries ?? []
    }

    private static func writeBucket(transaction: Transaction, hash: String, entries: [SoftgramMediaPoolEntry]) {
        let key = self.bucketKey(hash: hash)
        if entries.isEmpty {
            if transaction.retrieveItemCacheEntry(id: key) != nil {
                transaction.removeItemCacheEntry(id: key)
            }
        } else if let entry = CodableEntry(SoftgramMediaPoolBucket(entries: entries)) {
            transaction.putItemCacheEntry(id: key, entry: entry)
        }
    }

    static func refCount(transaction: Transaction, hash: String) -> Int64 {
        return self.readBucket(transaction: transaction, hash: hash).first(where: { $0.hash == hash })?.count ?? 0
    }

    static func stats(transaction: Transaction) -> SoftgramMediaPoolStats {
        return transaction.retrieveItemCacheEntry(id: self.statsKey)?.get(SoftgramMediaPoolStats.self) ?? SoftgramMediaPoolStats(files: 0, bytes: 0)
    }

    private static func writeStats(transaction: Transaction, _ stats: SoftgramMediaPoolStats) {
        if let entry = CodableEntry(stats) {
            transaction.putItemCacheEntry(id: self.statsKey, entry: entry)
        }
    }

    private static func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? (b > 0 ? Int64.max : 0) : max(0, sum)
    }

    /// Adds one reference. Must run in the transaction that publishes the referencing record.
    static func addRef(transaction: Transaction, hash: String, length: Int64) {
        guard self.isValidHash(hash) else { return }
        var entries = self.readBucket(transaction: transaction, hash: hash)
        if let index = entries.firstIndex(where: { $0.hash == hash }) {
            entries[index].count += 1
        } else {
            entries.append(SoftgramMediaPoolEntry(hash: hash, count: 1, length: max(0, length)))
            var stats = self.stats(transaction: transaction)
            stats.files += 1
            stats.bytes = self.saturatingAdd(stats.bytes, max(0, length))
            self.writeStats(transaction: transaction, stats)
        }
        self.writeBucket(transaction: transaction, hash: hash, entries: entries)
    }

    /// Removes one reference; returns true when the count reached zero (the caller then runs `collect` AFTER the commit).
    @discardableResult
    static func releaseRef(transaction: Transaction, hash: String) -> Bool {
        guard self.isValidHash(hash) else { return false }
        var entries = self.readBucket(transaction: transaction, hash: hash)
        guard let index = entries.firstIndex(where: { $0.hash == hash }) else { return true }
        if entries[index].count > 1 {
            entries[index].count -= 1
            self.writeBucket(transaction: transaction, hash: hash, entries: entries)
            return false
        }
        let length = entries[index].length
        entries.remove(at: index)
        self.writeBucket(transaction: transaction, hash: hash, entries: entries)
        var stats = self.stats(transaction: transaction)
        stats.files = max(0, stats.files - 1)
        stats.bytes = max(0, stats.bytes - length)
        self.writeStats(transaction: transaction, stats)
        return true
    }

    /// Unlinks the blobs of `hashes` whose count is zero and that nobody holds. Run in a transaction that starts AFTER the
    /// one that dropped the references committed.
    static func collect(transaction: Transaction, mediaBox: MediaBox, hashes: [String]) {
        for hash in Set(hashes) where self.isValidHash(hash) {
            guard self.refCount(transaction: transaction, hash: hash) == 0, !self.isHeld(hash) else { continue }
            try? FileManager.default.removeItem(atPath: self.blobPath(mediaBox: mediaBox, hash: hash))
        }
    }

    /// Ends the holds of `hashes` and collects those that stayed unreferenced.
    static func finishHolds(postbox: Postbox, hashes: [String]) {
        guard !hashes.isEmpty else { return }
        self.endHolds(hashes)
        let mediaBox = postbox.mediaBox
        let _ = postbox.transaction { transaction -> Void in
            self.collect(transaction: transaction, mediaBox: mediaBox, hashes: hashes)
        }.start()
    }

    static func collect(postbox: Postbox, hashes: [String]) {
        guard !hashes.isEmpty else { return }
        let mediaBox = postbox.mediaBox
        let _ = postbox.transaction { transaction -> Void in
            self.collect(transaction: transaction, mediaBox: mediaBox, hashes: hashes)
        }.start()
    }

    // MARK: Per-peer pooled bytes

    static func peerStats(transaction: Transaction, peerId: PeerId) -> SoftgramMediaPoolPeerStats {
        return transaction.retrieveItemCacheEntry(id: self.peerKey(peerId))?.get(SoftgramMediaPoolPeerStats.self) ?? SoftgramMediaPoolPeerStats(files: 0, bytes: 0)
    }

    static func adjustPeer(transaction: Transaction, peerId: PeerId, files: Int64, bytes: Int64) {
        var value = self.peerStats(transaction: transaction, peerId: peerId)
        value.files = max(0, value.files + files)
        value.bytes = self.saturatingAdd(value.bytes, bytes)
        if value.files == 0 && value.bytes == 0 {
            if transaction.retrieveItemCacheEntry(id: self.peerKey(peerId)) != nil {
                transaction.removeItemCacheEntry(id: self.peerKey(peerId))
            }
        } else if let entry = CodableEntry(value) {
            transaction.putItemCacheEntry(id: self.peerKey(peerId), entry: entry)
        }
    }

    // MARK: Archive generations (manifest files)

    /// Writes (atomically, durably) the manifest of a generation BEFORE its directory is renamed into place.
    static func writeManifest(mediaBox: MediaBox, ownerKey: String, entries: [SoftgramMediaPoolManifestEntry]) -> Bool {
        let directory = self.manifestsRoot(mediaBox: mediaBox)
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(SoftgramMediaPoolManifest(entries: entries))
            let path = directory + "/" + ownerKey
            let temporary = path + "." + UUID().uuidString + ".shadowtmp"
            try data.write(to: URL(fileURLWithPath: temporary), options: [.atomic])
            guard rename(temporary, path) == 0 else {
                try? FileManager.default.removeItem(atPath: temporary)
                return false
            }
            self.sync(path: path)
            self.sync(path: directory)
            return true
        } catch {
            return false
        }
    }

    static func removeManifestFile(mediaBox: MediaBox, ownerKey: String) {
        try? FileManager.default.removeItem(atPath: self.manifestsRoot(mediaBox: mediaBox) + "/" + ownerKey)
    }

    static func readManifest(mediaBox: MediaBox, ownerKey: String) -> [SoftgramMediaPoolManifestEntry]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: self.manifestsRoot(mediaBox: mediaBox) + "/" + ownerKey)),
              let manifest = try? JSONDecoder().decode(SoftgramMediaPoolManifest.self, from: data) else { return nil }
        return manifest.entries.filter { self.isValidHash($0.hash) }
    }

    /// Adds the references of a generation whose manifest is on disk and whose directory was just renamed into place.
    static func addRefs(transaction: Transaction, entries: [SoftgramMediaPoolManifestEntry]) {
        for entry in entries {
            self.addRef(transaction: transaction, hash: entry.hash, length: entry.length)
        }
    }

    /// Releases the references of an archive generation whose directory has been deleted. The manifest file is deleted
    /// BEFORE the counts drop (a crash in between leaks a count, never loses a file). Idempotent: a second call finds no
    /// manifest. Returns the hashes that reached zero (pass them to `collect` after the commit).
    static func releaseGeneration(transaction: Transaction, mediaBox: MediaBox, ownerKey: String) -> [String] {
        guard let entries = self.readManifest(mediaBox: mediaBox, ownerKey: ownerKey) else {
            self.removeManifestFile(mediaBox: mediaBox, ownerKey: ownerKey)
            return []
        }
        self.removeManifestFile(mediaBox: mediaBox, ownerKey: ownerKey)
        var zeroed: [String] = []
        for entry in entries where self.releaseRef(transaction: transaction, hash: entry.hash) {
            zeroed.append(entry.hash)
        }
        return zeroed
    }

    static func releaseGenerations(transaction: Transaction, mediaBox: MediaBox, references: [SoftgramShadowMediaReference]) -> [String] {
        var zeroed: [String] = []
        for reference in references {
            for case let generation? in reference.generations {
                zeroed += self.releaseGeneration(transaction: transaction, mediaBox: mediaBox, ownerKey: self.ownerKey(messageId: reference.messageId, generation: generation))
            }
        }
        return zeroed
    }

    // MARK: New bytes (free-space checks and the "delete for companion" estimate)

    /// Bytes that saving these resources would ADD to the pool: a resource whose file is complete in the media box and
    /// whose content is already pooled costs nothing; others cost their length (`expectedSizes` for incomplete ones).
    /// Blocks on the media box data queue briefly (hard links) and hashes on the calling queue: call off the main queue.
    static func newBytes(mediaBox: MediaBox, resources: [TelegramMediaResource], expectedSizes: [MediaResourceId: Int64]) -> Int64 {
        var total: Int64 = 0
        var seen = Set<String>()
        let stage = self.root(mediaBox: mediaBox) + "/tmp-estimate-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: stage) }
        for (index, resource) in resources.enumerated() {
            let path = stage + "/\(index)"
            var staged = false
            mediaBox.dataQueue.sync {
                staged = mediaBox.stageCompleteResourceForShadow(resource.id, stagedPath: path, requireEncryption: false)
            }
            if staged, let hash = self.hashFile(path: path), let length = mediaBox.shadowResourceContentSize(path: path) {
                if !seen.insert(hash).inserted { continue }
                if let existing = mediaBox.shadowResourceContentSize(path: self.blobPath(mediaBox: mediaBox, hash: hash)), existing == length { continue }
                total = self.saturatingAdd(total, length)
            } else if let size = expectedSizes[resource.id] ?? resource.size, size > 0 {
                total = self.saturatingAdd(total, size)
            }
        }
        return total
    }

    // MARK: Reconcile

    private struct Counted {
        var count: Int64
        var length: Int64
    }

    /// Recounts every reference from the records (per-chat copies: saved attachments with a `poolHash`; archive: manifests
    /// whose generation directory exists), rewrites index, stats and per-peer stats to the recount and deletes the
    /// orphans the pool owns (blobs nobody references and nobody holds, manifests of missing directories, stale temporary
    /// files). It never touches a live media box resource. One transaction: no concurrent writer can interleave.
    @discardableResult
    static func reconcile(transaction: Transaction, mediaBox: MediaBox) -> SoftgramMediaPoolReconcileReport {
        var counts: [String: Counted] = [:]
        var perPeer: [PeerId: SoftgramMediaPoolPeerStats] = [:]
        let peerIds = SoftgramChatLocalCopyStore.peerIdsWithCopy(transaction: transaction)
        for peerId in peerIds {
            for id in SoftgramChatLocalCopyStore.messageIds(transaction: transaction, peerId: peerId) {
                guard let record = SoftgramChatLocalCopyStore.readRecord(transaction: transaction, id: id) else { continue }
                for attachment in record.attachments where attachment.state == SoftgramChatLocalCopyAttachment.Status.saved.rawValue {
                    guard let hash = attachment.poolHash, self.isValidHash(hash) else { continue }
                    let length = attachment.poolLength ?? attachment.savedBytes
                    var counted = counts[hash] ?? Counted(count: 0, length: length)
                    counted.count += 1
                    counts[hash] = counted
                    var stats = perPeer[peerId] ?? SoftgramMediaPoolPeerStats(files: 0, bytes: 0)
                    stats.files += 1
                    stats.bytes = self.saturatingAdd(stats.bytes, length)
                    perPeer[peerId] = stats
                }
            }
        }
        var orphanManifests = 0
        let manifests = self.manifestsRoot(mediaBox: mediaBox)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: manifests)) ?? [] {
            let path = manifests + "/" + name
            if name.hasSuffix(".shadowtmp") {
                if let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date, date < Date().addingTimeInterval(-3600) {
                    try? FileManager.default.removeItem(atPath: path)
                }
                continue
            }
            guard FileManager.default.fileExists(atPath: self.archiveDirectory(mediaBox: mediaBox, ownerKey: name)),
                  let entries = self.readManifest(mediaBox: mediaBox, ownerKey: name) else {
                try? FileManager.default.removeItem(atPath: path)
                orphanManifests += 1
                continue
            }
            for entry in entries {
                var counted = counts[entry.hash] ?? Counted(count: 0, length: entry.length)
                counted.count += 1
                counts[entry.hash] = counted
            }
        }

        var corrected = 0
        var grouped: [String: [SoftgramMediaPoolEntry]] = [:]
        for (hash, counted) in counts {
            grouped[String(hash.prefix(3)), default: []].append(SoftgramMediaPoolEntry(hash: hash, count: counted.count, length: counted.length))
        }
        for index in 0 ..< 4096 {
            let prefix = String(format: "%03x", index)
            let key = ItemCacheEntryId(collectionId: self.collectionId, key: ValueBoxKey("shadow.copy.v1.pool.b." + prefix))
            let existing = transaction.retrieveItemCacheEntry(id: key)?.get(SoftgramMediaPoolBucket.self)?.entries ?? []
            let wanted = (grouped[prefix] ?? []).sorted { $0.hash < $1.hash }
            if existing.sorted(by: { $0.hash < $1.hash }) == wanted { continue }
            corrected += 1
            if wanted.isEmpty {
                transaction.removeItemCacheEntry(id: key)
            } else if let entry = CodableEntry(SoftgramMediaPoolBucket(entries: wanted)) {
                transaction.putItemCacheEntry(id: key, entry: entry)
            }
        }

        var orphanBlobs = 0
        var existingBlobs = Set<String>()
        let blobs = self.blobsRoot(mediaBox: mediaBox)
        for directory in (try? FileManager.default.contentsOfDirectory(atPath: blobs)) ?? [] {
            let directoryPath = blobs + "/" + directory
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directoryPath)) ?? [] {
                let path = directoryPath + "/" + name
                if self.isValidHash(name) {
                    if counts[name] == nil && !self.isHeld(name) {
                        try? FileManager.default.removeItem(atPath: path)
                        orphanBlobs += 1
                    } else {
                        existingBlobs.insert(name)
                    }
                } else if name.hasSuffix(".shadowtmp") {
                    if let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date, date < Date().addingTimeInterval(-3600) {
                        try? FileManager.default.removeItem(atPath: path)
                    }
                }
            }
        }

        var stats = SoftgramMediaPoolStats(files: 0, bytes: 0)
        var missing = 0
        for (hash, counted) in counts {
            if existingBlobs.contains(hash) {
                stats.files += 1
                stats.bytes = self.saturatingAdd(stats.bytes, counted.length)
            } else {
                missing += 1
            }
        }
        if self.stats(transaction: transaction) != stats {
            self.writeStats(transaction: transaction, stats)
            corrected += 1
        }
        for peerId in peerIds {
            let wanted = perPeer[peerId] ?? SoftgramMediaPoolPeerStats(files: 0, bytes: 0)
            if self.peerStats(transaction: transaction, peerId: peerId) != wanted {
                corrected += 1
                if wanted.files == 0 && wanted.bytes == 0 {
                    transaction.removeItemCacheEntry(id: self.peerKey(peerId))
                } else if let entry = CodableEntry(wanted) {
                    transaction.putItemCacheEntry(id: self.peerKey(peerId), entry: entry)
                }
            }
        }
        return SoftgramMediaPoolReconcileReport(orphanBlobsRemoved: orphanBlobs, orphanManifestsRemoved: orphanManifests, countsCorrected: corrected, referencedBlobs: counts.count, missingBlobs: missing)
    }

    /// Runs `reconcile` once per process and media box, shortly after the first use (never on the launch path).
    static func scheduleReconcile(postbox: Postbox, delay: Double = 30.0) {
        let key = postbox.mediaBox.basePath
        self.lock.lock()
        let first = self.reconcileScheduled.insert(key).inserted
        self.lock.unlock()
        guard first else { return }
        // Weak: the delayed closure must not keep the Postbox alive (tests and account teardown expect it released).
        Queue.concurrentDefaultQueue().after(delay) { [weak postbox] in
            guard let postbox = postbox else {
                return
            }
            let mediaBox = postbox.mediaBox
            let _ = postbox.transaction { transaction -> Void in
                self.reconcile(transaction: transaction, mediaBox: mediaBox)
            }.start()
        }
    }

    /// Test seam: lets a test run the once-per-process schedule again.
    static func resetReconcileScheduleForTesting() {
        self.lock.lock(); defer { self.lock.unlock() }
        self.reconcileScheduled.removeAll()
    }
}
