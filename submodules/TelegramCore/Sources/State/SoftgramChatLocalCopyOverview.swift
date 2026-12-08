import Foundation
import Postbox
import SwiftSignalKit

// Step F2: the storage overview of every per-chat local copy (Settings > Shadow Storage and the Shadow Storage tab).
// Pure aggregation (`SoftgramChatLocalCopyOverview.build`) plus a live engine accessor. Read only: nothing here writes,
// evicts or deletes. Contract: docs/contracts/step-f-chat-deletion-and-viewer.md, section F2.

public struct SoftgramChatLocalCopyOverviewInput: Equatable {
    public let peerId: PeerId
    public let policy: SoftgramChatLocalCopyPolicy
    public let ledger: SoftgramChatLocalCopyLedger
    /// Number of copied messages (`SoftgramChatLocalCopyStore.messageCount`).
    public let messageCount: Int
    /// The peer currently has a row in the chat list (a live dialog).
    public let hasLiveDialog: Bool
    /// Step L: logical bytes of this chat's attachments that live in the shared pool (a subset of `ledger.totalBytes`).
    /// They are counted once, with the pool, in the overview's real total. Default 0 = everything is legacy files.
    public let pooledBytes: Int64

    public init(peerId: PeerId, policy: SoftgramChatLocalCopyPolicy, ledger: SoftgramChatLocalCopyLedger, messageCount: Int, hasLiveDialog: Bool, pooledBytes: Int64 = 0) {
        self.pooledBytes = max(0, pooledBytes)
        self.peerId = peerId
        self.policy = policy
        self.ledger = ledger
        self.messageCount = messageCount
        self.hasLiveDialog = hasLiveDialog
    }
}

public struct SoftgramChatLocalCopyOverviewKindBytes: Equatable {
    public let kind: SoftgramChatLocalCopyAttachmentKind
    public let bytes: Int64

    public init(kind: SoftgramChatLocalCopyAttachmentKind, bytes: Int64) {
        self.kind = kind
        self.bytes = bytes
    }
}

public struct SoftgramChatLocalCopyOverviewRow: Equatable {
    public let peerId: PeerId
    /// `ledger.totalBytes` (text + every attachment kind).
    public let totalBytes: Int64
    public let textBytes: Int64
    /// Attachment kinds with bytes > 0, largest first; ties in `SoftgramChatLocalCopyAttachmentKind.allCases` order.
    public let attachments: [SoftgramChatLocalCopyOverviewKindBytes]
    public let messageCount: Int
    /// The copy records new messages (`policy.enabled`); false = paused copy whose data is kept.
    public let isRecording: Bool
    public let mode: SoftgramChatLocalCopyMode
    public let hasLiveDialog: Bool

    public init(peerId: PeerId, totalBytes: Int64, textBytes: Int64, attachments: [SoftgramChatLocalCopyOverviewKindBytes], messageCount: Int, isRecording: Bool, mode: SoftgramChatLocalCopyMode, hasLiveDialog: Bool) {
        self.peerId = peerId
        self.totalBytes = totalBytes
        self.textBytes = textBytes
        self.attachments = attachments
        self.messageCount = messageCount
        self.isRecording = isRecording
        self.mode = mode
        self.hasLiveDialog = hasLiveDialog
    }
}

public struct SoftgramChatLocalCopyOverview: Equatable {
    /// Sorted: `totalBytes` descending, then `messageCount` descending, then `peerId` ascending.
    public let rows: [SoftgramChatLocalCopyOverviewRow]
    /// Step L: REAL disk usage of the Shadow Storage: the rows' legacy bytes (text + per-message files) plus the pool's
    /// bytes with every pooled file counted once. Without pooled data it equals `logicalBytes`. Saturates at Int64.max.
    public let totalBytes: Int64
    /// Sum of the rows' `totalBytes` (what each chat shows: every attachment at its full length, shared files counted
    /// in every chat that references them), saturating. Always >= `totalBytes` for consistent data.
    public let logicalBytes: Int64
    /// Sum of the rows' `textBytes`, saturating.
    public let textBytes: Int64
    /// Per-kind sums over all rows (kinds with bytes > 0 only), largest first, ties in `allCases` order.
    public let attachments: [SoftgramChatLocalCopyOverviewKindBytes]

    public init(rows: [SoftgramChatLocalCopyOverviewRow], totalBytes: Int64, textBytes: Int64, attachments: [SoftgramChatLocalCopyOverviewKindBytes], logicalBytes: Int64? = nil) {
        self.rows = rows
        self.totalBytes = totalBytes
        self.logicalBytes = logicalBytes ?? totalBytes
        self.textBytes = textBytes
        self.attachments = attachments
    }

    public static let empty = SoftgramChatLocalCopyOverview(rows: [], totalBytes: 0, textBytes: 0, attachments: [])

    private static func add(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(max(0, b))
        return overflow ? Int64.max : sum
    }

