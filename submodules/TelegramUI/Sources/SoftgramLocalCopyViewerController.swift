import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import MergeLists
import WallpaperBackgroundNode
import ChatControllerInteraction
import ChatPresentationInterfaceState
import ChatHistoryEntry
import ChatMessageItem
import ChatMessageItemImpl
import ChatMessageItemView
import ChatRecentActionsController
import GalleryUI
import ItemListUI
import PresentationDataUtils

// Softgram step H: read-only chat viewer of a chat's local copy. Real chat bubbles (`ChatMessageItemImpl`) in a plain
// `ListView` over the chat wallpaper, fed from `TelegramEngine.Messages.chatLocalCopyViewerWindow`. Modelled on
// `ChatRecentActionsController`: a stubbed `ChatControllerInteraction` in which nothing can send, edit, forward, react
// or delete. See docs/contracts/step-h-copy-viewer.md.

private struct SoftgramCopyViewerEntry: Comparable, Identifiable {
    let messages: [SoftgramChatLocalCopyViewerMessage]
    let presentationData: ChatPresentationData

    var stableId: UInt32 {
        return self.messages[0].message.stableId
    }

    static func ==(lhs: SoftgramCopyViewerEntry, rhs: SoftgramCopyViewerEntry) -> Bool {
        if lhs.presentationData !== rhs.presentationData {
            return false
        }
        if lhs.messages.count != rhs.messages.count {
            return false
        }
        for i in 0 ..< lhs.messages.count {
            if lhs.messages[i].copy != rhs.messages[i].copy || lhs.messages[i].isDeleted != rhs.messages[i].isDeleted {
                return false
            }
            if lhs.messages[i].message.media.count != rhs.messages[i].message.media.count {
                return false
            }
        }
        return true
    }

    static func <(lhs: SoftgramCopyViewerEntry, rhs: SoftgramCopyViewerEntry) -> Bool {
        let l = lhs.messages[0].message
        let r = rhs.messages[0].message
        if l.timestamp != r.timestamp {
            return l.timestamp < r.timestamp
        }
        if l.id.namespace != r.id.namespace {
            return l.id.namespace < r.id.namespace
        }
        return l.id.id < r.id.id
    }

    func item(context: AccountContext, peerId: EnginePeer.Id, controllerInteraction: ChatControllerInteraction) -> ListViewItem {
        let associatedData = ChatMessageItemAssociatedData(automaticDownloadPeerType: .channel, automaticDownloadPeerId: nil, automaticDownloadNetworkType: .cellular, isRecentActions: false, availableReactions: nil, availableMessageEffects: nil, savedMessageTags: nil, defaultReaction: nil, areStarReactionsEnabled: false, isPremium: false, accountPeer: nil)
        let content: ChatMessageItemContent
        if self.messages.count == 1 {
            content = .message(message: self.messages[0].message, read: true, selection: .none, attributes: ChatMessageEntryAttributes(), location: nil)
        } else {
            content = .group(messages: self.messages.map { ($0.message, true, ChatHistoryMessageSelection.none, ChatMessageEntryAttributes(), nil) })
        }
        return ChatMessageItemImpl(presentationData: self.presentationData, context: context, chatLocation: .peer(id: peerId), associatedData: associatedData, controllerInteraction: controllerInteraction, content: content)
    }
}

private final class SoftgramCopyViewerOpaqueState {
    let entryCount: Int
    let hasOlder: Bool

    init(entryCount: Int, hasOlder: Bool) {
        self.entryCount = entryCount
        self.hasOlder = hasOlder
    }
}

private let softgramCopyViewerPageSize = 100

private struct SoftgramCopyViewerHistoryEntry: ItemListNodeEntry {
    let index: Int32
    let isHeading: Bool
    let text: String

    var section: ItemListSectionId {
        return self.index
    }

    var stableId: Int32 {
        return self.index * 2 + (self.isHeading ? 0 : 1)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        if self.isHeading {
            return ItemListSectionHeaderItem(presentationData: presentationData, text: self.text, sectionId: self.section)
        }
        return ItemListMultilineTextItem(presentationData: presentationData, text: self.text, enabledEntityTypes: [], sectionId: self.section, style: .blocks)
    }
}

