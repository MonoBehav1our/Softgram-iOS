import Foundation
import Postbox
import SwiftSignalKit

// Per-chat local copy ("Keep downloaded") policy, size ledger and persistence. See
// docs/shadow-storage-local-copies-design.md. Nothing here is wired into deletion or UI yet.
//
// Persistence lives in its OWN Postbox item-cache collection (-3), not in the collection (-1) that holds the
// existing archive: SoftgramArchiveInventory counts every unknown entry of collection -1 as retained archive
// bytes, so adding keys there would change the existing accounting. Keys are versioned ("shadow.copy.v1.*").
//
// Date limit (user decision 10, 2026-12-07): it applies to EVERYTHING of a message, text and metadata included. A
// message dated before the limit date is not saved at all, and its attachments are skipped with the same reason. The
// boundary is inclusive. The size limit still applies to attachments only (text of an enabled copy is always saved).
// Pinned messages (pinned for both sides or only for me) with `pinnedOverride` on ignore kind toggles, the size limit
// AND the date limit. A disabled copy saves nothing.
//
// Nothing is ever erased because of a limit: changing, tightening or removing a limit only changes what future
// backfill/capture saves. Data already stored stays until the user removes it by hand.
//
// The ledger is fed by callers (a future backfill / the capture path) through `adjustLedger`; nothing computes it
// from the existing archive. Existing archive data is not chat-copy data until the backfill adopts it.

/// Coarse attachment classes the user toggles. Raw values are persisted: never renumber or rename.
public enum SoftgramChatLocalCopyAttachmentKind: String, Codable, CaseIterable, Equatable {
    case photo
    case video
    case file
    case voiceOrRoundVideo
    case audio
    case stickerOrGif
    case other

    public static func classify(_ media: Media) -> SoftgramChatLocalCopyAttachmentKind? {
        if media is TelegramMediaImage {
            return .photo
        }
        if let file = media as? TelegramMediaFile {
            if file.isVoice || file.isInstantVideo {
                return .voiceOrRoundVideo
            } else if file.isSticker || file.isAnimated {
                return .stickerOrGif
            } else if file.isVideo {
                return .video
            } else if file.isMusic {
                return .audio
            } else {
                return .file
            }
        }
        return nil
    }
}

public enum SoftgramChatLocalCopyLimit: Codable, Equatable {
    case none
    /// Stop saving further attachments once the copy holds this many bytes.
    case bytes(Int64)
    /// Keep messages (text, metadata and attachments) dated at or after this timestamp (inclusive); older ones are not saved.
    case fromDate(Int32)

    private enum CodingKeys: String, CodingKey {
        case type
        case value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decodeIfPresent(String.self, forKey: .type) ?? "none" {
        case "none":
            self = .none
        case "bytes":
            self = .bytes(max(0, try container.decodeIfPresent(Int64.self, forKey: .value) ?? 0))
        case "fromDate":
            self = .fromDate(try container.decodeIfPresent(Int32.self, forKey: .value) ?? 0)
        default:
            // A limit written by a newer build: be conservative, keep text only rather than saving without a limit.
            self = .bytes(0)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode("none", forKey: .type)
        case let .bytes(value):
            try container.encode("bytes", forKey: .type)
            try container.encode(value, forKey: .value)
        case let .fromDate(value):
            try container.encode("fromDate", forKey: .type)
            try container.encode(value, forKey: .value)
        }
    }
}

public enum SoftgramChatLocalCopySkipReason: Equatable {
    case disabled
    case kindDisabled
    case olderThanDate
    case sizeLimitReached
}

public enum SoftgramChatLocalCopyDecision: Equatable {
    case save
    case skip(SoftgramChatLocalCopySkipReason)
}

/// A copy is ON (`full`: history backfilled in the background AND new messages appended) or OFF (nothing is saved any
/// more; what is stored stays). There is no third state: "append only" was removed on 2026-12-08 (step K).
public enum SoftgramChatLocalCopyMode: Equatable {
    case off
    case full
}

public struct SoftgramChatLocalCopyPolicy: Codable, Equatable {
    public var enabled: Bool
    public var limit: SoftgramChatLocalCopyLimit
    public var savePhotos: Bool
    public var saveVideos: Bool
    public var saveFiles: Bool
    public var saveVoiceAndRoundVideo: Bool
    public var saveAudio: Bool
    public var saveStickersAndGifs: Bool
    public var saveOther: Bool
    /// Pinned messages (for both sides or only for me) ignore the kind toggles, the size limit and the date limit.
    public var pinnedOverride: Bool

