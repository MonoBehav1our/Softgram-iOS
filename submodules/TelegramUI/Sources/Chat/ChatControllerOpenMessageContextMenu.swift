import Foundation
import UIKit
import SwiftSignalKit
import TelegramCore
import ChatCompanion
import AsyncDisplayKit
import Display
import TelegramNotices
import ContextUI
import AccountContext
import ChatMessageItemView
import ChatMessageItemCommon
import ReactionSelectionNode
import EntityKeyboard
import TextNodeWithEntities
import PremiumUI
import TooltipUI
import TopMessageReactions
import TelegramNotices
import PresentationDataUtils
import ChatPresentationInterfaceState
import ItemListUI
import TextFormat
import OverlayStatusController

private struct SoftgramEditHistoryArguments {
    let context: AccountContext
    let openAttachment: (SoftgramArchivedMessage) -> Void
    let removeHistory: () -> Void
}

private struct SoftgramEditHistoryEntry: ItemListNodeEntry {
    let section: ItemListSectionId
    let text: String
    let isHeading: Bool
    var snapshot: SoftgramArchivedMessage? = nil
    var entities: [MessageTextEntity] = []
    var isAttachment: Bool = false
    var isRemoval: Bool = false

    var stableId: Int32 {
        return self.section * 4 + (self.isRemoval ? 3 : (self.isAttachment ? 2 : (self.isHeading ? 0 : 1)))
    }

    static func < (lhs: Self, rhs: Self) -> Bool { return lhs.stableId < rhs.stableId }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! SoftgramEditHistoryArguments
        if self.isHeading {
            return ItemListSectionHeaderItem(presentationData: presentationData, text: self.text, sectionId: self.section)
        }
        if self.isRemoval {
            return ItemListActionItem(presentationData: presentationData, title: self.text, kind: .destructive, alignment: .natural, sectionId: self.section, style: .blocks, action: arguments.removeHistory)
        }
        if self.isAttachment, let snapshot = self.snapshot {
            if snapshot.hasSavedMedia {
                return ItemListActionItem(presentationData: presentationData, title: self.text, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: { arguments.openAttachment(snapshot) })
            }
            return ItemListMultilineTextItem(presentationData: presentationData, text: self.text, enabledEntityTypes: [], sectionId: self.section, style: .blocks)
        }
        let size = presentationData.fontSize.itemListBaseFontSize
        let formatted = stringWithAppliedEntities(self.text, entities: self.entities,
            baseColor: presentationData.theme.list.itemPrimaryTextColor, linkColor: presentationData.theme.list.itemAccentColor,
            baseFont: Font.regular(size), linkFont: Font.regular(size), boldFont: Font.semibold(size),
            italicFont: Font.italic(size), boldItalicFont: Font.semiboldItalic(size), fixedFont: Font.monospace(size),
            blockQuoteFont: Font.regular(size), message: self.snapshot?.restoredMessage())
        return ItemListTextItem(presentationData: presentationData, text: .custom(context: arguments.context, string: formatted), sectionId: self.section)
    }
}

extension ChatControllerImpl {
    private func openSoftgramEditHistory(message: EngineMessage) {
        let isDeleted = message.id.namespace == Namespaces.Message.SoftgramArchived
        let originalId = isDeleted ? EngineMessage.Id(peerId: message.id.peerId, namespace: Namespaces.Message.Cloud, id: message.id.id) : message.id
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        let arguments = SoftgramEditHistoryArguments(context: self.context, openAttachment: { [weak self] snapshot in
            self?.openSoftgramRevisionAttachment(snapshot)
        }, removeHistory: { [weak self] in
            guard let self else { return }
            let alert = textAlertController(context: self.context, title: "Delete saved edit history?", text: isDeleted ? "This removes saved versions and their attachments from this device. The deleted message stays in the archive." : "This removes saved versions and their attachments from this device. The current message stays in the chat.", actions: [
                TextAlertAction(type: .genericAction, title: self.presentationData.strings.Common_Cancel, action: {}),
                TextAlertAction(type: .destructiveAction, title: "Delete", action: { [weak self] in
                    guard let self else { return }
                    let _ = self.context.engine.messages.softgramRemoveMessageRevisions(id: originalId).startStandalone()
                })
            ])
            self.present(alert, in: .window(.root))
        })
        let state = combineLatest(queue: .mainQueue(), self.updatedPresentationData.1, self.context.engine.messages.softgramMessageRevisions(id: originalId))
        |> map { presentationData, saved -> (ItemListControllerState, (ItemListNodeState, Any)) in
            let versions: [(String, Int32, SoftgramArchivedMessage?, [MessageTextEntity])] = [
                (message.text, message.editedTime ?? message.timestamp, nil, message.attributes.compactMap { $0 as? TextEntitiesMessageAttribute }.flatMap { $0.entities })
            ] + saved.reversed().map { revision in
                (revision.text, revision.timestamp, revision.snapshot, revision.snapshot?.restoredMessage().attributes.compactMap { $0 as? TextEntitiesMessageAttribute }.flatMap { $0.entities } ?? [])
            }
            var entries: [SoftgramEditHistoryEntry] = []
            for (index, version) in versions.enumerated() {
                let time = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(version.1)))
                let section = ItemListSectionId(index)
                entries.append(SoftgramEditHistoryEntry(section: section, text: index == 0 ? (isDeleted ? "Deleted · \(time)" : "Current · \(time)") : time, isHeading: true))
                entries.append(SoftgramEditHistoryEntry(section: section, text: version.0.isEmpty ? "Empty text" : version.0, isHeading: false, snapshot: version.2, entities: version.3))
                if let snapshot = version.2, snapshot.hasMediaAttachment {
                    let title = snapshot.hasSavedMedia ? (snapshot.isMediaIncomplete ? "Open saved attachment · incomplete copy" : "Open saved attachment") : "Attachment is being saved or is unavailable"
                    entries.append(SoftgramEditHistoryEntry(section: section, text: title, isHeading: false, snapshot: snapshot, isAttachment: true))
                }
            }
            if !saved.isEmpty {
                entries.append(SoftgramEditHistoryEntry(section: ItemListSectionId(versions.count), text: "Delete saved edit history", isHeading: false, isRemoval: true))
            }
            let itemPresentationData = ItemListPresentationData(presentationData)
            let controllerState = ItemListControllerState(presentationData: itemPresentationData, title: .text("Edit History"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
            let list = ItemListNodeState(presentationData: itemPresentationData, entries: entries, style: .blocks, animateChanges: false)
            return (controllerState, (list, arguments))
        }
        let controller = ItemListController(context: self.context, state: state)
        controller.navigationPresentation = .modal
        self.push(controller)
    }