final class SoftgramLocalCopyViewerNode: ASDisplayNode {
    private let context: AccountContext
    private let peerId: EnginePeer.Id
    private let chatTitle: String
    private let openLiveChat: (() -> Void)?
    private let getNavigationController: () -> NavigationController?
    private let presentController: (ViewController, Any?) -> Void

    private var presentationData: PresentationData
    private var chatPresentationData: ChatPresentationData
    private let chatPresentationDataPromise = Promise<ChatPresentationData>()

    private let backgroundNode: WallpaperBackgroundNode
    private let listNode: ListViewImpl
    private let emptyNode: ChatRecentActionsEmptyNode
    private let barNode = ASDisplayNode()
    private let barSeparator = ASDisplayNode()
    private let barLabel = UILabel()
    private let barButton = UIButton(type: .system)

    private var controllerInteraction: ChatControllerInteraction?
    private let windowDisposable = MetaDisposable()
    private let navigationActionDisposable = MetaDisposable()
    private var limit = softgramCopyViewerPageSize
    private var requestedLimit = softgramCopyViewerPageSize
    private var entries: [SoftgramCopyViewerEntry] = []
    // Synthetic message id -> viewer message (original copy id, needed for the edit history of a message shown as deleted).
    private var viewerMessages: [EngineMessage.Id: SoftgramChatLocalCopyViewerMessage] = [:]
    private let editHistoryDisposable = MetaDisposable()
    private var hasOlder = false
    private var didReceiveFirstWindow = false
    private var enqueuedTransitions: [(deletions: [ListViewDeleteItem], insertions: [ListViewInsertItem], updates: [ListViewUpdateItem], options: ListViewDeleteAndInsertOptions, state: SoftgramCopyViewerOpaqueState)] = []
    private var containerLayout: (ContainerViewLayout, CGFloat)?

