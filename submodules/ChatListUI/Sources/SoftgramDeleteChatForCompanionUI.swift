import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import AccountContext
import PresentationDataUtils
import OverlayStatusController

// Softgram step F3: chat-level "Delete for companion", shared by the three chat-delete flows (ChatListControllerImpl,
// ChatListV2Screen, PeerInfoScreen). Visible only while `softgramDeleteForCompanionAvailability != .off` (TelegramCore,
// shipped `.off`); the removal itself additionally requires `.on`. Rules: docs/contracts/step-f-chat-deletion-and-viewer.md.
//
// ChatListUI cannot import SettingsUI (SettingsUI depends on ChatListUI), so the step D settings screen is injected by
// TelegramUI at startup through `makeSettingsController`. Without it the action is never offered.

public enum SoftgramDeleteChatForCompanionUI {
    public static let actionTitle = "Delete for Companion"
    public static let actionTitleGroup = "Delete for Others, Keep Copy"
    public static let confirmTitle = "Save Chat and Delete for Everyone"
    public static let keptTitle = "Chat Kept in Shadow Storage"
    public static let keptText = "The chat was deleted for everyone. Its full local copy stays in Shadow Storage. If the chat starts again, new messages are added to the same copy."
    public static let previewTitle = "Preview Only"
    public static let previewText = "The full history of this chat is saved in its local copy (Shadow Storage). Nothing was deleted: delete for companion is in preview mode."
    public static let failedTitle = "Couldn't Delete for Companion"
    public static let incompleteTitle = "Some Attachments Are Missing"

    /// Builds the step D "what to keep" screen in confirm mode: (context, peerId, confirmTitle, confirmInfo, completion).
    /// Installed by TelegramUI (`SharedAccountContextImpl.init`).
    public static var makeSettingsController: ((AccountContext, EnginePeer.Id, String, @escaping (SoftgramChatLocalCopyPolicy) -> String?, @escaping (SoftgramChatLocalCopyPolicy) -> Void) -> ViewController)?

    /// Whether the delete sheet of this chat shows the action. Callers add it only next to the official
    /// "delete for everyone" action.
    public static func isAvailable(context: AccountContext, peerId: EnginePeer.Id) -> Bool {
        guard softgramDeleteForCompanionAvailability != .off, self.makeSettingsController != nil else {
            return false
        }
        return SoftgramDeleteChatForCompanion.canOffer(peerId: peerId, accountPeerId: context.account.peerId)
    }

    public static let secretKeptTitle = "Secret Chat Kept in Shadow Storage"
    public static let secretKeptText = "The secret chat was deleted for everyone. Its local copy stays in Shadow Storage."
    public static let secretConfirmInfo = "Softgram saves this secret chat according to the settings above, then deletes it for everyone. The local copy stays in Shadow Storage."

    public static func confirmInfo(summary: SoftgramDeleteChatForCompanion.CopySummary) -> String {
        if summary.mode == .full && summary.backfillPhase == .complete {
            return "The full history of this chat is already in its local copy. Softgram checks the copy, then deletes the chat for everyone (up to the newest saved message). The chat stays in Shadow Storage."
        }
        return "Softgram first saves the FULL history of this chat (the copy switches to Full Copy; this can take a while and uses space). Nothing is deleted until the copy is complete, and you can cancel while it downloads. Then the chat is deleted for everyone (up to the newest saved message) and stays in Shadow Storage."
    }

    public static func failureText(_ failure: SoftgramDeleteChatForCompanion.Failure) -> String {
        switch failure {
        case .notEligible:
            return "This chat cannot be deleted for the companion. Nothing was deleted."
        case .historyKeptChanging:
            return "New messages kept arriving while the chat was being deleted. Nothing was deleted; try again."
        case let .removalFailed(reason):
            return reason
        case let .refused(problem):
            let detail: String
            switch problem {
            case .copyNotFull:
                detail = "The local copy of this chat is turned off."
            case let .historyDownloadFailed(error):
                detail = "Downloading the chat history stopped" + (error.map { " (\($0))" } ?? "") + ". Restart it from the chat's local copy settings."
            case let .historyDownloadPaused(reason):
                switch reason {
                case .lowSpace:
                    detail = "There is not enough free space on this device to save the history."
                case .limitReached:
                    detail = "The local copy reached its size limit. Raise the limit to save the full history."
                default:
                    detail = "Downloading the chat history is paused."
                }
            case .historyIncomplete:
                detail = "The full history of this chat is not saved yet."
            case .emptyHistory:
                detail = "This chat has no messages to keep."
            case let .protectedContent(count):
                detail = "\(count) protected message(s) cannot be saved."
            case let .messagesNotCopied(count):
                detail = "\(count) message(s) could not be saved in the local copy."
            case let .attachmentsIncomplete(unavailable, lowSpace, missingFiles):
                detail = "\(unavailable + lowSpace + missingFiles) attachment(s) could not be saved (\(unavailable) unavailable, \(lowSpace) skipped for low space, \(missingFiles) failed verification)."
            }
            return detail + " Nothing was deleted."
        }
    }

