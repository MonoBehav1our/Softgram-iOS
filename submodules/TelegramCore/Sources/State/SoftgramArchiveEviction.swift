import Foundation
import Postbox

// Local copies (docs/shadow-storage-local-copies-design.md): the continuous per-peer copy lives in item-cache collection -3
// and in `<basePath>-shadow-copy`, which this file never reads, counts, evicts or removes. Those records are pinned by
// construction; the old global archive limit neither counts nor evicts them. Keep it that way.
/// A candidate's bytes describe all indexed content owned by one original message. A pinned
/// entry cannot be removed while a remote deletion or a media capture is in flight.
struct SoftgramEvictionCandidate {
    let id: MessageId
    let timestamp: Int32
    let bytes: Int64
    let pinned: Bool
}

struct SoftgramEvictionPlan {
    let selected: [MessageId]
    let remainingBytes: Int64
    let reachedLimit: Bool
}

/// Plans only against a caller-provided inventory; the result does not certify that the
/// inventory includes deleted-chat generations, secret archives, legacy data or orphan files.
func softgramOldestFirstEviction(_ candidates: [SoftgramEvictionCandidate], limit: Int64) -> SoftgramEvictionPlan? {
    guard limit >= 0 else { return nil }
    var total: Int64 = 0
    var seen = Set<MessageId>()
    for candidate in candidates {
        guard candidate.bytes >= 0, seen.insert(candidate.id).inserted else { return nil }
        let (next, overflow) = total.addingReportingOverflow(candidate.bytes)
        guard !overflow else { return nil }
        total = next
    }
    let ordered = candidates.filter { !$0.pinned }.sorted {
        $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp
    }
    var selected: [MessageId] = []
    for candidate in ordered where total > limit {
        selected.append(candidate.id)
        total -= candidate.bytes
    }
    return SoftgramEvictionPlan(selected: selected, remainingBytes: total, reachedLimit: total <= limit)
}