    init(context: AccountContext, peerId: EnginePeer.Id, title: String, openLiveChat: (() -> Void)?, presentationData: PresentationData, getNavigationController: @escaping () -> NavigationController?, presentController: @escaping (ViewController, Any?) -> Void) {
        self.context = context
        self.peerId = peerId
        self.chatTitle = title
        self.openLiveChat = openLiveChat
        self.presentationData = presentationData
        self.getNavigationController = getNavigationController
        self.presentController = presentController

        let automaticMediaDownloadSettings = context.sharedContext.currentAutomaticMediaDownloadSettings
        self.backgroundNode = createWallpaperBackgroundNode(context: context, forChatDisplay: true)
        self.backgroundNode.isUserInteractionEnabled = false
        self.listNode = ListViewImpl()
        self.listNode.transform = CATransform3DMakeRotation(CGFloat(Double.pi), 0.0, 0.0, 1.0)
        self.emptyNode = ChatRecentActionsEmptyNode(theme: presentationData.theme, chatWallpaper: presentationData.chatWallpaper, chatBubbleCorners: presentationData.chatBubbleCorners, hasIcon: false)
        self.emptyNode.alpha = 0.0
        self.chatPresentationData = ChatPresentationData(theme: ChatPresentationThemeData(theme: presentationData.theme, wallpaper: presentationData.chatWallpaper), fontSize: presentationData.chatFontSize, strings: presentationData.strings, dateTimeFormat: presentationData.dateTimeFormat, nameDisplayOrder: presentationData.nameDisplayOrder, disableAnimations: true, largeEmoji: presentationData.largeEmoji, chatBubbleCorners: presentationData.chatBubbleCorners)

        super.init()

        // Opaque base: while the controller slides (push, interactive pop) nothing underneath may show through before
        // the wallpaper has rendered.
        self.backgroundColor = presentationData.theme.list.plainBackgroundColor
        self.clipsToBounds = true

        self.chatPresentationDataPromise.set(.single(self.chatPresentationData))
        self.addSubnode(self.backgroundNode)
        self.addSubnode(self.listNode)
        self.addSubnode(self.emptyNode)
        self.addSubnode(self.barNode)
        self.barNode.addSubnode(self.barSeparator)
        self.barNode.view.addSubview(self.barLabel)
        self.barNode.view.addSubview(self.barButton)
        self.barLabel.text = "Read-only local copy of " + title
        self.barLabel.font = Font.regular(13.0)
        self.barLabel.textAlignment = .center
        self.barLabel.numberOfLines = 2
        self.barButton.setTitle("Open Chat", for: .normal)
        self.barButton.titleLabel?.font = Font.semibold(15.0)
        self.barButton.isHidden = openLiveChat == nil
        self.barButton.addTarget(self, action: #selector(self.openChatPressed), for: .touchUpInside)
        self.updateBarColors()
        self.emptyNode.setup(title: "No messages saved", text: "This local copy has no saved messages yet.")

        self.listNode.accessibilityPageScrolledString = { row, count in
            return presentationData.strings.VoiceOver_ScrollStatus(row, count).string
        }
        self.listNode.displayedItemRangeChanged = { [weak self] displayedRange, opaqueState in
            guard let self, let state = opaqueState as? SoftgramCopyViewerOpaqueState, state.hasOlder, let visible = displayedRange.visibleRange else {
                return
            }
            if visible.lastIndex >= state.entryCount - 8 {
                self.loadOlder()
            }
        }

        let controllerInteraction = ChatControllerInteraction(openMessage: { [weak self] message, _ in
            return self?.openMessage(message) ?? false
        }, openPeer: { _, _, _, _ in
        }, openPeerMention: { _, _ in
        }, openMessageContextMenu: { [weak self] message, _, _, _, _, _ in
            self?.openMessageMenu(message)
        }, openMessageReactionContextMenu: { _, _, _, _ in
        }, updateMessageReaction: { _, _, _, _ in
        }, activateMessagePinch: { _ in
        }, openMessageContextActions: { _, _, _, _ in
        }, navigateToMessage: { _, _, _ in
        }, navigateToMessageStandalone: { _ in
        }, navigateToThreadMessage: { _, _, _ in
        }, tapMessage: nil, clickThroughMessage: { _, _ in }, toggleMessagesSelection: { _, _ in }, sendCurrentMessage: { _, _ in }, sendMessage: { _, _ in }, sendSticker: { _, _, _, _, _, _, _, _, _ in return false }, sendEmoji: { _, _, _ in }, sendGif: { _, _, _, _, _ in return false }, sendBotContextResultAsGif: { _, _, _, _, _, _ in return false
        }, editGif: { _, _ in
        }, requestMessageActionCallback: { _, _, _, _, _ in
        }, requestMessageActionUrlAuth: { _, _ in }, activateSwitchInline: { _, _, _ in }, openUrl: { [weak self] url in
            self?.openUrl(url.url)
        }, openExternalInstantPage: { _ in
        }, shareCurrentLocation: { _ in }, shareAccountContact: { _ in }, sendBotCommand: { _, _ in }, openInstantPage: { _, _ in
        }, openWallpaper: { _ in
        }, openTheme: { _ in
        }, openHashtag: { _, _ in
        }, updateInputState: { _ in
        }, updateInputMode: { _ in
        }, updatePresentationState: { _ in
        }, openMessageShareMenu: { _ in
        }, presentController: { _, _ in
        }, presentControllerInCurrent: { _, _ in
        }, navigationController: { [weak self] in
            return self?.getNavigationController()
        }, chatControllerNode: { [weak self] in
            return self
        }, presentGlobalOverlayController: { _, _ in }, callPeer: { _, _ in }, openConferenceCall: { _ in
        }, longTap: { [weak self] action, params in
            if case let .url(url) = action { self?.openUrl(url) }
        }, todoItemLongTap: { _, _ in
        }, pollOptionLongTap: { _, _ in
        }, openCheckoutOrReceipt: { _, _ in
        }, openSearch: {
        }, setupReply: { _ in
        }, canSetupReply: { _ in
            return .none
        }, canSendMessages: {
            return false
        }, navigateToFirstDateMessage: { _, _ in
        }, requestRedeliveryOfFailedMessages: { _ in
        }, addContact: { _ in
        }, rateCall: { _, _, _ in
        }, requestSelectMessagePollOptions: { _, _ in
        }, requestAddMessagePollOption: { _, _, _, _, _ in
        }, requestOpenMessagePollResults: { _, _ in
        }, openAppStorePage: {
        }, displayMessageTooltip: { _, _, _, _, _ in
        }, seekToTimecode: { _, _, _ in
        }, scheduleCurrentMessage: { _ in
        }, sendScheduledMessagesNow: { _ in
        }, editScheduledMessagesTime: { _ in
        }, performTextSelectionAction: { _, _, _, _, _ in
        }, displayImportedMessageTooltip: { _ in
        }, displaySwipeToReplyHint: {
        }, dismissReplyMarkupMessage: { _ in
        }, openMessagePollResults: { _, _ in
        }, openPollCreation: { _, _ in
        }, openPollMedia: { _, _ in
        }, displayPollSolution: { _, _ in
        }, displayPsa: { _, _ in
        }, displayDiceTooltip: { _ in
        }, animateDiceSuccess: { _, _ in
        }, displayPremiumStickerTooltip: { _, _ in
        }, displayEmojiPackTooltip: { _, _ in
        }, openPeerContextMenu: { _, _, _, _, _ in
        }, openMessageReplies: { _, _, _ in
        }, openReplyThreadOriginalMessage: { _ in
        }, openMessageStats: { _ in
        }, editMessageMedia: { _, _ in  
        }, copyText: { _ in
        }, displayUndo: { _ in
        }, isAnimatingMessage: { _ in
            return false
        }, getMessageTransitionNode: {
            return nil
        }, updateChoosingSticker: { _ in
        }, commitEmojiInteraction: { _, _, _, _ in
        }, openLargeEmojiInfo: { _, _, _ in
        }, openJoinLink: { _ in
        }, openWebView: { _, _, _, _, _ in
        }, activateAdAction: { _, _, _, _ in
        }, adContextAction: { _, _, _ in
        }, removeAd: { _ in
        }, openRequestedPeerSelection: { _, _, _, _ in
        }, saveMediaToFiles: { _ in
        }, openNoAdsDemo: {  
        }, openAdsInfo: {
        }, displayGiveawayParticipationStatus: { _ in
        }, openPremiumStatusInfo: { _, _, _, _ in
        }, openRecommendedChannelContextMenu: { _, _, _ in
        }, openGroupBoostInfo: { _, _ in
        }, openStickerEditor: {
        }, openAgeRestrictedMessageMedia: { _, _ in
        }, playMessageEffect: { _ in
        }, editMessageFactCheck: { _ in
        }, sendGift: { _ in
        }, openUniqueGift: { _ in
        }, openMessageFeeException: {
        }, requestMessageUpdate: { _, _, _ in   
        }, cancelInteractiveKeyboardGestures: {
        }, dismissTextInput: {
        }, scrollToMessageId: { _, _ in
        }, scrollToMessageIdWithAnchor: { _, _ in
        }, navigateToStory: { _, _ in
        }, attemptedNavigationToPrivateQuote: { _ in
        }, forceUpdateWarpContents: {
        }, playShakeAnimation: {
        }, displayQuickShare: { _, _ ,_ in
        }, updateChatLocationThread: { _, _ in
        }, requestToggleTodoMessageItem: { _, _, _ in
        }, displayTodoToggleUnavailable: { _ in
        }, openStarsPurchase: { _ in
        }, openRankInfo: { _, _, _ in
        }, openSetPeerAvatar: {
        }, displayPollRestrictedToast: { _ in
        }, automaticMediaDownloadSettings: automaticMediaDownloadSettings,
        pollActionState: ChatInterfacePollActionState(), stickerSettings: ChatInterfaceStickerSettings(), presentationContext: ChatPresentationContext(context: context, backgroundNode: backgroundNode))

        controllerInteraction.canPlayMedia = true
        self.controllerInteraction = controllerInteraction
        self.subscribe()
    }

    deinit {
        self.windowDisposable.dispose()
        self.navigationActionDisposable.dispose()
        self.editHistoryDisposable.dispose()
    }

    private func subscribe() {
        let limit = self.limit
        self.windowDisposable.set((combineLatest(queue: .mainQueue(),
            self.context.engine.messages.chatLocalCopyViewerWindow(peerId: self.peerId, limit: limit),
            self.chatPresentationDataPromise.get()
        ) |> deliverOnMainQueue).startStrict(next: { [weak self] window, chatPresentationData in
            self?.apply(window: window, chatPresentationData: chatPresentationData)
        }))
    }

    private func loadOlder() {
        if self.requestedLimit > self.limit || !self.hasOlder {
            return
        }
        self.requestedLimit = self.limit + softgramCopyViewerPageSize
        // Let the current list update finish before the window is widened.
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            self.limit = self.requestedLimit
            self.subscribe()
        }
    }

