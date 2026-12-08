import Foundation
import Postbox
import SwiftSignalKit

/// Filling the known main-history holes is an early preparation step, not a certificate that
/// the complete server history, threads or media have been captured. This signal never deletes.
enum SoftgramLocalHistoryPreparationState: Equatable {
    case filling(requestCount: Int)
    case localHistoryReady
    case unknownAnchor
    case noProgress
    case requestLimitReached
}

struct SoftgramLocalHistoryInspection {
    let holes: IndexSet
    let anchor: MessageHistoryAnchor?
    let topMessageId: MessageId?
}

enum SoftgramLocalHistoryPreparationAction: Equatable {
    case fill(upper: Int32, lower: Int32)
    case finish(SoftgramLocalHistoryPreparationState)
}

func softgramLocalHistoryPreparationAction(inspection: SoftgramLocalHistoryInspection, previousHoles: IndexSet?, requestCount: Int, maxRequests: Int) -> SoftgramLocalHistoryPreparationAction {
    guard !inspection.holes.isEmpty else {
        guard case let .id(anchorId)? = inspection.anchor,
              let top = inspection.topMessageId, top.id <= anchorId else {
            return .finish(.unknownAnchor)
        }
        return .finish(.localHistoryReady)
    }
    guard inspection.holes != previousHoles else { return .finish(.noProgress) }
    guard requestCount < maxRequests else { return .finish(.requestLimitReached) }
    guard let range = inspection.holes.rangeView.last,
          let upper = Int32(exactly: range.upperBound - 1),
          let lower = Int32(exactly: range.lowerBound), lower > 0 else {
        return .finish(.noProgress)
    }
    return .fill(upper: upper, lower: lower)
}

/// The returned signal is cancellable before each fetch. A permanently failing/no-progress
/// request terminates instead of spinning, and a bounded request count avoids unbounded work.
func softgramPrepareLocalCloudHistory(account: Account, peerId: PeerId, maxRequests: Int = 10_000) -> Signal<SoftgramLocalHistoryPreparationState, NoError> {
    guard maxRequests > 0 else { return .single(.requestLimitReached) }

    func step(requestCount: Int, previousHoles: IndexSet?) -> Signal<SoftgramLocalHistoryPreparationState, NoError> {
        return account.postbox.transaction { transaction -> SoftgramLocalHistoryInspection in
            return SoftgramLocalHistoryInspection(
                holes: transaction.getHoles(peerId: peerId, namespace: Namespaces.Message.Cloud),
                anchor: transaction.getMessageHistoryAnchor(peerId: peerId, namespace: Namespaces.Message.Cloud),
                topMessageId: transaction.getTopPeerMessageId(peerId: peerId, namespace: Namespaces.Message.Cloud)
            )
        }
        |> mapToSignal { inspection -> Signal<SoftgramLocalHistoryPreparationState, NoError> in
            let upper: Int32
            let lower: Int32
            switch softgramLocalHistoryPreparationAction(inspection: inspection, previousHoles: previousHoles, requestCount: requestCount, maxRequests: maxRequests) {
            case let .finish(state): return .single(state)
            case let .fill(upperId, lowerId): upper = upperId; lower = lowerId
            }
            let direction = MessageHistoryViewRelativeHoleDirection.range(
                start: MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: upper),
                end: MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: lower - 1)
            )
            let fetch: Signal<FetchMessageHistoryHoleResult?, NoError>
            if account.stateManager.usesLeanSyncCore {
                let entry = MessageHistoryHolesViewEntry(hole: .peer(MessageHistoryViewPeerHole(peerId: peerId, namespace: Namespaces.Message.Cloud, threadId: nil)), direction: direction, space: .everywhere, count: 100, userId: nil)
                fetch = account.stateManager.fillSparseHole(entry)
            } else {
                fetch = fetchMessageHistoryHole(accountPeerId: account.peerId, source: .network(account.network), postbox: account.postbox, peerInput: .direct(peerId: peerId, threadId: nil), namespace: Namespaces.Message.Cloud, direction: direction, space: .everywhere, count: 100)
            }
            return Signal<SoftgramLocalHistoryPreparationState, NoError>.single(.filling(requestCount: requestCount + 1))
            |> then(fetch |> mapToSignal { result -> Signal<SoftgramLocalHistoryPreparationState, NoError> in
                guard result != nil else { return .single(.noProgress) }
                return step(requestCount: requestCount + 1, previousHoles: inspection.holes)
            })
        }
    }

    return step(requestCount: 0, previousHoles: nil)
}