    /// Entry point from a delete sheet: opens the settings screen in confirm mode, then runs the flow.
    /// `removed` is called after the chat was removed (so a caller inside the chat can leave it).
    public static func begin(context: AccountContext, peerId: EnginePeer.Id, present: @escaping (ViewController) -> Void, push: @escaping (ViewController) -> Void, removed: @escaping () -> Void) {
        guard self.isAvailable(context: context, peerId: peerId), let makeSettingsController = self.makeSettingsController else {
            return
        }
        let infoSignal: Signal<String, NoError>
        if peerId.namespace == Namespaces.Peer.SecretChat {
            // A secret chat has no server history: no summary, a fixed text.
            infoSignal = .single(self.secretConfirmInfo)
        } else {
            infoSignal = context.engine.messages.deleteChatForCompanionSummary(peerId: peerId)
            |> take(1)
            |> map { summary -> String in
                return self.confirmInfo(summary: summary)
            }
        }
        let _ = (infoSignal
        |> deliverOnMainQueue).startStandalone(next: { info in
            let controller = makeSettingsController(context, peerId, self.confirmTitle, { _ in
                return info
            }, { policy in
                self.run(context: context, peerId: peerId, policy: policy, allowIncompleteAttachments: false, present: present, removed: removed)
            })
            push(controller)
        })
    }

    private static func presentAlert(context: AccountContext, present: (ViewController) -> Void, title: String, text: String) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        present(textAlertController(context: context, title: title, text: text, actions: [TextAlertAction(type: .genericAction, title: presentationData.strings.Common_OK, action: {})]))
    }

    private static func run(context: AccountContext, peerId: EnginePeer.Id, policy: SoftgramChatLocalCopyPolicy, allowIncompleteAttachments: Bool, present: @escaping (ViewController) -> Void, removed: @escaping () -> Void) {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let disposable = MetaDisposable()
        var statusController: ViewController?
        var isRemoving = false
        var didFinish = false

        let dismissStatus: () -> Void = {
            statusController?.dismiss()
            statusController = nil
        }
        // Strong captures only (Swift 6.4: no weak capture in a local closure that also captures a var).
        let presentLoading: (Bool) -> Void = { cancellable in
            dismissStatus()
            let controller = OverlayStatusController(theme: presentationData.theme, type: .loading(cancelled: cancellable ? {
                // Before `.removingChat` nothing was deleted: disposing stops the flow (the copy keeps what it saved).
                guard !isRemoving, !didFinish else {
                    return
                }
                didFinish = true
                disposable.dispose()
                dismissStatus()
            } : nil))
            statusController = controller
            present(controller)
        }

        presentLoading(true)
        disposable.set((context.engine.messages.deleteChatForCompanion(peerId: peerId, policy: policy, waitForHistory: true, allowIncompleteAttachments: allowIncompleteAttachments)
        |> deliverOnMainQueue).startStandalone(next: { phase in
            guard !didFinish else {
                return
            }
            switch phase {
            case .applyingPolicy, .preservingCopy, .waitingForHistory, .waitingForAttachments, .copyComplete:
                break
            case .removingChat:
                if !isRemoving {
                    isRemoving = true
                    presentLoading(false)
                }
            case .completed:
                didFinish = true
                dismissStatus()
                removed()
                if peerId.namespace == Namespaces.Peer.SecretChat {
                    self.presentAlert(context: context, present: present, title: self.secretKeptTitle, text: self.secretKeptText)
                } else {
                    self.presentAlert(context: context, present: present, title: self.keptTitle, text: self.keptText)
                }
            case .previewFinished:
                didFinish = true
                dismissStatus()
                self.presentAlert(context: context, present: present, title: self.previewTitle, text: self.previewText)
            case let .failed(failure):
                didFinish = true
                dismissStatus()
                if case .refused(.attachmentsIncomplete) = failure, !allowIncompleteAttachments {
                    // Ask; never delete silently with missing attachments.
                    present(textAlertController(context: context, title: self.incompleteTitle, text: self.failureText(failure) + " Delete the chat for everyone anyway? Every message the copy keeps is saved, without those attachments.", actions: [
                        TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
                        TextAlertAction(type: .destructiveAction, title: "Delete Anyway", action: {
                            self.run(context: context, peerId: peerId, policy: policy, allowIncompleteAttachments: true, present: present, removed: removed)
                        })
                    ]))
                } else {
                    self.presentAlert(context: context, present: present, title: self.failedTitle, text: self.failureText(failure))
                }
            }
        }))
    }
}