    private func makeEntries(_ messages: [SoftgramChatLocalCopyViewerMessage], chatPresentationData: ChatPresentationData) -> [SoftgramCopyViewerEntry] {
        var result: [SoftgramCopyViewerEntry] = []
        var group: [SoftgramChatLocalCopyViewerMessage] = []
        var groupKey: Int64?
        func flush() {
            if !group.isEmpty {
                result.append(SoftgramCopyViewerEntry(messages: group, presentationData: chatPresentationData))
            }
            group = []
            groupKey = nil
        }
        for item in messages {
            if let key = item.message.groupingKey, !item.isDeleted {
                if groupKey != key || group.count >= 10 {
                    flush()
                    groupKey = key
                }
                group.append(item)
            } else {
                flush()
                group = [item]
                flush()
            }
        }
        flush()
        // `ListViewImpl` here is the pi-rotated chat list (as in `ChatRecentActionsController`): index 0 is the BOTTOM row, and
        // `mergeListsStableWithUpdatesReversed` expects entries in descending order. Newest first => newest at the bottom.
        return result.reversed()
    }

    private func apply(window: SoftgramChatLocalCopyViewerWindow, chatPresentationData: ChatPresentationData) {
        guard let controllerInteraction = self.controllerInteraction else {
            return
        }
        let previous = self.entries
        let current = self.makeEntries(window.messages, chatPresentationData: chatPresentationData)
        self.entries = current
        var byId: [EngineMessage.Id: SoftgramChatLocalCopyViewerMessage] = [:]
        for item in window.messages {
            byId[item.message.id] = item
        }
        self.viewerMessages = byId
        self.hasOlder = window.hasOlder
        let (deleteIndices, indicesAndItems, updateIndices) = mergeListsStableWithUpdatesReversed(leftList: previous, rightList: current)
        let context = self.context
        let peerId = self.peerId
        let deletions = deleteIndices.map { ListViewDeleteItem(index: $0, directionHint: nil) }
        let insertions = indicesAndItems.map { ListViewInsertItem(index: $0.0, previousIndex: $0.2, item: $0.1.item(context: context, peerId: peerId, controllerInteraction: controllerInteraction), directionHint: nil) }
        let updates = updateIndices.map { ListViewUpdateItem(index: $0.0, previousIndex: $0.2, item: $0.1.item(context: context, peerId: peerId, controllerInteraction: controllerInteraction), directionHint: nil) }
        var options: ListViewDeleteAndInsertOptions = []
        if !self.didReceiveFirstWindow {
            options = [.LowLatency, .Synchronous]
        }
        self.didReceiveFirstWindow = true
        let isEmpty = window.totalCount == 0
        self.enqueuedTransitions.append((deletions, insertions, updates, options, SoftgramCopyViewerOpaqueState(entryCount: current.count, hasOlder: window.hasOlder)))
        self.emptyNode.alpha = isEmpty ? 1.0 : 0.0
        self.listNode.isHidden = isEmpty
        if self.containerLayout != nil {
            self.dequeueTransitions()
        }
    }