    private func openSoftgramRevisionAttachment(_ snapshot: SoftgramArchivedMessage) {
        let _ = (self.context.engine.messages.softgramPrepareArchivedMessage(snapshot: snapshot)
        |> deliverOnMainQueue).startStandalone(next: { [weak self] prepared in
            self?.presentSoftgramArchivedAttachment(prepared)
        })
    }

    func openSoftgramArchivedMessage(id: EngineMessage.Id, stableId: UInt32) {
        let _ = (self.context.engine.messages.softgramPrepareArchivedMessage(id: id, stableId: stableId)
        |> deliverOnMainQueue).startStandalone(next: { [weak self] prepared in
            self?.presentSoftgramArchivedAttachment(prepared)
        })
    }

    private func presentSoftgramArchivedAttachment(_ prepared: EngineRawMessage?) {
        guard let prepared else {
            self.presentSoftgramAttachmentUnavailable()
            return
        }
        // The engine restored only generation-owned resources before emitting this snapshot.
        // A standalone gallery must never search live chat history for another version of this ID.
        let params = OpenChatMessageParams(context: self.context, updatedPresentationData: self.updatedPresentationData,
            chatLocation: nil, chatFilterTag: nil, chatLocationContextHolder: nil,
            message: prepared, standalone: true, reverseMessageGalleryOrder: false,
            navigationController: self.navigationController as? NavigationController,
            dismissInput: {}, present: { [weak self] controller, arguments, _ in self?.present(controller, in: .window(.root), with: arguments) },
            transitionNode: { _, _, _ in nil }, addToTransitionSurface: { _ in }, openUrl: { _ in },
            openPeer: { _, _ in }, callPeer: { _, _ in }, openConferenceCall: { _ in }, enqueueMessage: { _ in },
            sendSticker: nil, sendEmoji: nil, setupTemporaryHiddenMedia: { _, _, _ in }, chatAvatarHiddenMedia: { _, _ in })
        if !self.context.sharedContext.openChatMessage(params) { self.presentSoftgramAttachmentUnavailable() }
    }

    private func presentSoftgramAttachmentUnavailable() {
        self.present(textAlertController(context: self.context, title: "Attachment unavailable", text: "A complete local copy of this attachment is not available.", actions: [TextAlertAction(type: .defaultAction, title: self.presentationData.strings.Common_OK, action: {})]), in: .window(.root))
    }

    private func confirmAndPrepareShadowDeletion(messageId: EngineMessage.Id) {
        let confirmation = textAlertController(context: self.context, title: "Delete for everyone and keep local copy?", text: "The version available during preparation will be saved on this device before Telegram is asked to delete the message for everyone. If a change is detected before the request is sent, the operation stops. Telegram's confirmation may take time.", actions: [
            TextAlertAction(type: .genericAction, title: self.presentationData.strings.Common_Cancel, action: {}),
            TextAlertAction(type: .destructiveAction, title: "Delete for everyone", action: { [weak self] in
                self?.prepareShadowDeletion(messageId: messageId)
            })
        ])
        self.present(confirmation, in: .window(.root))
    }

    private func prepareShadowDeletion(messageId: EngineMessage.Id) {
        let preparationDisposable = MetaDisposable()
        var isCommitting = false
        var didFinish = false
        var statusController: ViewController?

        let presentLoading: (Bool) -> Void = { [weak self] cancellable in
            guard let self else { return }
            statusController?.dismiss()
            let controller = OverlayStatusController(theme: self.presentationData.theme, type: .loading(cancelled: cancellable ? {
                guard !isCommitting, !didFinish else { return }
                didFinish = true
                preparationDisposable.dispose()
                statusController?.dismiss()
                statusController = nil
            } : nil))
            statusController = controller
            self.present(controller, in: .window(.root))
        }
        let finishWithFailure: (String) -> Void = { [weak self] reason in
            guard let self, !didFinish else { return }
            didFinish = true
            preparationDisposable.dispose()
            statusController?.dismiss()
            statusController = nil
            self.present(textAlertController(context: self.context, title: "Couldn't delete for everyone", text: reason, actions: [TextAlertAction(type: .genericAction, title: self.presentationData.strings.Common_OK, action: {})]), in: .window(.root))
        }

        presentLoading(true)
        preparationDisposable.set((self.context.engine.messages.prepareShadowDeletion(peerId: messageId.peerId, messageIds: [messageId])
        |> deliverOnMainQueue).start(next: { [weak self] state in
            guard let self, !didFinish else { return }
            switch state {
            case .preparing:
                break
            case .committing:
                isCommitting = true
                presentLoading(false)
            case let .queued(operationId):
                isCommitting = true
                preparationDisposable.dispose()
                statusController?.dismiss()
                statusController = nil
                didFinish = true
                // Read the persisted result once; the chat history continues observing pending and
                // failed operations without holding a modal spinner or a long-lived UI subscription.
                let _ = (self.context.engine.messages.shadowDeletionStatus(operationId: operationId)
                |> take(1)
                |> deliverOnMainQueue).startStandalone(next: { [weak self] status in
                    guard let self else { return }
                    let title: String
                    let detail: String
                    if let status {
                        switch status.state {
                        case .pending:
                            title = "Deletion pending"
                            detail = "The local copy is saved. Telegram has not yet confirmed deletion; the message will show its pending status in this chat."
                        case .confirmed:
                            title = "Deleted for everyone"
                            detail = "Telegram confirmed deletion. The local copy is saved on this device."
                        case .failed:
                            title = "Couldn't delete for everyone"
                            detail = "Telegram did not confirm the deletion. The local copy remains saved."
                        }
                    } else {
                        title = "Deletion status unavailable"
                        detail = "The local copy is saved, but the deletion status could not be read."
                    }
                    self.present(textAlertController(context: self.context, title: title, text: detail, actions: [TextAlertAction(type: .genericAction, title: self.presentationData.strings.Common_OK, action: {})]), in: .window(.root))
                })
            case let .failed(reason):
                finishWithFailure(reason)
            }
        }))
    }

