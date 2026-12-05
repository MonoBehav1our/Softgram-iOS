import UIKit
import AccountContext
import Display
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData

public let softgramSettingsTitle = "Softgram settings"

private struct SoftgramSettingsEntry: ItemListNodeEntry {
    enum Kind: Int32 {
        case appearanceHeader
        case hideAllAds
        case hideAllChatsTab
        case secondsInMessages
        case hideMessageBubbleTails
        case disableChatListSwipeOptions
        case profileHeader
        case showProfileId
        case showDataCenter
        case showRegistrationDate
        case showChatCreationDate
        case actionsHeader
        case doubleTapToEdit
        case callConfirmation
        case startWithRearCamera
        case ghostHeader
        case ghostMode
        case hideMessageReads
        case hideStoryViews
        case hideOnlineStatus
        case hideTyping

        case automaticOffline
        case readOnActions
        case delayedSend
        case promptBeforeStories

        var ghostModeOption: SoftgramSettings.GhostModeOptions {
            switch self {
            case .ghostMode: return .enabled
            case .hideMessageReads: return .messageReads
            case .hideStoryViews: return .storyViews
            case .hideOnlineStatus: return .onlineStatus
            case .hideTyping: return .typing
            case .automaticOffline: return .automaticOffline
            case .readOnActions: return .readOnActions
            case .delayedSend: return .delayedSend
            case .promptBeforeStories: return .promptBeforeStories
            default: return []
            }
        }

        var feature: SoftgramSettings.Feature? {
            switch self {
            case .showProfileId: return .showProfileId
            case .showDataCenter: return .showDataCenter
            case .showRegistrationDate: return .showRegistrationDate
            case .showChatCreationDate: return .showChatCreationDate
            case .callConfirmation: return .callConfirmation
            case .startWithRearCamera: return .startWithRearCamera
            case .secondsInMessages: return .secondsInMessages
            case .hideMessageBubbleTails: return .hideMessageBubbleTails
            case .doubleTapToEdit: return .doubleTapToEdit
            case .disableChatListSwipeOptions: return .disableChatListSwipeOptions
            default: return nil
            }
        }

        static let sections: [[Self]] = [
            [.appearanceHeader, .hideAllAds, .hideAllChatsTab, .secondsInMessages, .hideMessageBubbleTails, .disableChatListSwipeOptions],
            [.profileHeader, .showProfileId, .showDataCenter, .showRegistrationDate, .showChatCreationDate],
            [.actionsHeader, .doubleTapToEdit, .callConfirmation, .startWithRearCamera],
            [.ghostHeader, .ghostMode, .hideMessageReads, .hideStoryViews, .hideOnlineStatus, .hideTyping,
             .automaticOffline, .readOnActions, .delayedSend, .promptBeforeStories]
        ]

    }

    let kind: Kind
    let enabled: Bool
    var locked = false

    let section: ItemListSectionId

