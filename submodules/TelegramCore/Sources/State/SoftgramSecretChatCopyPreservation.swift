import Foundation
import Postbox

// Step G: secret chats and the per-chat local copy. See docs/contracts/step-g-secret-chat-copies.md.
//
// A secret chat has no server history: whatever is in the local Postbox is all there is, and every deletion path
// (self-destruct timer, remote delete/clear, "delete for everyone", clearing, removing or discarding the chat) removes
// local data at once. Besides the arrival hooks of step C1 these helpers preserve messages BEFORE a deletion and sweep
// the existing local history when a full copy is requested. They never delete anything and are no-ops for peers
// without an enabled copy (one item-cache lookup).

enum SoftgramSecretChatCopyPreservation {
    /// Namespaces a secret chat's messages live in (decrypted incoming, own outgoing).
    static let namespaces: [MessageId.Namespace] = [Namespaces.Message.SecretIncoming, Namespaces.Message.Local]

    /// Step I: first the GENERAL POOL (`softgramArchiveReceivedDeletions`, the same records the live chat shows inline with
    /// the "deleted" mark; no per-chat copy and no secret-chat switch needed, governed by the global "Save deleted messages"
    /// switch unless `forcePool`), then the per-chat copy when it is enabled: captures the given messages and re-tries
    /// their not-yet-saved attachments, so that media downloaded since arrival is hard-linked before the purge (the link
    /// is taken on the MediaBox data queue ahead of the removal queued after this call). Ids of other peers are ignored.
    /// `forcePool`: an explicit "Delete for companion" saves regardless of the global switch.
    static func preserve(transaction: Transaction, postbox: Postbox, ids: [MessageId], forcePool: Bool = false) {
        var byPeer: [PeerId: [MessageId]] = [:]
        for id in ids where id.peerId.namespace == Namespaces.Peer.SecretChat {
            byPeer[id.peerId, default: []].append(id)
        }
        let secretIds = byPeer.values.flatMap { $0 }.filter { SoftgramMessageArchive.isSecretMessageId($0) }
        if !secretIds.isEmpty {
            softgramArchiveReceivedDeletions(transaction: transaction, ids: secretIds, postbox: postbox, force: forcePool)
        }
        for (peerId, peerIds) in byPeer {
            guard SoftgramChatLocalCopyStore.enabledPolicy(transaction: transaction, peerId: peerId) != nil else { continue }
            SoftgramChatLocalCopyCapture.capture(transaction: transaction, postbox: postbox, ids: peerIds)
            SoftgramChatLocalCopyCapture.retryAttachments(transaction: transaction, postbox: postbox, peerId: peerId, only: Set(peerIds))
        }
    }

    /// The same for everything the chat holds locally (clearing / removing / discarding the chat).
    static func preserveAll(transaction: Transaction, postbox: Postbox, peerId: PeerId, forcePool: Bool = false) {
        guard peerId.namespace == Namespaces.Peer.SecretChat else { return }
        self.preserve(transaction: transaction, postbox: postbox, ids: self.localMessageIds(transaction: transaction, peerId: peerId), forcePool: forcePool)
    }

    /// "Full copy with history" of a secret chat: the whole local history is the history. Idempotent.
    static func sweepLocalHistory(transaction: Transaction, postbox: Postbox, peerId: PeerId) {
        guard peerId.namespace == Namespaces.Peer.SecretChat,
              SoftgramChatLocalCopyStore.enabledPolicy(transaction: transaction, peerId: peerId) != nil else { return }
        SoftgramChatLocalCopyCapture.capture(transaction: transaction, postbox: postbox, ids: self.localMessageIds(transaction: transaction, peerId: peerId))
    }

    static func localMessageIds(transaction: Transaction, peerId: PeerId) -> [MessageId] {
        var ids: [MessageId] = []
        for namespace in self.namespaces {
            transaction.withAllMessages(peerId: peerId, namespace: namespace, { message in
                ids.append(message.id)
                return true
            })
        }
        return ids
    }
}