    public init(enabled: Bool = false, limit: SoftgramChatLocalCopyLimit = .none, savePhotos: Bool = true, saveVideos: Bool = true, saveFiles: Bool = true, saveVoiceAndRoundVideo: Bool = true, saveAudio: Bool = true, saveStickersAndGifs: Bool = false, saveOther: Bool = true, pinnedOverride: Bool = false) {
        self.enabled = enabled
        self.limit = limit
        self.savePhotos = savePhotos
        self.saveVideos = saveVideos
        self.saveFiles = saveFiles
        self.saveVoiceAndRoundVideo = saveVoiceAndRoundVideo
        self.saveAudio = saveAudio
        self.saveStickersAndGifs = saveStickersAndGifs
        self.saveOther = saveOther
        self.pinnedOverride = pinnedOverride
    }

    public static var defaultValue: SoftgramChatLocalCopyPolicy {
        return SoftgramChatLocalCopyPolicy()
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, limit, savePhotos, saveVideos, saveFiles, saveVoiceAndRoundVideo, saveAudio, saveStickersAndGifs, saveOther, pinnedOverride, backfillsHistory
    }

    // Every field is optional on read so older payloads and payloads with extra fields stay readable.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let base = SoftgramChatLocalCopyPolicy()
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? base.enabled
        self.limit = try container.decodeIfPresent(SoftgramChatLocalCopyLimit.self, forKey: .limit) ?? base.limit
        self.savePhotos = try container.decodeIfPresent(Bool.self, forKey: .savePhotos) ?? base.savePhotos
        self.saveVideos = try container.decodeIfPresent(Bool.self, forKey: .saveVideos) ?? base.saveVideos
        self.saveFiles = try container.decodeIfPresent(Bool.self, forKey: .saveFiles) ?? base.saveFiles
        self.saveVoiceAndRoundVideo = try container.decodeIfPresent(Bool.self, forKey: .saveVoiceAndRoundVideo) ?? base.saveVoiceAndRoundVideo
        self.saveAudio = try container.decodeIfPresent(Bool.self, forKey: .saveAudio) ?? base.saveAudio
        self.saveStickersAndGifs = try container.decodeIfPresent(Bool.self, forKey: .saveStickersAndGifs) ?? base.saveStickersAndGifs
        self.saveOther = try container.decodeIfPresent(Bool.self, forKey: .saveOther) ?? base.saveOther
        self.pinnedOverride = try container.decodeIfPresent(Bool.self, forKey: .pinnedOverride) ?? base.pinnedOverride
        // Step K: the legacy `backfillsHistory` flag is still validated if present (a malformed value throws as before)
        // but no longer stored: `enabled == true` means a full copy, so old append-only (enabled, no flag/false) and
        // old full (enabled, flag true) payloads both decode to ON.
        _ = try container.decodeIfPresent(Bool.self, forKey: .backfillsHistory)
    }

    // Written for downgrade compatibility: an older build reads `backfillsHistory == enabled` as off / full.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.enabled, forKey: .enabled)
        try container.encode(self.limit, forKey: .limit)
        try container.encode(self.savePhotos, forKey: .savePhotos)
        try container.encode(self.saveVideos, forKey: .saveVideos)
        try container.encode(self.saveFiles, forKey: .saveFiles)
        try container.encode(self.saveVoiceAndRoundVideo, forKey: .saveVoiceAndRoundVideo)
        try container.encode(self.saveAudio, forKey: .saveAudio)
        try container.encode(self.saveStickersAndGifs, forKey: .saveStickersAndGifs)
        try container.encode(self.saveOther, forKey: .saveOther)
        try container.encode(self.pinnedOverride, forKey: .pinnedOverride)
        try container.encode(self.enabled, forKey: .backfillsHistory)
    }

    /// Derived mode: off = !enabled; full = enabled. The setter writes `enabled`.
    public var mode: SoftgramChatLocalCopyMode {
        get {
            return self.enabled ? .full : .off
        }
        set {
            self.enabled = (newValue == .full)
        }
    }

    public func saves(kind: SoftgramChatLocalCopyAttachmentKind) -> Bool {
        switch kind {
        case .photo: return self.savePhotos
        case .video: return self.saveVideos
        case .file: return self.saveFiles
        case .voiceOrRoundVideo: return self.saveVoiceAndRoundVideo
        case .audio: return self.saveAudio
        case .stickerOrGif: return self.saveStickersAndGifs
        case .other: return self.saveOther
        }
    }

    /// Pure MESSAGE-level decision; backfill/capture calls it before anything else. Applies to the whole message: text,
    /// metadata and attachments. Nothing already stored is ever erased by it.
    /// - Disabled copy: skip everything (`.disabled`), even pinned.
    /// - Pinned with `pinnedOverride`: save regardless of the date limit.
    /// - Date limit: skip (`.olderThanDate`) when `messageDate` < the limit date (equal is saved).
    /// - Otherwise save. The size limit and kind toggles concern attachments only (`decideAttachment`).
    public func decideMessage(messageDate: Int32, isPinned: Bool) -> SoftgramChatLocalCopyDecision {
        guard self.enabled else {
            return .skip(.disabled)
        }
        if isPinned && self.pinnedOverride {
            return .save
        }
        if case let .fromDate(date) = self.limit, messageDate < date {
            return .skip(.olderThanDate)
        }
        return .save
    }

    /// Pure decision for one attachment of a message. `byteSize` nil means unknown. `storedBytes` is the copy's
    /// current total. The message-level decision comes first: an attachment of a skipped message is skipped with the
    /// same reason.
    /// - Pinned override: save regardless of kind toggles and the size limit.
    /// - Kind toggle off: skip.
    /// - Byte limit: skip when stored + size would exceed the limit (exactly reaching it is allowed); with an unknown
    ///   size, skip only if the limit is already reached. Nothing is ever evicted.
    public func decideAttachment(kind: SoftgramChatLocalCopyAttachmentKind, byteSize: Int64?, messageDate: Int32, isPinned: Bool, storedBytes: Int64) -> SoftgramChatLocalCopyDecision {
        let messageDecision = self.decideMessage(messageDate: messageDate, isPinned: isPinned)
        guard messageDecision == .save else {
            return messageDecision
        }
        if isPinned && self.pinnedOverride {
            return .save
        }
        guard self.saves(kind: kind) else {
            return .skip(.kindDisabled)
        }
        switch self.limit {
        case .none, .fromDate:
            return .save
        case let .bytes(limit):
            let stored = max(0, storedBytes)
            if let byteSize = byteSize {
                let (sum, overflow) = stored.addingReportingOverflow(max(0, byteSize))
                return !overflow && sum <= limit ? .save : .skip(.sizeLimitReached)
            } else {
                return stored < limit ? .save : .skip(.sizeLimitReached)
            }
        }
    }
}