    func openMessageContextMenu(message: EngineMessage, selectAll: Bool, node: ASDisplayNode, frame: CGRect, anyRecognizer: UIGestureRecognizer?, location: CGPoint?) -> Void {
        if self.presentationInterfaceState.interfaceState.selectionState != nil {
            return
        }
        if message.id.namespace == Namespaces.Message.SoftgramArchived {
            let source: ContextContentSource
            if let location {
                source = .location(ChatMessageContextLocationContentSource(controller: self, location: node.view.convert(node.bounds, to: nil).origin.offsetBy(dx: location.x, dy: location.y)))
            } else {
                source = .extracted(ChatMessageContextExtractedContentSource(chatController: self, chatNode: self.chatDisplayNode, engine: self.context.engine, message: message, selectAll: false, keepDefaultContentTouches: false))
            }
            let items: [ContextMenuItem] = [.action(ContextMenuActionItem(text: "Delete local copy", textColor: .destructive, icon: { theme in
                return generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Delete"), color: theme.contextMenu.destructiveColor)
            }, action: { [weak self] controller, _ in
                let presentConfirmation = { [weak self] in
                    guard let self else { return }
                    let alert = textAlertController(context: self.context, title: "Delete local copy?", text: "This removes the saved copy of this message and its edit history from this device.", actions: [
                        TextAlertAction(type: .genericAction, title: self.presentationData.strings.Common_Cancel, action: {}),
                        TextAlertAction(type: .destructiveAction, title: "Delete", action: { [weak self] in
                            guard let self else { return }
                            let _ = self.context.engine.messages.softgramRemoveArchivedMessage(id: message.id, stableId: message.stableId).startStandalone()
                        })
                    ])
                    self.present(alert, in: .window(.root))
                }
                if let controller {
                    controller.dismiss(result: .default, completion: presentConfirmation)
                } else {
                    presentConfirmation()
                }
            }))]
            let originalId = EngineMessage.Id(peerId: message.id.peerId, namespace: Namespaces.Message.Cloud, id: message.id.id)
            let menuItems = self.context.engine.messages.softgramMessageRevisions(id: originalId)
            |> take(1)
            |> deliverOnMainQueue
            |> map { [weak self] revisions -> ContextController.Items in
                var updated = items
                if !revisions.isEmpty {
                    updated.append(.action(ContextMenuActionItem(text: "Edit History", icon: { theme in
                        generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Time"), color: theme.contextMenu.primaryColor)
                    }, action: { [weak self] controller, _ in
                        let open: () -> Void = { [weak self] in self?.openSoftgramEditHistory(message: message) }
                        if let controller { controller.dismiss(result: .default, completion: open) } else { open() }
                    })))
                }
                return ContextController.Items(content: .list(updated))
            }
            let controller = makeContextController(presentationData: self.presentationData, source: source, items: menuItems, recognizer: anyRecognizer as? TapLongTapOrDoubleTapGestureRecognizer, gesture: anyRecognizer as? ContextGesture, disableScreenshots: false)
            self.currentContextController = controller
            self.window?.presentInGlobalOverlay(controller)
            return
        }
        let presentationData = self.presentationData
        
        self.dismissAllTooltips()
        
        let recognizer: TapLongTapOrDoubleTapGestureRecognizer? = anyRecognizer as? TapLongTapOrDoubleTapGestureRecognizer
        let gesture: ContextGesture? = anyRecognizer as? ContextGesture
        if let messages = self.chatDisplayNode.historyNode.messageGroupInCurrentHistoryView(message.id) {
            (self.view.window as? WindowHost)?.cancelInteractiveKeyboardGestures()
            self.chatDisplayNode.cancelInteractiveKeyboardGestures()
            var updatedMessages = messages
            for i in 0 ..< updatedMessages.count {
                if updatedMessages[i].id == message.id {
                    let message = updatedMessages.remove(at: i)
                    updatedMessages.insert(message, at: 0)
                    break
                }
            }
            
            guard let topMessage = updatedMessages.first else {
                return
            }

            let canBypassReactionRestrictions = canBypassRestrictions(chatPresentationInterfaceState: self.presentationInterfaceState)
            let revisions: Signal<[SoftgramMessageRevision], NoError>
            if message.id.namespace == Namespaces.Message.Cloud,
               !self.presentationInterfaceState.copyProtectionEnabled,
               !self.presentationInterfaceState.myCopyProtectionEnabled {
                revisions = self.context.engine.messages.softgramMessageRevisions(id: message.id)
                |> take(1)
            } else {
                revisions = .single([])
            }
            let tipsAndRevisions = combineLatest(
                ApplicationSpecificNotice.getChatTextSelectionTips(accountManager: self.context.sharedContext.accountManager),
                revisions
            )

            let _ = combineLatest(queue: .mainQueue(),
                self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: self.context.account.peerId)),
                contextMenuForChatPresentationInterfaceState(chatPresentationInterfaceState: self.presentationInterfaceState, context: self.context, messages: updatedMessages, controllerInteraction: self.controllerInteraction, selectAll: selectAll, interfaceInteraction: self.interfaceInteraction, messageNode: node as? ChatMessageItemView),
                chatAvailableMessageActionsImpl(engine: self.context.engine, accountPeerId: self.context.account.peerId, messageIds: Set([message.id]), messages: [message.id: message._asMessage()], keepUpdated: false),
                peerMessageAllowedReactions(context: self.context, message: topMessage, ignoreDefault: canBypassReactionRestrictions),
                peerMessageSelectedReactions(context: self.context, message: EngineMessage(topMessage)),
                topMessageReactions(context: self.context, message: topMessage, subPeerId: self.chatLocation.threadId.flatMap(EnginePeer.Id.init), ignoreDefault: canBypassReactionRestrictions),
                tipsAndRevisions
            ).startStandalone(next: { [weak self] peer, actions, availableMessageActions, allowedReactionsAndStars, selectedReactions, topReactions, tipsAndRevisions in
                let (chatTextSelectionTips, revisions) = tipsAndRevisions
                guard let self else {
                    return
                }
                
                var (allowedReactions, _) = allowedReactionsAndStars
                
                var actions = actions
                switch actions.content {
                case let .list(itemList):
                    var itemList = itemList
                    if !revisions.isEmpty {
                        if !itemList.isEmpty {
                            itemList.append(.separator)
                        }
                        itemList.append(.action(ContextMenuActionItem(text: "Edit History", icon: { theme in
                            generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Time"), color: theme.contextMenu.primaryColor)
                        }, action: { [weak self] controller, _ in
                            let open: () -> Void = { [weak self] in
                                self?.openSoftgramEditHistory(message: message)
                            }
                            if let controller {
                                controller.dismiss(result: .default, completion: { open() })
                            } else {
                                open()
                            }
                        })))
                    }
                    // Step I: the old "Delete for everyone and keep local copy" entry is gone; the delete sheet's "Delete for
                    // Companion" (`ChatControllerAdminBanUsers.swift`) is the only preserve-and-delete entry.
                    if itemList.isEmpty {
                        return
                    }
                    actions.content = .list(itemList)
                case .custom, .twoLists:
                    break
                }
                
                if allowedReactions != nil, case let .customChatContents(customChatContents) = self.presentationInterfaceState.subject {
                    if case let .hashTagSearch(publicPosts) = customChatContents.kind, publicPosts {
                        allowedReactions = nil
                    }
                }

                var tip: ContextController.Tip?
                
                if tip == nil {
                    let isAd = message.adAttribute != nil
                        
                    var isAction = false
                    for media in message.media {
                        if media is TelegramMediaAction {
                            isAction = true
                            break
                        }
                    }
                    if self.presentationInterfaceState.myCopyProtectionEnabled && !isAction && !isAd {
                        tip = .messageCopyProtection(text: self.presentationData.strings.Conversation_CopyProtectionInfoPrivateYou)
                    } else if self.presentationInterfaceState.copyProtectionEnabled && !isAction && !isAd {
                        if case .scheduledMessages = self.subject {
                        } else {
                            if let peer = self.presentationInterfaceState.renderedPeer?.peer {
                                if peer is TelegramUser {
                                    tip = .messageCopyProtection(text: self.presentationData.strings.Conversation_CopyProtectionInfoPrivate(EnginePeer(peer).compactDisplayTitle).string)
                                } else {
                                    var isChannel = false
                                    if let channel = self.presentationInterfaceState.renderedPeer?.peer as? TelegramChannel, case .broadcast = channel.info {
                                        isChannel = true
                                    }
                                    tip = .messageCopyProtection(text: isChannel ? self.presentationData.strings.Conversation_CopyProtectionInfoChannel : self.presentationData.strings.Conversation_CopyProtectionInfoGroup)
                                }
                            }
                        }
                    } else {
                        let numberOfComponents = message.text.components(separatedBy: CharacterSet.whitespacesAndNewlines).count
                        let displayTextSelectionTip = numberOfComponents >= 3 && !message.text.isEmpty && chatTextSelectionTips < 3 && !isAd
                        if displayTextSelectionTip {
                            let _ = ApplicationSpecificNotice.incrementChatTextSelectionTips(accountManager: self.context.sharedContext.accountManager).startStandalone()
                            tip = .textSelection
                        }
                    }
                }
                
                if messages.contains(where: { $0.pendingProcessingAttribute != nil }) {
                    tip = .videoProcessing
                }

                if actions.tip == nil {
                    actions.tip = tip
                }
                
                actions.context = self.context
                actions.animationCache = self.controllerInteraction?.presentationContext.animationCache
                                                         
                if canAddMessageReactions(message: EngineMessage(topMessage)), let allowedReactions = allowedReactions, !topReactions.isEmpty {
                    actions.reactionItems = topReactions.map { ReactionContextItem.reaction(item: $0, icon: .none) }
                    actions.selectedReactionItems = selectedReactions.reactions
                    if message.areReactionsTags(accountPeerId: self.context.account.peerId) {
                        if self.presentationInterfaceState.isPremium {
                            actions.reactionsTitle = presentationData.strings.Chat_ContextMenuTagsTitle
                        } else {
                            actions.reactionsTitle = presentationData.strings.Chat_MessageContextMenu_NonPremiumTagsTitle
                            actions.reactionsLocked = true
                            actions.selectedReactionItems = Set()
                        }
                        actions.allPresetReactionsAreAvailable = true
                    }
                    
                    if let channel = self.presentationInterfaceState.renderedPeer?.peer as? TelegramChannel, case .broadcast = channel.info {
                        actions.alwaysAllowPremiumReactions = true
                    }
                    
                    if !actions.reactionItems.isEmpty {
                        let reactionItems: [EmojiComponentReactionItem] = actions.reactionItems.compactMap { item -> EmojiComponentReactionItem? in
                            switch item {
                            case let .reaction(reaction, _):
                                return EmojiComponentReactionItem(reaction: reaction.reaction.rawValue, file: reaction.stillAnimation)
                            default:
                                return nil
                            }
                        }
                        
                        var allReactionsAreAvailable = false
                        switch allowedReactions {
                        case .set:
                            allReactionsAreAvailable = false
                        case .all:
                            allReactionsAreAvailable = true
                        }
                        
                        if let channel = self.presentationInterfaceState.renderedPeer?.chatMainPeer as? TelegramChannel, case .broadcast = channel.info {
                            allReactionsAreAvailable = false
                        }
                        
                        if allReactionsAreAvailable {
                            let premiumConfiguration = PremiumConfiguration.with(appConfiguration: context.currentAppConfiguration.with { $0 })
                            actions.getEmojiContent = { [weak self] animationCache, animationRenderer in
                                guard let self else {
                                    preconditionFailure()
                                }
                                
                                return EmojiPagerContentComponent.emojiInputData(
                                    context: self.context,
                                    animationCache: animationCache,
                                    animationRenderer: animationRenderer,
                                    isStandalone: false,
                                    subject: message.areReactionsTags(accountPeerId: self.context.account.peerId) ? .messageTag : .reaction(onlyTop: false),
                                    hasTrending: false,
                                    topReactionItems: reactionItems,
                                    areUnicodeEmojiEnabled: false,
                                    areCustomEmojiEnabled: !premiumConfiguration.isPremiumDisabled,
                                    chatPeerId: self.chatLocation.peerId,
                                    selectedItems: selectedReactions.files
                                )
                            }
                        } else if reactionItems.count > 16 {
                            actions.getEmojiContent = { [weak self] animationCache, animationRenderer in
                                guard let self else {
                                    preconditionFailure()
                                }
                                
                                return EmojiPagerContentComponent.emojiInputData(
                                    context: self.context,
                                    animationCache: animationCache,
                                    animationRenderer: animationRenderer,
                                    isStandalone: false,
                                    subject: .reaction(onlyTop: true),
                                    hasTrending: false,
                                    topReactionItems: reactionItems,
                                    areUnicodeEmojiEnabled: false,
                                    areCustomEmojiEnabled: false,
                                    chatPeerId: self.chatLocation.peerId,
                                    selectedItems: selectedReactions.files
                                )
                            }
                        }
                    }
                }
                
                self.chatDisplayNode.messageTransitionNode.dismissMessageReactionContexts()
                
                let presentationContext = self.controllerInteraction?.presentationContext
                
                var emojiFileIds: [Int64] = []
                if let entitiesAttribute = message.textEntitiesAttribute {
                    for entity in entitiesAttribute.entities {
                        if case let .CustomEmoji(_, fileId) = entity.type {
                            emojiFileIds.append(fileId)
                        }
                    }
                }
                // A rich message carries its custom emoji inside the page rather than as entities.
                // The full page when one is cached, so emoji behind "Show More" count too.
                if let richText = message.richText {
                    emojiFileIds.append(contentsOf: (richText.fullInstantPage ?? richText.instantPage).customEmojiFileIds)
                }
                let premiumConfiguration = PremiumConfiguration.with(appConfiguration: context.currentAppConfiguration.with { $0 })
                
                if !emojiFileIds.isEmpty && !premiumConfiguration.isPremiumDisabled {
                    tip = .animatedEmoji(text: nil, arguments: nil, file: nil, action: nil)
                    actions.tip = tip
                    
                    // The pack's title replaces the placeholder in place (`tipSignal`), so the menu grows to it with an
                    // animation rather than being rebuilt.
                    let context = self.context
                    actions.tipSignal = context.engine.stickers.resolveInlineStickers(fileIds: emojiFileIds)
                    |> mapToSignal { [weak self] files -> Signal<ContextController.Tip?, NoError> in
                        var packReferences: [StickerPackReference] = []
                        var existingIds = Set<Int64>()
                        for (_, file) in files {
                            loop: for attribute in file.attributes {
                                if case let .CustomEmoji(_, _, _, packReference) = attribute, let packReference = packReference {
                                    if case let .id(id, _) = packReference, !existingIds.contains(id) {
                                        packReferences.append(packReference)
                                        existingIds.insert(id)
                                    }
                                    break loop
                                }
                            }
                        }
                        
                        let action = { [weak self] in
                            guard let self else {
                                return
                            }
                            self.presentEmojiList(references: packReferences)
                        }
                        
                        if packReferences.count > 1 {
                            return .single(.animatedEmoji(text: presentationData.strings.ChatContextMenu_EmojiSet(Int32(packReferences.count)), arguments: nil, file: nil, action: action))
                        } else if let reference = packReferences.first {
                            return context.engine.stickers.loadedStickerPack(reference: reference, forceActualized: false)
                            |> filter { result in
                                if case .result = result {
                                    return true
                                } else {
                                    return false
                                }
                            }
                            |> mapToSignal { result -> Signal<ContextController.Tip?, NoError> in
                                if case let .result(info, items, _) = result, let presentationContext = presentationContext {
                                    return .single(.animatedEmoji(
                                        text: presentationData.strings.ChatContextMenu_EmojiSetSingle(info.title).string,
                                        arguments: TextNodeWithEntities.Arguments(
                                            context: context,
                                            cache: presentationContext.animationCache,
                                            renderer: presentationContext.animationRenderer,
                                            placeholderColor: .clear,
                                            attemptSynchronous: true
                                        ),
                                        file: items.first?.file._parse(),
                                        action: action
                                    ))
                                } else {
                                    return .complete()
                                }
                            }
                        } else {
                            return .single(nil)
                        }
                    }
                }
                
                var keepDefaultContentTouches = false
                for media in message.media {
                    if media is TelegramMediaImage {
                        keepDefaultContentTouches = true
                    } else if let file = media as? TelegramMediaFile, file.isVideo {
                        keepDefaultContentTouches = true
                    }
                }
                
                let source: ContextContentSource
                if let location = location {
                    source = .location(ChatMessageContextLocationContentSource(controller: self, location: node.view.convert(node.bounds, to: nil).origin.offsetBy(dx: location.x, dy: location.y)))
                } else {
                    source = .extracted(ChatMessageContextExtractedContentSource(chatController: self, chatNode: self.chatDisplayNode, engine: self.context.engine, message: message, selectAll: selectAll, keepDefaultContentTouches: keepDefaultContentTouches))
                }
                
                self.canReadHistory.set(false)
                
                var hideReactionPanelTail = false
                for media in message.media {
                    if let action = media as? TelegramMediaAction {
                        switch action.action {
                        case .phoneCall:
                            break
                        case .conferenceCall:
                            break
                        default:
                            hideReactionPanelTail = true
                        }
                    }
                }
                
                let isSecret = self.presentationInterfaceState.copyProtectionEnabled || self.presentationInterfaceState.myCopyProtectionEnabled
                let controller = makeContextController(presentationData: self.presentationData, source: source, items: .single(actions), recognizer: recognizer, gesture: gesture, disableScreenshots: isSecret, hideReactionPanelTail: hideReactionPanelTail)
                controller.dismissed = { [weak self] in
                    self?.canReadHistory.set(true)
                }
                self.currentContextController = controller
                
                controller.premiumReactionsSelected = { [weak self, weak controller] in
                    guard let self else {
                        return
                    }
                    
                    controller?.dismissWithoutContent()
                    guard !self.presentAccountFrozenInfoIfNeeded(delay: true) else {
                        return
                    }
                    self.presentTagPremiumPaywall()
                }
                
                controller.reactionSelected = { [weak self, weak controller] chosenUpdatedReaction, isLarge in
                    guard let self else {
                        return
                    }
                    
                    guard !self.presentAccountFrozenInfoIfNeeded(delay: true) else {
                        controller?.dismiss(completion: {})
                        return
                    }
                    
                    guard let message = messages.first else {
                        return
                    }
                    
                    controller?.view.endEditing(true)
                    
                    if case .stars = chosenUpdatedReaction.reaction {
                        if !canSendReactionsToChat(self.presentationInterfaceState) {
                            if let controller {
                                controller.dismiss(completion: { [weak self] in
                                    self?.displaySendReactionRestrictedToast()
                                })
                            } else {
                                self.displaySendReactionRestrictedToast()
                            }
                            return
                        }

                        if isLarge {
                            if let controller {
                                controller.dismiss(completion: { [weak self] in
                                    guard let self else {
                                        return
                                    }
                                    self.openMessageSendStarsScreen(message: EngineMessage(message))
                                })
                            }
                            return
                        }
                        
                        let isFirst = !"".isEmpty
                        
                        self.chatDisplayNode.historyNode.forEachItemNode { itemNode in
                            if let itemNode = itemNode as? ChatMessageItemView, let item = itemNode.item {
                                if item.message.id == message.id {
                                    let chosenReaction: MessageReaction.Reaction = .stars
                                    itemNode.awaitingAppliedReaction = (chosenReaction, { [weak self, weak itemNode] in
                                        guard let self, let controller = controller else {
                                            return
                                        }
                                        if let itemNode = itemNode, let targetView = itemNode.targetReactionView(value: chosenReaction) {
                                            self.chatDisplayNode.messageTransitionNode.addMessageContextController(messageId: item.message.id, contextController: controller)
                                            
                                            var hideTargetButton: UIView?
                                            if isFirst {
                                                hideTargetButton = targetView.superview
                                            }
                                            
                                            controller.dismissWithReaction(value: chosenReaction, targetView: targetView, hideNode: true, animateTargetContainer: hideTargetButton, addStandaloneReactionAnimation: { [weak self] standaloneReactionAnimation in
                                                guard let self else {
                                                    return
                                                }
                                                self.chatDisplayNode.messageTransitionNode.addMessageStandaloneReactionAnimation(messageId: item.message.id, standaloneReactionAnimation: standaloneReactionAnimation)
                                                standaloneReactionAnimation.frame = self.chatDisplayNode.bounds
                                                self.chatDisplayNode.addSubnode(standaloneReactionAnimation)
                                            }, onHit: { [weak self, weak itemNode] in
                                                guard let self else {
                                                    return
                                                }
                                                if let itemNode = itemNode, let targetView = itemNode.targetReactionView(value: chosenReaction) {
                                                    if !"".isEmpty {
                                                        if self.context.sharedContext.energyUsageSettings.fullTranslucency {
                                                            self.chatDisplayNode.wrappingNode.triggerRipple(at: targetView.convert(targetView.bounds.center, to: self.chatDisplayNode.view))
                                                        }
                                                    }
                                                }
                                            }, completion: {})
                                        } else {
                                            controller.dismiss()
                                        }
                                    })
                                }
                            }
                        }
                        
                        guard let starsContext = self.context.starsContext else {
                            return
                        }
                        let _ = (combineLatest(
                            starsContext.state,
                            self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.ReactionSettings(id: message.id.peerId))
                        )
                        |> take(1)
                        |> deliverOnMainQueue).start(next: { [weak self] state, reactionSettings in
                            guard let strongSelf = self, let balance = state?.balance else {
                                return
                            }
                            
                            if case let .known(reactionSettings) = reactionSettings, let starsAllowed = reactionSettings.starsAllowed, !starsAllowed {
                                if let peer = strongSelf.presentationInterfaceState.renderedPeer?.chatMainPeer {
                                    let alertController = textAlertController(
                                        context: strongSelf.context,
                                        title: nil,
                                        text: strongSelf.presentationData.strings.Chat_ToastStarsReactionsDisabled(peer.debugDisplayTitle).string,
                                        actions: [
                                            TextAlertAction(type: .genericAction, title: strongSelf.presentationData.strings.Common_OK, action: {})
                                        ]
                                    )
                                    strongSelf.present(alertController, in: .window(.root))
                                }
                                return
                            }
                            
                            if balance < StarsAmount(value: 1, nanos: 0) {
                                controller?.dismiss(completion: {
                                    guard let strongSelf = self else {
                                        return
                                    }
                                    
                                    let _ = (strongSelf.context.engine.payments.starsTopUpOptions()
                                    |> take(1)
                                    |> deliverOnMainQueue).startStandalone(next: { [weak strongSelf] options in
                                        guard let strongSelf else {
                                            return
                                        }
                                        guard let starsContext = strongSelf.context.starsContext else {
                                            return
                                        }
                                        
                                        let purchaseScreen = strongSelf.context.sharedContext.makeStarsPurchaseScreen(context: strongSelf.context, starsContext: starsContext, options: options, purpose: .reactions(peerId: message.id.peerId, requiredStars: 1), targetPeerId: nil, customTheme: nil, completion: { result in
                                            let _ = result
                                        })
                                        strongSelf.push(purchaseScreen)
                                    })
                                })
                                
                                return
                            }
                            
                            let _ = (strongSelf.context.engine.messages.sendStarsReaction(id: message.id, count: 1, privacy: nil)
                            |> deliverOnMainQueue).startStandalone(next: { privacy in
                                guard let strongSelf = self else {
                                    return
                                }
                                strongSelf.displayOrUpdateSendStarsUndo(messageId: message.id, count: 1, privacy: privacy)
                            })
                        })
                    } else {
                        let chosenReaction: MessageReaction.Reaction = chosenUpdatedReaction.reaction
                        
                        let currentReactions = mergedMessageReactions(attributes: message.attributes, isTags: message.areReactionsTags(accountPeerId: self.context.account.peerId))?.reactions ?? []
                        var updatedReactions: [MessageReaction.Reaction] = currentReactions.filter(\.isSelected).map(\.value)
                        var removedReaction: MessageReaction.Reaction?
                        var isFirst = false
                        
                        if let index = updatedReactions.firstIndex(where: { $0 == chosenReaction }) {
                            removedReaction = chosenReaction
                            updatedReactions.remove(at: index)
                        } else {
                            updatedReactions.append(chosenReaction)
                            isFirst = !currentReactions.contains(where: { $0.value == chosenReaction })
                        }
                        
                        if removedReaction == nil && !canSendReactionsToChat(self.presentationInterfaceState) {
                            if let controller {
                                controller.dismiss(completion: { [weak self] in
                                    self?.displaySendReactionRestrictedToast()
                                })
                            } else {
                                self.displaySendReactionRestrictedToast()
                            }
                            return
                        }

                        if message.areReactionsTags(accountPeerId: self.context.account.peerId) {
                            if removedReaction == nil, !topReactions.contains(where: { $0.reaction.rawValue == chosenReaction }) {
                                if !self.presentationInterfaceState.isPremium {
                                    controller?.premiumReactionsSelected?()
                                    return
                                }
                            }
                        } else {
                            if removedReaction == nil, case .custom = chosenReaction {
                                if let peer = self.presentationInterfaceState.renderedPeer?.peer as? TelegramChannel, case .broadcast = peer.info {
                                } else {
                                    if !self.presentationInterfaceState.isPremium {
                                        controller?.premiumReactionsSelected?()
                                        return
                                    }
                                }
                            }
                        }
                        
                        self.chatDisplayNode.historyNode.forEachItemNode { itemNode in
                            if let itemNode = itemNode as? ChatMessageItemView, let item = itemNode.item {
                                if item.message.id == message.id {
                                    if removedReaction == nil && !updatedReactions.isEmpty {
                                        itemNode.awaitingAppliedReaction = (chosenReaction, { [weak self, weak itemNode] in
                                            guard let self, let controller = controller else {
                                                return
                                            }
                                            if let itemNode = itemNode, let targetView = itemNode.targetReactionView(value: chosenReaction) {
                                                self.chatDisplayNode.messageTransitionNode.addMessageContextController(messageId: item.message.id, contextController: controller)
                                                
                                                var hideTargetButton: UIView?
                                                if isFirst {
                                                    hideTargetButton = targetView.superview
                                                }
                                                
                                                controller.dismissWithReaction(value: chosenReaction, targetView: targetView, hideNode: true, animateTargetContainer: hideTargetButton, addStandaloneReactionAnimation: { [weak self] standaloneReactionAnimation in
                                                    guard let self else {
                                                        return
                                                    }
                                                    self.chatDisplayNode.messageTransitionNode.addMessageStandaloneReactionAnimation(messageId: item.message.id, standaloneReactionAnimation: standaloneReactionAnimation)
                                                    standaloneReactionAnimation.frame = self.chatDisplayNode.bounds
                                                    self.chatDisplayNode.addSubnode(standaloneReactionAnimation)
                                                }, onHit: nil, completion: { [weak self, weak itemNode, weak targetView] in
                                                    guard let self, let itemNode, let targetView else {
                                                        return
                                                    }
                                                    
                                                    if self.chatLocation.peerId == self.context.account.peerId {
                                                        let _ = (ApplicationSpecificNotice.getSavedMessageTagLabelSuggestion(accountManager: self.context.sharedContext.accountManager)
                                                                 |> take(1)
                                                                 |> deliverOnMainQueue).startStandalone(next: { [weak self, weak targetView, weak itemNode] value in
                                                            guard let self, let targetView, let itemNode else {
                                                                return
                                                            }
                                                            if value >= 3 {
                                                                return
                                                            }
                                                            
                                                            let _ = itemNode
                                                            
                                                            let rect = self.chatDisplayNode.view.convert(targetView.bounds, from: targetView).insetBy(dx: -8.0, dy: -8.0)
                                                            let tooltipScreen = TooltipScreen(account: self.context.account, sharedContext: self.context.sharedContext, text: .plain(text: self.presentationData.strings.Chat_TooltipAddTagLabel), location: .point(rect, .bottom), displayDuration: .manual, shouldDismissOnTouch: { _, _ in
                                                                return .dismiss(consume: false)
                                                            })
                                                            self.present(tooltipScreen, in: .current)
                                                            
                                                            let _ = ApplicationSpecificNotice.incrementSavedMessageTagLabelSuggestion(accountManager: self.context.sharedContext.accountManager).startStandalone()
                                                        })
                                                    }
                                                })
                                            } else {
                                                controller.dismiss()
                                            }
                                        })
                                    } else {
                                        itemNode.awaitingAppliedReaction = (nil, {
                                            controller?.dismiss()
                                        })
                                    }
                                }
                            }
                        }
                        
                        let mappedUpdatedReactions = updatedReactions.map { reaction -> UpdateMessageReaction in
                            switch reaction {
                            case let .builtin(value):
                                return .builtin(value)
                            case let .custom(fileId):
                                var customFile: TelegramMediaFile?
                                if case let .custom(customFileId, file) = chosenUpdatedReaction, fileId == customFileId {
                                    customFile = file
                                }
                                return .custom(fileId: fileId, file: customFile)
                            case .stars:
                                return .stars
                            }
                        }
                        
                        if case let .builtin(value) = chosenUpdatedReaction, mappedUpdatedReactions.contains(where: { if case .builtin(value) = $0 { return true } else { return false } }) {
                            self.chatDisplayNode.companionHandle(.reaction(value))
                        }
                        let _ = updateMessageReactionsInteractively(account: self.context.account, messageIds: [message.id], reactions: mappedUpdatedReactions, isLarge: isLarge, storeAsRecentlyUsed: true).startStandalone()
                    }
                }

                self.forEachController({ controller in
                    if let controller = controller as? TooltipScreen {
                        controller.dismiss()
                    }
                    return true
                })
                self.window?.presentInGlobalOverlay(controller)
            })
        }
    }
}

