import Foundation
import Postbox

// Local copies (docs/shadow-storage-local-copies-design.md): the continuous per-peer copy lives in item-cache collection -3
// and in `<basePath>-shadow-copy`, which this file never reads, counts, evicts or removes. Those records are pinned by
// construction; the old global archive limit neither counts nor evicts them. Keep it that way.
/// A point-in-time inventory. Callers must revalidate it before deleting anything: media
/// capture and filesystem cleanup can continue after the transaction ends.
struct SoftgramArchiveInventory {
    let candidates: [SoftgramEvictionCandidate]
    let references: [MessageId: [SoftgramShadowMediaReference]]
    let deleted: [PeerId: [SoftgramArchivedMessage]]
    let revisions: [MessageId: [SoftgramMessageRevision]]
    let peerBytes: [PeerId: Int64]
    let totalBytes: Int64
    let retainedBytes: Int64

    /// Postbox objects are keyed field streams; nested arrays and dictionaries carry
    /// bounded object envelopes. Validate before any decoder can scan corrupt keys or
    /// allocate an attacker-controlled count. Byte fields remain opaque by design.
    private static func validateObject(_ data: [UInt8], start: Int, end: Int, depth: Int) -> Bool {
        guard depth <= 64 else { return false }
        var cursor = start
        func take(_ size: Int) -> Bool {
            guard size >= 0, size <= end - cursor else { return false }
            cursor += size
            return true
        }
        func count() -> Int? {
            guard end - cursor >= 4 else { return nil }
            let bits = UInt32(data[cursor]) | (UInt32(data[cursor + 1]) << 8) | (UInt32(data[cursor + 2]) << 16) | (UInt32(data[cursor + 3]) << 24)
            cursor += 4
            let value = Int32(bitPattern: bits)
            return value >= 0 ? Int(value) : nil
        }
        func object() -> Bool {
            guard take(4), let length = count(), length <= end - cursor else { return false }
            let objectEnd = cursor + length
            guard validateObject(data, start: cursor, end: objectEnd, depth: depth + 1) else { return false }
            cursor = objectEnd
            return true
        }
        while cursor < end {
            let keyLength = Int(data[cursor])
            guard keyLength <= 127, take(1), take(keyLength), cursor < end else { return false }
            let type = data[cursor]
            guard take(1) else { return false }
            switch type {
            case 0: if !take(4) { return false }
            case 1, 3: if !take(8) { return false }
            case 2: if !take(1) { return false }
            case 4, 10:
                guard let length = count(), take(length) else { return false }
            case 5:
                if !object() { return false }
            case 6, 7:
                let width = type == 6 ? 4 : 8
                guard let length = count(), length <= (end - cursor) / width, take(length * width) else { return false }
            case 8, 9:
                guard let length = count() else { return false }
                let multiplier = type == 9 ? 2 : 1
                guard length <= (end - cursor) / (8 * multiplier) else { return false }
                for _ in 0 ..< length {
                    if !object() || (type == 9 && !object()) { return false }
                }
            case 11: break
            case 12, 13:
                guard let length = count(), length <= (end - cursor) / 4 else { return false }
                for _ in 0 ..< length {
                    guard let size = count(), take(size) else { return false }
                }
            default: return false
            }
        }
        return cursor == end
    }

    static func validatePostboxObjectData(_ payload: Data) -> Bool {
        let data = [UInt8](payload)
        return validateObject(data, start: 0, end: data.count, depth: 0)
    }