/// Size accounting of one peer's copy. Totals are sums of ledger entries, not filesystem allocation.
public struct SoftgramChatLocalCopyLedger: Codable, Equatable {
    /// Text and metadata bytes.
    public private(set) var textBytes: Int64
    public private(set) var attachmentBytes: [String: Int64]
    /// Bumped on every change, for future incremental consumers.
    public private(set) var revision: Int64

    public init(textBytes: Int64 = 0, attachmentBytes: [SoftgramChatLocalCopyAttachmentKind: Int64] = [:], revision: Int64 = 0) {
        self.textBytes = max(0, textBytes)
        self.attachmentBytes = Dictionary(uniqueKeysWithValues: attachmentBytes.filter { $0.value > 0 }.map { ($0.key.rawValue, $0.value) })
        self.revision = revision
    }

    // Flat keyed fields only ("kind.<raw>"): Postbox's Codable adapter has no single-value container and encodes
    // dictionaries specially, so a dictionary is never written directly.
    private struct DynamicKey: CodingKey {
        let stringValue: String
        var intValue: Int? { return nil }
        init(_ value: String) { self.stringValue = value }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        self.textBytes = max(0, try container.decodeIfPresent(Int64.self, forKey: DynamicKey("textBytes")) ?? 0)
        self.revision = try container.decodeIfPresent(Int64.self, forKey: DynamicKey("revision")) ?? 0
        // Unknown kinds written by a newer build are ignored; negative values are corrupt and ignored.
        var bytes: [String: Int64] = [:]
        for kind in SoftgramChatLocalCopyAttachmentKind.allCases {
            if let value = try container.decodeIfPresent(Int64.self, forKey: DynamicKey("kind." + kind.rawValue)), value > 0 {
                bytes[kind.rawValue] = value
            }
        }
        self.attachmentBytes = bytes
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicKey.self)
        try container.encode(self.textBytes, forKey: DynamicKey("textBytes"))
        try container.encode(self.revision, forKey: DynamicKey("revision"))
        for kind in SoftgramChatLocalCopyAttachmentKind.allCases {
            if let value = self.attachmentBytes[kind.rawValue], value > 0 {
                try container.encode(value, forKey: DynamicKey("kind." + kind.rawValue))
            }
        }
    }

    public func bytes(for kind: SoftgramChatLocalCopyAttachmentKind) -> Int64 {
        return self.attachmentBytes[kind.rawValue] ?? 0
    }

    public var breakdown: [SoftgramChatLocalCopyAttachmentKind: Int64] {
        var result: [SoftgramChatLocalCopyAttachmentKind: Int64] = [:]
        for kind in SoftgramChatLocalCopyAttachmentKind.allCases {
            let value = self.bytes(for: kind)
            if value > 0 {
                result[kind] = value
            }
        }
        return result
    }

    public var totalBytes: Int64 {
        var total = self.textBytes
        for value in self.attachmentBytes.values {
            let (sum, overflow) = total.addingReportingOverflow(value)
            total = overflow ? Int64.max : sum
        }
        return total
    }

    private static func add(_ a: Int64, _ delta: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(delta)
        if overflow {
            return delta > 0 ? Int64.max : 0
        }
        return max(0, sum)
    }

    /// Applies a signed delta, clamping each bucket at zero.
    public mutating func adjust(textBytes delta: Int64) {
        self.textBytes = SoftgramChatLocalCopyLedger.add(self.textBytes, delta)
        self.revision &+= 1
    }

    public mutating func adjust(kind: SoftgramChatLocalCopyAttachmentKind, bytes delta: Int64) {
        let value = SoftgramChatLocalCopyLedger.add(self.attachmentBytes[kind.rawValue] ?? 0, delta)
        if value > 0 {
            self.attachmentBytes[kind.rawValue] = value
        } else {
            self.attachmentBytes.removeValue(forKey: kind.rawValue)
        }
        self.revision &+= 1
    }
}

