import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import AccountContext
import PresentationDataUtils
import OverlayStatusController
import SettingsUI

// Softgram step E: "Delete for companion" for messages. The entry in the delete sheet exists only while
// `softgramDeleteForCompanionAvailability != .off` (TelegramCore); the server request additionally requires `.on`.
// Flow and rules: docs/contracts/step-e-delete-for-companion.md.

public enum SoftgramDeleteForCompanionStrings {
    public static let actionTitle = "Delete for Companion"
    public static let actionTitleGroup = "Delete for Others, Keep Copy"
    public static let confirmTitle = "Delete for Companion?"
    public static let confirmAction = "Delete"
    public static func confirmText(count: Int) -> String {
        return (count == 1 ? "The message" : "The \(count) messages") + " will be deleted for everyone. You will still see " + (count == 1 ? "it" : "them") + " in this chat, marked as deleted, and " + (count == 1 ? "it stays" : "they stay") + " in Shadow Storage."
    }
    public static let keptTitle = "Kept in Shadow Storage"
    public static let keptText = "The messages are saved on this device and stay visible here marked as deleted. Telegram is deleting them for everyone."
    public static let previewTitle = "Preview Only"
    public static let previewText = "The messages were saved on this device (Shadow Storage). Nothing was deleted: delete for companion is in preview mode."
    public static let failedTitle = "Couldn't Delete for Companion"
    public static let deletionFailedTitle = "Deletion Failed"

    public static func failureText(_ failure: SoftgramDeleteForCompanion.Failure) -> String {
        switch failure {
        case .notEligible:
            return "These messages cannot be deleted for the companion. Nothing was deleted."
        case let .copyNotDurable(problem):
            let detail: String
            switch problem {
            case .messageMissing:
                detail = "A selected message is no longer available."
            case .protectedContent:
                detail = "Protected messages cannot be saved."
            case .messageNotCopied:
                detail = "A message could not be saved in the local copy."
            case .attachmentUnavailable:
                detail = "An attachment could not be downloaded or saved."
            case .lowDeviceSpace:
                detail = "There is not enough free space on this device."
            case .fileMissing:
                detail = "A saved attachment could not be verified."
            case .timedOut:
                detail = "Saving the local copy took too long."
            }
            return detail + " Nothing was deleted."
        case let .preparationFailed(reason):
            return reason
        case let .deletionFailed(_, confirmed, total):
            if confirmed > 0 {
                return "\(confirmed) of \(total) messages were deleted for everyone. The rest were not confirmed. Your local copies remain saved."
            } else {
                return "Telegram did not confirm the deletion. Your local copies remain saved."
            }
        }
    }
}

extension ChatControllerImpl {
    /// Step I: no settings screen. A short confirmation, then the pooled flow (saved in the general pool, and in the chat's
    /// local copy when it has one, then deleted for everyone).
    func softgramBeginDeleteForCompanion(peerId: EnginePeer.Id, messageIds: Set<EngineMessage.Id>) {
        guard softgramDeleteForCompanionAvailability != .off else {
            return
        }
        self.updateChatPresentationInterfaceState(animated: true, interactive: true, { $0.updatedInterfaceState { $0.withoutSelectionState() } })
        self.chatDisplayNode.dismissInput()
        let ids = Array(messageIds).sorted()
        let alert = textAlertController(context: self.context, title: SoftgramDeleteForCompanionStrings.confirmTitle, text: SoftgramDeleteForCompanionStrings.confirmText(count: ids.count), actions: [
            TextAlertAction(type: .genericAction, title: self.presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: SoftgramDeleteForCompanionStrings.confirmAction, action: { [weak self] in
                self?.softgramRunDeleteForCompanion(peerId: peerId, messageIds: ids)
            })
        ])
        self.present(alert, in: .window(.root))
    }

    private func softgramPresentDeleteForCompanionAlert(title: String, text: String) {
        self.present(textAlertController(context: self.context, title: title, text: text, actions: [TextAlertAction(type: .genericAction, title: self.presentationData.strings.Common_OK, action: {})]), in: .window(.root))
    }

    private func softgramRunDeleteForCompanion(peerId: EnginePeer.Id, messageIds: [EngineMessage.Id]) {
        let disposable = MetaDisposable()
        var statusController: ViewController?
        var isCommitting = false
        var didReportKept = false
        var didFinish = false

        let dismissStatus: () -> Void = {
            statusController?.dismiss()
            statusController = nil
        }
        // Strong capture on purpose (Swift 6.4 miscompiles a weak capture in a local closure that captures a var);
        // it lives only as long as this operation's subscription.
        let presentLoading: (Bool) -> Void = { [self] cancellable in
            dismissStatus()
            let controller = OverlayStatusController(theme: self.presentationData.theme, type: .loading(cancelled: cancellable ? {
                // Before the stage 4 commit, disposing cancels without deleting anything.
                guard !isCommitting, !didFinish else {
                    return
                }
                didFinish = true
                disposable.dispose()
                dismissStatus()
            } : nil))
            statusController = controller
            self.present(controller, in: .window(.root))
        }

        presentLoading(true)
        disposable.set((self.context.engine.messages.deleteMessagesForCompanion(peerId: peerId, messageIds: messageIds)
        |> deliverOnMainQueue).startStandalone(next: { [weak self] phase in
            guard let self, !didFinish else {
                return
            }
            switch phase {
            case .applyingPolicy, .preservingCopy, .copyDurable, .preparingDeletion:
                break
            case .committing:
                if !isCommitting {
                    isCommitting = true
                    presentLoading(false)
                }
            case .deleting, .completed:
                isCommitting = true
                dismissStatus()
                if !didReportKept {
                    didReportKept = true
                    self.softgramPresentDeleteForCompanionAlert(title: SoftgramDeleteForCompanionStrings.keptTitle, text: SoftgramDeleteForCompanionStrings.keptText)
                }
                if case .completed = phase {
                    didFinish = true
                }
            case .previewFinished:
                didFinish = true
                dismissStatus()
                self.softgramPresentDeleteForCompanionAlert(title: SoftgramDeleteForCompanionStrings.previewTitle, text: SoftgramDeleteForCompanionStrings.previewText)
            case let .failed(failure):
                didFinish = true
                dismissStatus()
                let title: String
                if case .deletionFailed = failure {
                    title = SoftgramDeleteForCompanionStrings.deletionFailedTitle
                } else {
                    title = SoftgramDeleteForCompanionStrings.failedTitle
                }
                self.softgramPresentDeleteForCompanionAlert(title: title, text: SoftgramDeleteForCompanionStrings.failureText(failure))
            }
        }))
    }
}