    private static func sortedKinds(_ bytes: [SoftgramChatLocalCopyAttachmentKind: Int64]) -> [SoftgramChatLocalCopyOverviewKindBytes] {
        let order = SoftgramChatLocalCopyAttachmentKind.allCases
        return order.compactMap { kind -> SoftgramChatLocalCopyOverviewKindBytes? in
            guard let value = bytes[kind], value > 0 else { return nil }
            return SoftgramChatLocalCopyOverviewKindBytes(kind: kind, bytes: value)
        }.enumerated().sorted { lhs, rhs in
            if lhs.element.bytes != rhs.element.bytes {
                return lhs.element.bytes > rhs.element.bytes
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Pure aggregation. A peer is listed iff its policy is enabled, or its ledger total is > 0, or it has at least one
    /// copied message (a paused copy with data stays listed; a catalog entry that never stored anything and is disabled
    /// is not). A repeated peer id: the first input wins. Negative ledger values never occur through the ledger API;
    /// negative message counts are clamped to 0.
    /// `poolBytes`: real bytes of the whole pool (each file once), 0 when the pool is empty or unknown.
    public static func build(_ inputs: [SoftgramChatLocalCopyOverviewInput], poolBytes: Int64 = 0) -> SoftgramChatLocalCopyOverview {
        var seen = Set<PeerId>()
        var rows: [SoftgramChatLocalCopyOverviewRow] = []
        var total: Int64 = 0
        var logical: Int64 = 0
        var text: Int64 = 0
        var kinds: [SoftgramChatLocalCopyAttachmentKind: Int64] = [:]
        for input in inputs where seen.insert(input.peerId).inserted {
            let count = max(0, input.messageCount)
            let rowTotal = input.ledger.totalBytes
            guard input.policy.enabled || rowTotal > 0 || count > 0 else {
                continue
            }
            var rowKinds: [SoftgramChatLocalCopyAttachmentKind: Int64] = [:]
            for kind in SoftgramChatLocalCopyAttachmentKind.allCases {
                let value = input.ledger.bytes(for: kind)
                if value > 0 {
                    rowKinds[kind] = value
                    kinds[kind] = self.add(kinds[kind] ?? 0, value)
                }
            }
            rows.append(SoftgramChatLocalCopyOverviewRow(peerId: input.peerId, totalBytes: rowTotal, textBytes: input.ledger.textBytes, attachments: self.sortedKinds(rowKinds), messageCount: count, isRecording: input.policy.enabled, mode: input.policy.mode, hasLiveDialog: input.hasLiveDialog))
            logical = self.add(logical, rowTotal)
            total = self.add(total, max(0, rowTotal - min(rowTotal, input.pooledBytes)))
            text = self.add(text, input.ledger.textBytes)
        }
        rows.sort { lhs, rhs in
            if lhs.totalBytes != rhs.totalBytes {
                return lhs.totalBytes > rhs.totalBytes
            }
            if lhs.messageCount != rhs.messageCount {
                return lhs.messageCount > rhs.messageCount
            }
            return lhs.peerId < rhs.peerId
        }
        // Pool bytes are added after every row's pooled share was taken out: each pooled file counts exactly once.
        total = self.add(total, poolBytes)
        return SoftgramChatLocalCopyOverview(rows: rows, totalBytes: total, textBytes: text, attachments: self.sortedKinds(kinds), logicalBytes: logical)
    }

    /// Inputs for every peer of the copy catalog (`peerIdsWithCopy`), read in one transaction.
    static func inputs(transaction: Transaction) -> [SoftgramChatLocalCopyOverviewInput] {
        return SoftgramChatLocalCopyStore.peerIdsWithCopy(transaction: transaction).map { peerId in
            return SoftgramChatLocalCopyOverviewInput(
                peerId: peerId,
                policy: SoftgramChatLocalCopyStore.policy(transaction: transaction, peerId: peerId),
                ledger: SoftgramChatLocalCopyStore.ledger(transaction: transaction, peerId: peerId),
                messageCount: SoftgramChatLocalCopyStore.messageCount(transaction: transaction, peerId: peerId),
                hasLiveDialog: transaction.getPeerChatListIndex(peerId) != nil,
                pooledBytes: SoftgramMediaPool.peerStats(transaction: transaction, peerId: peerId).bytes
            )
        }
    }
}

/// Live overview: re-read whenever the catalog, any listed peer's policy, ledger, copy meta or chat-list row changes.
func _internal_chatLocalCopyOverview(postbox: Postbox) -> Signal<SoftgramChatLocalCopyOverview, NoError> {
    let peerIds: Signal<[PeerId], NoError> = postbox.combinedView(keys: [.cachedItem(SoftgramChatLocalCopyStore.catalogKey)])
    |> mapToSignal { _ in
        return postbox.transaction { transaction -> [PeerId] in
            return SoftgramChatLocalCopyStore.peerIdsWithCopy(transaction: transaction)
        }
    }
    |> distinctUntilChanged
    return peerIds
    |> mapToSignal { peerIds -> Signal<SoftgramChatLocalCopyOverview, NoError> in
        var keys: [PostboxViewKey] = [.cachedItem(SoftgramChatLocalCopyStore.catalogKey), .cachedItem(SoftgramMediaPool.statsKey)]
        for peerId in peerIds {
            keys.append(.cachedItem(SoftgramChatLocalCopyStore.policyKey(peerId)))
            keys.append(.cachedItem(SoftgramChatLocalCopyStore.ledgerKey(peerId)))
            keys.append(.cachedItem(SoftgramChatLocalCopyStore.metaKey(peerId)))
            keys.append(.cachedItem(SoftgramMediaPool.peerKey(peerId)))
            keys.append(.chatListIndex(id: peerId))
        }
        return postbox.combinedView(keys: keys)
        |> mapToSignal { _ in
            return postbox.transaction { transaction -> SoftgramChatLocalCopyOverview in
                return SoftgramChatLocalCopyOverview.build(SoftgramChatLocalCopyOverview.inputs(transaction: transaction), poolBytes: SoftgramMediaPool.stats(transaction: transaction).bytes)
            }
        }
    }
    |> distinctUntilChanged
}

public extension TelegramEngine.Messages {
    /// Total and per-chat sizes of every local copy (F2). Live, never completes.
    func chatLocalCopyOverview() -> Signal<SoftgramChatLocalCopyOverview, NoError> {
        return _internal_chatLocalCopyOverview(postbox: self.account.postbox)
    }
}