public struct SoftgramChatLocalCopyState: Equatable {
    public let peerId: PeerId
    public let policy: SoftgramChatLocalCopyPolicy
    public let ledger: SoftgramChatLocalCopyLedger

    public init(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy, ledger: SoftgramChatLocalCopyLedger) {
        self.peerId = peerId
        self.policy = policy
        self.ledger = ledger
    }
}

private struct SoftgramChatLocalCopyCatalog: Codable {
    var peerIds: [Int64]
    /// Bumped on every policy write so observers of the catalog also see enable/disable toggles.
    var generation: Int64?
}

public enum SoftgramChatLocalCopyStore {
    static let collectionId: ItemCacheCollectionId = -3
    static let catalogKey = ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.catalog"))

    static func policyKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.policy.\(peerId.toInt64())"))
    }

    static func ledgerKey(_ peerId: PeerId) -> ItemCacheEntryId {
        return ItemCacheEntryId(collectionId: collectionId, key: ValueBoxKey("shadow.copy.v1.ledger.\(peerId.toInt64())"))
    }

    /// Absent or undecodable policy reads as the default (disabled) one.
    public static func policy(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyPolicy {
        return transaction.retrieveItemCacheEntry(id: policyKey(peerId))?.get(SoftgramChatLocalCopyPolicy.self) ?? .defaultValue
    }

    public static func ledger(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyLedger {
        return transaction.retrieveItemCacheEntry(id: ledgerKey(peerId))?.get(SoftgramChatLocalCopyLedger.self) ?? SoftgramChatLocalCopyLedger()
    }

    /// Peers that have ever had a policy stored or ledger bytes recorded (an existing copy may be paused).
    public static func peerIdsWithCopy(transaction: Transaction) -> [PeerId] {
        return (transaction.retrieveItemCacheEntry(id: catalogKey)?.get(SoftgramChatLocalCopyCatalog.self)?.peerIds ?? []).sorted().map { PeerId($0) }
    }

    public static func enabledPeerIds(transaction: Transaction) -> [PeerId] {
        return self.peerIdsWithCopy(transaction: transaction).filter { self.policy(transaction: transaction, peerId: $0).enabled }
    }

    private static func register(transaction: Transaction, peerId: PeerId, bump: Bool) {
        let current = transaction.retrieveItemCacheEntry(id: catalogKey)?.get(SoftgramChatLocalCopyCatalog.self)
        var ids = Set(current?.peerIds ?? [])
        let inserted = ids.insert(peerId.toInt64()).inserted
        if inserted || bump, let entry = CodableEntry(SoftgramChatLocalCopyCatalog(peerIds: ids.sorted(), generation: (current?.generation ?? 0) &+ 1)) {
            transaction.putItemCacheEntry(id: catalogKey, entry: entry)
        }
    }

    public static func setPolicy(transaction: Transaction, peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) {
        guard let entry = CodableEntry(policy) else {
            return
        }
        let previousMode = self.policy(transaction: transaction, peerId: peerId).mode
        transaction.putItemCacheEntry(id: policyKey(peerId), entry: entry)
        self.register(transaction: transaction, peerId: peerId, bump: true)
        // Step C1: the space-attention alert follows the policy (never deletes anything).
        SoftgramChatLocalCopyStatusStore.reconcile(transaction: transaction, peerId: peerId, policy: policy)
        // Step C2: mode transitions rewrite only the backfill state (the catalog bump above wakes the backfill manager).
        SoftgramChatLocalCopyBackfillStore.policyChanged(transaction: transaction, peerId: peerId, from: previousMode, to: policy.mode)
    }

    /// Feeds the ledger (backfill / capture path). Returns the new ledger.
    @discardableResult
    public static func adjustLedger(transaction: Transaction, peerId: PeerId, _ f: (inout SoftgramChatLocalCopyLedger) -> Void) -> SoftgramChatLocalCopyLedger {
        var value = self.ledger(transaction: transaction, peerId: peerId)
        f(&value)
        if let entry = CodableEntry(value) {
            transaction.putItemCacheEntry(id: ledgerKey(peerId), entry: entry)
            self.register(transaction: transaction, peerId: peerId, bump: false)
        }
        return value
    }

    public static func state(transaction: Transaction, peerId: PeerId) -> SoftgramChatLocalCopyState {
        return SoftgramChatLocalCopyState(peerId: peerId, policy: self.policy(transaction: transaction, peerId: peerId), ledger: self.ledger(transaction: transaction, peerId: peerId))
    }
}

func _internal_chatLocalCopyPolicy(postbox: Postbox, peerId: PeerId) -> Signal<SoftgramChatLocalCopyPolicy, NoError> {
    return postbox.transaction { transaction -> SoftgramChatLocalCopyPolicy in
        return SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId)
    }
}