    private func dequeueTransitions() {
        while !self.enqueuedTransitions.isEmpty {
            let transition = self.enqueuedTransitions.removeFirst()
            self.listNode.transaction(deleteIndices: transition.deletions, insertIndicesAndItems: transition.insertions, updateIndicesAndItems: transition.updates, options: transition.options, updateSizeAndInsets: nil, updateOpaqueState: transition.state, completion: { _ in })
        }
    }

    func updatePresentationData(_ presentationData: PresentationData) {
        self.presentationData = presentationData
        self.chatPresentationData = ChatPresentationData(theme: ChatPresentationThemeData(theme: presentationData.theme, wallpaper: presentationData.chatWallpaper), fontSize: presentationData.chatFontSize, strings: presentationData.strings, dateTimeFormat: presentationData.dateTimeFormat, nameDisplayOrder: presentationData.nameDisplayOrder, disableAnimations: true, largeEmoji: presentationData.largeEmoji, chatBubbleCorners: presentationData.chatBubbleCorners)
        self.chatPresentationDataPromise.set(.single(self.chatPresentationData))
        self.backgroundNode.update(wallpaper: presentationData.chatWallpaper, animated: false)
        self.backgroundNode.updateBubbleTheme(bubbleTheme: presentationData.theme, bubbleCorners: presentationData.chatBubbleCorners)
        self.backgroundColor = presentationData.theme.list.plainBackgroundColor
        self.updateBarColors()
    }

