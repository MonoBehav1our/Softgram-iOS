import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import AccountContext
import ChatPresentationInterfaceState
import SettingsUI

// Softgram step D: the chat's local copy quick settings (navigation bar button) and the notice under the chat title.
// The notice decision is the pure `SoftgramChatLocalCopyPanel.notice`; see docs/contracts/step-d-chat-local-copy-panel.md.
extension ChatControllerImpl {
    func startSoftgramLocalCopyNotice() {
        guard case let .peer(peerId) = self.chatLocation, SoftgramChatLocalCopyPanel.peerCanHaveCopy(peerId: peerId, accountPeerId: self.context.account.peerId) else {
            return
        }
        let engine = self.context.engine
        let notice = combineLatest(
            engine.messages.chatLocalCopyState(peerId: peerId),
            engine.messages.chatLocalCopySpaceStatus(peerId: peerId),
            engine.messages.chatLocalCopyBackfillStatus(peerId: peerId)
        )
        |> map { state, spaceStatus, backfill -> SoftgramChatLocalCopyPanel.Notice? in
            return SoftgramChatLocalCopyPanel.notice(policy: state.policy, spaceStatus: spaceStatus, backfill: backfill)
        }
        |> distinctUntilChanged

        self.softgramLocalCopyNoticeDisposable?.dispose()
        self.softgramLocalCopyNoticeDisposable = (notice
        |> deliverOnMainQueue).startStrict(next: { [weak self] notice in
            guard let self else {
                return
            }
            let text = notice.flatMap { SoftgramChatLocalCopyStrings.noticeText($0) }
            self.updateChatPresentationInterfaceState(animated: true, interactive: false, { state in
                return state.updatedTitlePanelContext { contexts in
                    var updated = contexts.filter { context in
                        if case .softgramLocalCopyNotice = context {
                            return false
                        } else {
                            return true
                        }
                    }
                    if let text {
                        updated.append(.softgramLocalCopyNotice(text))
                        updated.sort()
                    }
                    return updated == contexts ? contexts : updated
                }
            })
        })
    }

    func openSoftgramLocalCopySettings() {
        guard case let .peer(peerId) = self.chatLocation else {
            return
        }
        self.chatDisplayNode.dismissInput()
        let controller = softgramChatLocalCopySettingsController(context: self.context, peerId: peerId)
        self.push(controller)
    }
}