final class ChatContextControllerContentSourceImpl: ContextControllerContentSource {
    let controller: ViewController
    weak var sourceNode: ASDisplayNode?
    weak var sourceView: UIView?
    let sourceRect: CGRect?
    
    let navigationController: NavigationController? = nil

    let passthroughTouches: Bool
    
    init(controller: ViewController, sourceNode: ASDisplayNode?, sourceRect: CGRect? = nil, passthroughTouches: Bool) {
        self.controller = controller
        self.sourceNode = sourceNode
        self.sourceRect = sourceRect
        self.passthroughTouches = passthroughTouches
    }
    
    init(controller: ViewController, sourceView: UIView?, sourceRect: CGRect? = nil, passthroughTouches: Bool) {
        self.controller = controller
        self.sourceView = sourceView
        self.sourceRect = sourceRect
        self.passthroughTouches = passthroughTouches
    }
    
    func transitionInfo() -> ContextControllerTakeControllerInfo? {
        let sourceView = self.sourceView
        let sourceNode = self.sourceNode
        let sourceRect = self.sourceRect
        return ContextControllerTakeControllerInfo(contentAreaInScreenSpace: CGRect(origin: CGPoint(), size: CGSize(width: 10.0, height: 10.0)), sourceNode: { [weak sourceNode] in
            if let sourceView = sourceView {
                return (sourceView, sourceRect ?? sourceView.bounds)
            } else if let sourceNode = sourceNode {
                return (sourceNode.view, sourceRect ?? sourceNode.bounds)
            } else {
                return nil
            }
        })
    }
    
    func animatedIn() {
    }
}

final class ChatControllerContextReferenceContentSource: ContextReferenceContentSource {
    let controller: ViewController
    let sourceView: UIView
    let insets: UIEdgeInsets
    let contentInsets: UIEdgeInsets
    let actionsOnTop: Bool
    
    init(controller: ViewController, sourceView: UIView, insets: UIEdgeInsets, contentInsets: UIEdgeInsets = UIEdgeInsets(), actionsOnTop: Bool = false) {
        self.controller = controller
        self.sourceView = sourceView
        self.insets = insets
        self.contentInsets = contentInsets
        self.actionsOnTop = actionsOnTop
    }
    
    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.sourceView, contentAreaInScreenSpace: mainWindowScreenBounds.inset(by: self.insets), insets: self.contentInsets, actionsPosition: self.actionsOnTop ? .top : .bottom)
    }
}