    private func updateBarColors() {
        let theme = self.presentationData.theme
        self.barNode.backgroundColor = theme.rootController.navigationBar.opaqueBackgroundColor
        self.barSeparator.backgroundColor = theme.rootController.navigationBar.separatorColor
        self.barLabel.textColor = theme.rootController.navigationBar.secondaryTextColor
        self.barButton.setTitleColor(theme.rootController.navigationBar.accentTextColor, for: .normal)
    }

    @objc private func openChatPressed() {
        self.openLiveChat?()
    }

    func containerLayoutUpdated(_ layout: ContainerViewLayout, navigationBarHeight: CGFloat, transition: ContainedViewLayoutTransition) {
        let isFirstLayout = self.containerLayout == nil
        self.containerLayout = (layout, navigationBarHeight)

        transition.updateFrame(node: self.backgroundNode, frame: CGRect(origin: CGPoint(), size: layout.size))
        self.backgroundNode.updateLayout(size: layout.size, displayMode: .aspectFill, transition: transition)

        let barContentHeight: CGFloat = 44.0
        let barHeight = barContentHeight + layout.intrinsicInsets.bottom
        transition.updateFrame(node: self.barNode, frame: CGRect(origin: CGPoint(x: 0.0, y: layout.size.height - barHeight), size: CGSize(width: layout.size.width, height: barHeight)))
        self.barSeparator.frame = CGRect(origin: CGPoint(), size: CGSize(width: layout.size.width, height: UIScreenPixel))
        let buttonWidth: CGFloat = self.openLiveChat == nil ? 0.0 : 90.0
        self.barButton.frame = CGRect(origin: CGPoint(x: layout.size.width - layout.safeInsets.right - buttonWidth - 8.0, y: 0.0), size: CGSize(width: buttonWidth, height: barContentHeight))
        let labelInset = max(layout.safeInsets.left, 0.0) + 12.0
        self.barLabel.frame = CGRect(origin: CGPoint(x: labelInset, y: 0.0), size: CGSize(width: max(0.0, layout.size.width - labelInset - buttonWidth - layout.safeInsets.right - 12.0), height: barContentHeight))

        transition.updateBounds(node: self.listNode, bounds: CGRect(origin: CGPoint(), size: layout.size))
        transition.updatePosition(node: self.listNode, position: CGRect(origin: CGPoint(), size: layout.size).center)

        let emptyFrame = CGRect(origin: CGPoint(x: 0.0, y: navigationBarHeight), size: CGSize(width: layout.size.width, height: layout.size.height - navigationBarHeight - barHeight))
        transition.updateFrame(node: self.emptyNode, frame: emptyFrame)
        self.emptyNode.update(rect: emptyFrame, within: layout.size)
        self.emptyNode.updateLayout(presentationData: self.chatPresentationData, backgroundNode: self.backgroundNode, size: emptyFrame.size, transition: transition)

        let listInsets = UIEdgeInsets(top: barHeight + 4.0, left: layout.safeInsets.right, bottom: navigationBarHeight, right: layout.safeInsets.left)
        let (duration, curve) = listViewAnimationDurationAndCurve(transition: transition)
        let updateSizeAndInsets = ListViewUpdateSizeAndInsets(size: layout.size, insets: listInsets, duration: duration, curve: curve)
        self.listNode.transaction(deleteIndices: [], insertIndicesAndItems: [], updateIndicesAndItems: [], options: [.Synchronous, .LowLatency], scrollToItem: nil, additionalScrollDistance: 0.0, updateSizeAndInsets: updateSizeAndInsets, stationaryItemRange: nil, updateOpaqueState: nil, completion: { _ in })

        if isFirstLayout {
            self.dequeueTransitions()
        }
    }