    var stableId: Int32 {
        return self.kind.rawValue
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let title: String
        let icon: UIImage?
        let detail: String?
        switch self.kind {
        case .appearanceHeader, .profileHeader, .actionsHeader, .ghostHeader:
            let title = ["Chat Appearance", "Profile Information", "Chat Actions & Camera", "Ghost Mode"][Int(self.section)]
            return ItemListSectionHeaderItem(presentationData: presentationData, text: title, sectionId: self.section)
        case .hideAllAds:
            (title, icon, detail) = ("Hide all ads", SoftgramSettingsIcons.hideAds, nil)
        case .hideAllChatsTab:
            (title, icon, detail) = ("Hide All Chats tab", SoftgramSettingsIcons.hideAllChats, "Hides All Chats when you have another folder.")
        case .secondsInMessages:
            (title, icon, detail) = ("Seconds in Messages", SoftgramSettingsIcons.messageSeconds, nil)
        case .hideMessageBubbleTails:
            (title, icon, detail) = ("Hide Message Bubble Tails", PresentationResourcesSettings.messages, nil)
        case .disableChatListSwipeOptions:
            (title, icon, detail) = ("Disable Chat List Swipe Options", SoftgramSettingsIcons.chatSwipe, nil)
        case .showProfileId:
            (title, icon, detail) = ("Show Profile ID", SoftgramSettingsIcons.profileId, nil)
        case .showDataCenter:
            (title, icon, detail) = ("Show Data Center", SoftgramSettingsIcons.dataCenter, nil)
        case .showRegistrationDate:
            (title, icon, detail) = ("Show Registration Date", SoftgramSettingsIcons.registrationDate, nil)
        case .showChatCreationDate:
            (title, icon, detail) = ("Show Chat Creation Date", SoftgramSettingsIcons.chatCreationDate, nil)
        case .doubleTapToEdit:
            (title, icon, detail) = ("Double Tap to Edit", SoftgramSettingsIcons.doubleTapEdit, nil)
        case .callConfirmation:
            (title, icon, detail) = ("Call Confirmation", SoftgramSettingsIcons.callConfirmation, nil)
        case .startWithRearCamera:
            (title, icon, detail) = ("Start with Rear Camera", SoftgramSettingsIcons.rearCamera, nil)
        case .ghostMode:
            (title, icon, detail) = ("Ghost Mode", SoftgramSettingsIcons.ghostMode, "Touch and hold a switch to lock or unlock it.")
        case .hideMessageReads:
            (title, icon, detail) = ("Hide Message Read Receipts", SoftgramSettingsIcons.readReceipts, nil)
        case .hideStoryViews:
            (title, icon, detail) = ("Hide Story Views", SoftgramSettingsIcons.storyViews, nil)
        case .hideOnlineStatus:
            (title, icon, detail) = ("Do Not Send Online Status", SoftgramSettingsIcons.onlineStatus, nil)
        case .hideTyping:
            (title, icon, detail) = ("Hide Typing Indicator", SoftgramSettingsIcons.typingIndicator, nil)
        case .automaticOffline:
            (title, icon, detail) = ("Go Offline Automatically", SoftgramSettingsIcons.automaticOffline, nil)
        case .readOnActions:
            (title, icon, detail) = ("Mark as Read on Send or Reaction", SoftgramSettingsIcons.readOnActions, nil)
        case .delayedSend:
            let seconds = SoftgramSettings.ghostModeSendDelaySeconds
            (title, icon, detail) = ("Send \(seconds) Seconds Later", SoftgramSettingsIcons.delayedSend, "Telegram schedules text and files \(seconds) seconds later.")
        case .promptBeforeStories:
            (title, icon, detail) = ("Ask Before Opening Stories", SoftgramSettingsIcons.promptBeforeStories, "Offers temporary Ghost Mode for stories.")
        }

        let update: (Bool) -> Void
        switch self.kind {
        case .hideAllAds:
            update = SoftgramSettings.setHideAllAds
        case .hideAllChatsTab:
            update = SoftgramSettings.setHideAllChatsTab
        default:
            if let feature = self.kind.feature {
                update = { SoftgramSettings.setFeatureEnabled(feature, enabled: $0) }
            } else {
                update = { SoftgramSettings.setGhostModeOption(self.kind.ghostModeOption, enabled: $0) }
            }
        }
        return ItemListSwitchItem(
            presentationData: presentationData,
            systemStyle: .glass,
            icon: icon,
            title: title,
            text: detail,
            value: self.enabled,
            displayLocked: self.locked,
            maximumNumberOfLines: 2,
            textTrailingInset: 96.0,
            sectionId: self.section,
            style: .blocks,
            updated: update,
            longPressAction: self.kind.ghostModeOption.isEmpty ? nil : {
                SoftgramSettings.toggleGhostModeLock(self.kind.ghostModeOption)
            }
        )
    }
}

public func softgramSettingsController(context: AccountContext) -> ViewController {
    let state = combineLatest(
        context.sharedContext.presentationData,
        SoftgramSettings.hideAllAds,
        SoftgramSettings.hideAllChatsTab,
        SoftgramSettings.ghostMode,
        SoftgramSettings.ghostModeLocks,
        SoftgramSettings.enabledFeatures
    )
    |> deliverOnMainQueue
    |> map { presentationData, hideAllAds, hidesAllChatsTab, ghostMode, ghostModeLocks, features -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let itemPresentationData = ItemListPresentationData(presentationData)
        let controllerState = ItemListControllerState(
            presentationData: itemPresentationData,
            title: .text(softgramSettingsTitle),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: itemPresentationData,
            entries: SoftgramSettingsEntry.Kind.sections.enumerated().flatMap { section, kinds in
                kinds.map { kind in
                    let enabled: Bool
                    switch kind {
                    case .hideAllAds: enabled = hideAllAds
                    case .hideAllChatsTab: enabled = hidesAllChatsTab
                    default:
                        if let feature = kind.feature {
                            enabled = features.contains(feature)
                        } else {
                            enabled = !kind.ghostModeOption.isEmpty && ghostMode.contains(kind.ghostModeOption)
                        }
                    }
                    return SoftgramSettingsEntry(
                        kind: kind,
                        enabled: enabled,
                        locked: !kind.ghostModeOption.isEmpty && ghostModeLocks.contains(kind.ghostModeOption),
                        section: Int32(section)
                    )
                }
            },
            style: .blocks,
            animateChanges: false
        )
        return (controllerState, (listState, ()))
    }
    return ItemListController(context: context, state: state)
}