func _internal_setChatLocalCopyPolicy(postbox: Postbox, peerId: PeerId, policy: SoftgramChatLocalCopyPolicy) -> Signal<Never, NoError> {
    return postbox.transaction { transaction -> Void in
        SoftgramChatLocalCopyStore.setPolicy(transaction: transaction, peerId: peerId, policy: policy)
        // Step G: a secret chat has no server history to backfill; its local history is copied right away in full mode.
        if policy.mode == .full {
            SoftgramSecretChatCopyPreservation.sweepLocalHistory(transaction: transaction, postbox: postbox, peerId: peerId)
        }
    }
    |> ignoreValues
}

func _internal_observeChatLocalCopy(postbox: Postbox, peerId: PeerId) -> Signal<SoftgramChatLocalCopyState, NoError> {
    let keys: [PostboxViewKey] = [.cachedItem(SoftgramChatLocalCopyStore.policyKey(peerId)), .cachedItem(SoftgramChatLocalCopyStore.ledgerKey(peerId))]
    return postbox.combinedView(keys: keys)
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> SoftgramChatLocalCopyState in
            return SoftgramChatLocalCopyStore.state(transaction: transaction, peerId: peerId)
        }
    }
    |> distinctUntilChanged
}

func _internal_observeEnabledChatLocalCopyPeerIds(postbox: Postbox) -> Signal<[PeerId], NoError> {
    return postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyStore.catalogKey)])
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> [PeerId] in
            return SoftgramChatLocalCopyStore.enabledPeerIds(transaction: transaction)
        }
    }
    |> distinctUntilChanged
}