    /// Validates the complete outer array before handing it to PostboxDecoder, whose
    /// array reader otherwise reserves an untrusted element count before checking bounds.
    static func decodeRecords<T: Decodable>(_ type: T.Type, from entry: CodableEntry) -> [T]? {
        let data = [UInt8](entry.data)
        guard data.count >= 7, data[0] == 1, data[1] == 95, data[2] == 8 else { return nil }
        func readInt32(_ offset: Int) -> Int32 {
            let value = UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8) | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
            return Int32(bitPattern: value)
        }
        let count = readInt32(3)
        guard count >= 0, Int(count) <= (data.count - 7) / 8 else { return nil }
        var offset = 7
        for _ in 0 ..< Int(count) {
            guard data.count - offset >= 8 else { return nil }
            let length = readInt32(offset + 4)
            guard length >= 0, Int(length) <= data.count - offset - 8 else { return nil }
            let start = offset + 8
            guard validateObject(data, start: start, end: start + Int(length), depth: 0) else { return nil }
            offset = start + Int(length)
        }
        guard offset == data.count else { return nil }
        return PostboxDecoder(buffer: MemoryBuffer(data: entry.data)).decodeArray([T].self, forKey: "_")
    }

    static func read(transaction: Transaction, mediaBox: MediaBox) -> SoftgramArchiveInventory? {
        var deleted: [PeerId: [SoftgramArchivedMessage]] = [:]
        var revisions: [MessageId: [SoftgramMessageRevision]] = [:]
        var retained: Int64 = 0
        func add(_ value: Int64, to target: inout Int64) -> Bool {
            guard value >= 0 else { return false }
            let (sum, overflow) = target.addingReportingOverflow(value)
            guard !overflow else { return false }
            target = sum
            return true
        }
        for (entryId, entry) in transaction.getItemCacheEntries(collectionId: -1) {
            let key = entryId.key
            if key.length > 0 && key.getInt8(0) == 0 {
                guard key.length == 9, let records = decodeRecords(SoftgramArchivedMessage.self, from: entry) else { return nil }
                let peer = PeerId(key.getInt64(1))
                guard deleted[peer] == nil else { return nil }
                var ids = Set<MessageId>()
                for record in records {
                    guard record.id.peerId == peer, ids.insert(record.id).inserted else { return nil }
                }
                deleted[peer] = records
            } else if key.length > 0 && key.getInt8(0) == 1 {
                guard key.length == 17, let records = decodeRecords(SoftgramMessageRevision.self, from: entry) else { return nil }
                let id = MessageId(peerId: PeerId(key.getInt64(1)), namespace: key.getInt32(9), id: key.getInt32(13))
                guard revisions[id] == nil else { return nil }
                var revisionIds = Set<String>()
                for record in records {
                    if let snapshot = record.snapshot, snapshot.id != id { return nil }
                    if let revisionId = record.revisionId, !revisionIds.insert(revisionId).inserted { return nil }
                }
                revisions[id] = records
            } else if !add(Int64(entry.data.count), to: &retained) {
                return nil
            }
        }
        var records: [MessageId: SoftgramArchivedMessage] = [:]
        for values in deleted.values {
            for record in values {
                guard records.updateValue(record, forKey: record.id) == nil else { return nil }
            }
        }
        let ids = Set(records.keys).union(revisions.keys)
        var bytes: [MessageId: Int64] = [:]
        var timestamps: [MessageId: Int32] = [:]
        // Copies being prepared or recovered for a remote deletion are pinned like pending ones.
        var pinned = SoftgramDeletionJournal.pinnedMessages(transaction: transaction)
        var references: [MessageId: [SoftgramShadowMediaReference]] = [:]
        var owners: [String: MessageId] = [:]
        for id in ids {
            var amount: Int64 = 0
            var snapshots: [SoftgramArchivedMessage] = []
            if let record = records[id] {
                guard add(Int64(SoftgramMessageArchive.encodeRecords([record]).data.count), to: &amount) else { return nil }
                snapshots.append(record)
                timestamps[id] = record.timestamp
            }
            if let versions = revisions[id], !versions.isEmpty {
                guard add(Int64(SoftgramMessageArchive.encodeRecords(versions).data.count), to: &amount) else { return nil }
                for version in versions {
                    if let snapshot = version.snapshot { snapshots.append(snapshot) }
                    timestamps[id] = min(timestamps[id] ?? version.timestamp, version.timestamp)
                }
            }
            var generations = Set<String>()
            var legacy = false
            for snapshot in snapshots {
                guard (snapshot.metadata?.hasValidPostboxPayloads ?? true),
                      snapshot.mediaRecords.allSatisfy({ $0.hasValidPostboxPayload }),
                      (snapshot.mediaDescriptors?.allSatisfy({ $0.hasValidPostboxPayload }) ?? true) else { return nil }
                if snapshot.mediaCaptureId != nil { pinned.insert(id) }
                if let generation = snapshot.mediaStorageGeneration {
                    guard UUID(uuidString: generation) != nil else { return nil }
                    generations.insert(generation)
                } else if !snapshot.mediaRecords.isEmpty || (snapshot.metadata?.hasAssociatedMedia ?? false) {
                    legacy = true
                }
            }
            // Older versions may have stored secret-chat rows in the ordinary collection.
            // They are counted but cannot be removed by ordinary archive maintenance.
            if id.peerId.namespace == Namespaces.Peer.SecretChat || ShadowDeletionTracking.isPending(transaction: transaction, id: id) { pinned.insert(id) }
            let base = "\(id.peerId.toInt64())_\(id.namespace)_\(id.id)"
            var refs: [SoftgramShadowMediaReference] = []
            if legacy {
                owners[base] = id
                refs.append(SoftgramShadowMediaReference(messageId: id, generation: nil))
            }
            for generation in generations.sorted() {
                owners[base + ".gen-" + generation] = id
                refs.append(SoftgramShadowMediaReference(messageId: id, generation: generation))
            }
            references[id] = refs
            bytes[id] = amount
        }

        // Inspect every physical file, including staging and unknown paths. Symlinks and
        // unsupported filesystem entries fail closed instead of escaping the archive roots.
        let manager = FileManager.default
        func walk(_ path: String, owner: MessageId?, temporary: Bool, allowMissing: Bool = false) -> Bool {
            let attributes: [FileAttributeKey: Any]
            do { attributes = try manager.attributesOfItem(atPath: path) } catch let error as NSError {
                return allowMissing && error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
            }
            guard let type = attributes[.type] as? FileAttributeType else { return false }
            if type == .typeDirectory {
                guard let names = try? manager.contentsOfDirectory(atPath: path) else { return false }
                for name in names {
                    let isTemporary = temporary || name.hasPrefix(".stage-") || name.hasSuffix(".shadowtmp") || name.hasSuffix(".shadowtmp.mbtmp")
                    if !walk(path + "/" + name, owner: owner, temporary: isTemporary) { return false }
                }
                return true
            }
            guard type == .typeRegular, let number = attributes[.size] as? NSNumber,
                  number.compare(0) != .orderedAscending, number.compare(NSNumber(value: Int64.max)) != .orderedDescending else { return false }
            if let owner = owner, !temporary {
                var value = bytes[owner] ?? 0
                guard add(number.int64Value, to: &value) else { return false }
                bytes[owner] = value
                return true
            }
            return add(number.int64Value, to: &retained)
        }
        let root = mediaBox.basePath + "-shadow"
        do {
            let attrs = try manager.attributesOfItem(atPath: root)
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  let names = try? manager.contentsOfDirectory(atPath: root) else { return nil }
            for name in names {
                let temporary = name.hasPrefix(".stage-") || name.hasSuffix(".shadowtmp") || name.hasSuffix(".shadowtmp.mbtmp")
                if !walk(root + "/" + name, owner: owners[name], temporary: temporary) { return nil }
            }
        } catch let error as NSError {
            guard error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError else { return nil }
        }
        guard walk(mediaBox.basePath + "-shadow-secret", owner: nil, temporary: false, allowMissing: true) else { return nil }
        var peerBytes: [PeerId: Int64] = [:]
        var total = retained
        var candidates: [SoftgramEvictionCandidate] = []
        for id in ids.sorted() {
            let amount = bytes[id] ?? 0
            var peer = peerBytes[id.peerId] ?? 0
            guard add(amount, to: &peer), add(amount, to: &total) else { return nil }
            peerBytes[id.peerId] = peer
            candidates.append(SoftgramEvictionCandidate(id: id, timestamp: timestamps[id] ?? 0, bytes: amount, pinned: pinned.contains(id)))
        }
        return SoftgramArchiveInventory(candidates: candidates, references: references, deleted: deleted, revisions: revisions, peerBytes: peerBytes, totalBytes: total, retainedBytes: retained)
    }
}