    private func openMessageMenu(_ message: EngineRawMessage) {
        guard message.editedTime != nil else {
            return
        }
        let presentationData = self.presentationData
        let sheet = ActionSheetController(presentationData: presentationData)
        sheet.setItemGroups([
            ActionSheetItemGroup(items: [
                ActionSheetButtonItem(title: "Edit History", color: .accent, action: { [weak self, weak sheet] in
                    sheet?.dismissAnimated()
                    self?.openEditHistory(message)
                })
            ]),
            ActionSheetItemGroup(items: [
                ActionSheetButtonItem(title: presentationData.strings.Common_Cancel, color: .accent, font: .bold, action: { [weak sheet] in
                    sheet?.dismissAnimated()
                })
            ])
        ])
        self.presentController(sheet, nil)
    }

    private func openEditHistory(_ message: EngineRawMessage) {
        guard let navigationController = self.getNavigationController() else {
            return
        }
        // A message shown as deleted has the archive namespace; the revisions are keyed by the original copy id.
        let originalId = self.viewerMessages[message.id]?.copy.id ?? message.id
        let context = self.context
        let currentText = message.text
        let currentDate = message.editedTime ?? message.timestamp
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        // Softgram: `chatLocalCopyMessageRevisions` is added by the revisions agent (State/SoftgramChatLocalCopyRevisions.swift):
        // saved earlier versions, newest first, as (date, text, entities).
        let revisions = context.engine.messages.chatLocalCopyMessageRevisions(peerId: originalId.peerId, namespace: originalId.namespace, id: originalId.id)
        let state = combineLatest(queue: .mainQueue(), context.sharedContext.presentationData, revisions)
        |> map { presentationData, saved -> (ItemListControllerState, (ItemListNodeState, Any)) in
            let saved: [SoftgramChatLocalCopyRevision] = saved
            var versions: [(String, Int32)] = [(currentText, currentDate)]
            for revision in saved {
                let date = revision.date
                if versions.count == 1, revision.text == currentText, date == currentDate {
                    continue
                }
                versions.append((revision.text, date))
            }
            var entries: [SoftgramCopyViewerHistoryEntry] = []
            for (index, version) in versions.enumerated() {
                let time = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(version.1)))
                entries.append(SoftgramCopyViewerHistoryEntry(index: Int32(index), isHeading: true, text: index == 0 ? "Current \u{00B7} \(time)" : time))
                entries.append(SoftgramCopyViewerHistoryEntry(index: Int32(index), isHeading: false, text: version.0.isEmpty ? "Empty text" : version.0))
            }
            let itemPresentationData = ItemListPresentationData(presentationData)
            let controllerState = ItemListControllerState(presentationData: itemPresentationData, title: .text("Edit History"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
            let list = ItemListNodeState(presentationData: itemPresentationData, entries: entries, style: .blocks, animateChanges: false)
            return (controllerState, (list, ()))
        }
        let controller = ItemListController(context: context, state: state)
        navigationController.pushViewController(controller)
    }

    private func openUrl(_ url: String) {
        self.navigationActionDisposable.set((self.context.sharedContext.resolveUrl(context: self.context, peerId: nil, url: url, skipUrlAuth: true)
        |> deliverOnMainQueue).startStrict(next: { [weak self] result in
            guard let self, case let .externalUrl(url) = result, let navigationController = self.getNavigationController() else {
                return
            }
            self.context.sharedContext.openExternalUrl(context: self.context, urlContext: .generic, url: url, forceExternal: false, presentationData: self.presentationData, navigationController: navigationController, dismissInput: {})
        }))
    }

    private func openMessage(_ message: EngineRawMessage) -> Bool {
        guard let navigationController = self.getNavigationController() else {
            return false
        }
        let context = self.context
        let gallerySource = GalleryControllerItemSource.standaloneMessage(message, nil)
        return context.sharedContext.openChatMessage(OpenChatMessageParams(context: context, chatLocation: nil, chatFilterTag: nil, chatLocationContextHolder: nil, message: message, standalone: true, reverseMessageGalleryOrder: false, navigationController: navigationController, dismissInput: {
        }, present: { [weak self] c, a, _ in
            self?.presentController(c, a)
        }, transitionNode: { [weak self] messageId, media, adjustRect in
            var selectedNode: (ASDisplayNode, CGRect, () -> (UIView?, UIView?))?
            if let self {
                self.listNode.forEachItemNode { itemNode in
                    if let itemNode = itemNode as? ChatMessageItemView {
                        if let result = itemNode.transitionNode(id: messageId, media: media, adjustRect: adjustRect) {
                            selectedNode = result
                        }
                    }
                }
            }
            return selectedNode
        }, addToTransitionSurface: { [weak self] view in
            if let self {
                self.listNode.view.superview?.insertSubview(view, aboveSubview: self.listNode.view)
            }
        }, openUrl: { [weak self] url in
            self?.openUrl(url)
        }, openPeer: { _, _ in
        }, callPeer: { _, _ in
        }, openConferenceCall: { _ in
        }, enqueueMessage: { _ in
        }, sendSticker: nil, sendEmoji: nil, setupTemporaryHiddenMedia: { _, _, _ in }, chatAvatarHiddenMedia: { _, _ in }, gallerySource: gallerySource))
    }
}

public final class SoftgramLocalCopyViewerController: ViewController {
    private let context: AccountContext
    private let peerId: EnginePeer.Id
    private let chatTitle: String
    private let openLiveChat: (() -> Void)?
    private var presentationData: PresentationData
    private var presentationDataDisposable: Disposable?

    private var controllerNode: SoftgramLocalCopyViewerNode {
        return self.displayNode as! SoftgramLocalCopyViewerNode
    }

    public init(context: AccountContext, peerId: EnginePeer.Id, title: String, openLiveChat: (() -> Void)?) {
        self.context = context
        self.peerId = peerId
        self.chatTitle = title
        self.openLiveChat = openLiveChat
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }

        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationData: self.presentationData, hideBackground: false, hideBadge: false, glassStyle: .default))

        self.title = title
        self.statusBar.statusBarStyle = self.presentationData.theme.rootController.statusBarStyle.style
        self.navigationItem.backBarButtonItem = UIBarButtonItem(title: self.presentationData.strings.Common_Back, style: .plain, target: nil, action: nil)

        self.presentationDataDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).startStrict(next: { [weak self] presentationData in
            guard let self else {
                return
            }
            self.presentationData = presentationData
            self.statusBar.statusBarStyle = presentationData.theme.rootController.statusBarStyle.style
            self.navigationBar?.updatePresentationData(NavigationBarPresentationData(presentationData: presentationData, hideBackground: false, hideBadge: false, glassStyle: .default), transition: .immediate)
            if self.isNodeLoaded {
                self.controllerNode.updatePresentationData(presentationData)
            }
        })
    }

    required public init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.presentationDataDisposable?.dispose()
    }

    override public func loadDisplayNode() {
        self.displayNode = SoftgramLocalCopyViewerNode(context: self.context, peerId: self.peerId, title: self.chatTitle, openLiveChat: self.openLiveChat, presentationData: self.presentationData, getNavigationController: { [weak self] in
            return self?.navigationController as? NavigationController
        }, presentController: { [weak self] c, a in
            self?.present(c, in: .window(.root), with: a)
        })
        self.displayNodeDidLoad()
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.controllerNode.containerLayoutUpdated(layout, navigationBarHeight: self.navigationLayout(layout: layout).navigationFrame.maxY, transition: transition)
    }
}
