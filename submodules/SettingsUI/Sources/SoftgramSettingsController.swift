import UIKit
import AccountContext
import Display
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData

public let softgramSettingsTitle = "Softgram settings"

private struct SoftgramSettingsArguments {
    let openStorageSettings: () -> Void
    let openGhostSettings: () -> Void
}

private enum SoftgramSettingsScreen {
    case main
    case ghostMode
}

private struct SoftgramSettingsEntry: ItemListNodeEntry {
    enum Kind: Int32 {
        // The raw values define the on-screen order.
        case openShadowStorageSettings
        case openGhostSettings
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
        case tabsHeader
        case hideShadowStorageTab
        case hideContactsTab
        case hideCallsTab
        // Ghost Mode submenu.
        case ghostHeader
        case ghostMode
        case ghostReadsHeader
        case hideMessageReads
        case readOnActions
        case ghostSendingHeader
        case delayedSend
        case ghostPresenceHeader
        case automaticOffline
        case hideOnlineStatus
        case hideTyping
        case ghostStoriesHeader
        case hideStoryViews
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

        static func sections(for screen: SoftgramSettingsScreen) -> [[Self]] {
            switch screen {
            case .main:
                return [
                    [.openShadowStorageSettings],
                    [.openGhostSettings],
                    [.appearanceHeader, .hideAllAds, .hideAllChatsTab, .secondsInMessages, .hideMessageBubbleTails, .disableChatListSwipeOptions],
                    [.profileHeader, .showProfileId, .showDataCenter, .showRegistrationDate, .showChatCreationDate],
                    [.actionsHeader, .doubleTapToEdit, .callConfirmation, .startWithRearCamera],
                    [.tabsHeader, .hideShadowStorageTab, .hideContactsTab, .hideCallsTab]
                ]
            case .ghostMode:
                return [
                    [.ghostHeader, .ghostMode],
                    [.ghostReadsHeader, .hideMessageReads, .readOnActions],
                    [.ghostSendingHeader, .delayedSend],
                    [.ghostPresenceHeader, .automaticOffline, .hideOnlineStatus, .hideTyping],
                    [.ghostStoriesHeader, .hideStoryViews, .promptBeforeStories]
                ]
            }
        }
    }

    let kind: Kind
    let enabled: Bool
    var locked = false
    var unavailableReason: String?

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
        case .appearanceHeader, .profileHeader, .actionsHeader, .ghostHeader, .ghostReadsHeader, .ghostSendingHeader, .ghostPresenceHeader, .ghostStoriesHeader, .tabsHeader:
            let title: String
            switch self.kind {
            case .appearanceHeader: title = "Chat Appearance"
            case .profileHeader: title = "Profile Information"
            case .actionsHeader: title = "Chat Actions & Camera"
            case .ghostHeader: title = "Ghost Mode"
            case .ghostReadsHeader: title = "Reading"
            case .ghostSendingHeader: title = "Sending"
            case .ghostPresenceHeader: title = "Presence"
            case .ghostStoriesHeader: title = "Stories"
            case .tabsHeader: title = "Tabs"
            default: preconditionFailure()
            }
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
            (title, icon, detail) = ("Ghost Mode", SoftgramSettingsIcons.ghostMode, "Master switch: the options below only apply while it is on. Touch and hold any switch to lock or unlock it.")
        case .hideMessageReads:
            (title, icon, detail) = ("Hide Message Read Receipts", SoftgramSettingsIcons.readReceipts, "So that people do not see that you have read their messages when you open a chat.")
        case .hideStoryViews:
            (title, icon, detail) = ("Hide Story Views", SoftgramSettingsIcons.storyViews, "Watching a story does not mark it as seen, so its author does not find you in the list of viewers.")
        case .hideOnlineStatus:
            (title, icon, detail) = ("Do Not Send Online Status", SoftgramSettingsIcons.onlineStatus, "The app does not tell Telegram that you are online while it is open, so contacts do not see you as online.")
        case .hideTyping:
            (title, icon, detail) = ("Hide Typing Indicator", SoftgramSettingsIcons.typingIndicator, "The other person does not see \"typing\" or similar activity while you are writing to them.")
        case .automaticOffline:
            (title, icon, detail) = ("Go Offline Automatically", SoftgramSettingsIcons.automaticOffline, "After you send a message, a scheduled message is delivered, or you read a chat, the app takes your account offline again, so you do not stay shown as online.")
        case .readOnActions:
            (title, icon, detail) = ("Mark as Read on Send or Reaction", SoftgramSettingsIcons.readOnActions, "Messages stay unread while you only look at them. The chat is marked as read when you send a message or react, which is when the other person would expect to see that you read it.")
        case .delayedSend:
            let seconds = SoftgramSettings.ghostModeSendDelaySeconds
            (title, icon, detail) = ("Send \(seconds) Seconds Later", SoftgramSettingsIcons.delayedSend, "Sending a message normally makes Telegram record the send time as your last seen time. Text and files are scheduled \(seconds) seconds ahead instead of being sent right away, which aims to keep your last seen time from jumping to the moment you pressed send. Telegram controls last seen, so this may not always prevent it. While this is on, Mark as Read on Send or Reaction is unavailable.")
        case .promptBeforeStories:
            (title, icon, detail) = ("Ask Before Opening Stories", SoftgramSettingsIcons.promptBeforeStories, "When Hide Story Views is off, asks before a story opens and offers to hide your view of that story only.")
        case .hideShadowStorageTab:
            (title, icon, detail) = ("Hide Shadow Storage tab", nil, nil)
        case .hideContactsTab:
            (title, icon, detail) = ("Hide Contacts tab", nil, nil)
        case .hideCallsTab:
            (title, icon, detail) = ("Hide Calls tab", nil, nil)
        case .openShadowStorageSettings:
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "Shadow Storage Settings", label: "", sectionId: self.section, style: .blocks, action: {
                (arguments as? SoftgramSettingsArguments)?.openStorageSettings()
            })
        case .openGhostSettings:
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "Ghost Mode Settings", label: "", sectionId: self.section, style: .blocks, action: {
                (arguments as? SoftgramSettingsArguments)?.openGhostSettings()
            })
        }

        let update: (Bool) -> Void
        switch self.kind {
        case .hideAllAds:
            update = SoftgramSettings.setHideAllAds
        case .hideAllChatsTab:
            update = SoftgramSettings.setHideAllChatsTab
        case .hideShadowStorageTab:
            update = SoftgramSettings.setHidesShadowStorageTab
        case .hideContactsTab:
            update = SoftgramSettings.setHidesContactsTab
        case .hideCallsTab:
            update = SoftgramSettings.setHidesCallsTab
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
            text: self.unavailableReason ?? detail,
            value: self.kind == .hideOnlineStatus && self.unavailableReason != nil ? true : (self.unavailableReason == nil && self.enabled),
            enabled: self.unavailableReason == nil,
            displayLocked: self.locked,
            maximumNumberOfLines: 2,
            textTrailingInset: 96.0,
            sectionId: self.section,
            style: .blocks,
            updated: update,
            longPressAction: self.kind.ghostModeOption.isEmpty || self.unavailableReason != nil ? nil : {
                SoftgramSettings.toggleGhostModeLock(self.kind.ghostModeOption)
            }
        )
    }
}

public func softgramSettingsController(context: AccountContext) -> ViewController {
    return softgramSettingsController(context: context, screen: .main)
}

private func softgramGhostModeSettingsController(context: AccountContext) -> ViewController {
    return softgramSettingsController(context: context, screen: .ghostMode)
}

private func softgramSettingsController(context: AccountContext, screen: SoftgramSettingsScreen) -> ViewController {
    var pushStorage: (() -> Void)?
    var pushGhostSettings: (() -> Void)?
    let state = combineLatest(
        context.sharedContext.presentationData,
        SoftgramSettings.hideAllAds,
        SoftgramSettings.hideAllChatsTab,
        SoftgramSettings.ghostMode,
        SoftgramSettings.ghostModeLocks,
        SoftgramSettings.enabledFeatures,
        SoftgramSettings.tabVisibility
    )
    |> deliverOnMainQueue
    |> map { presentationData, hideAllAds, hidesAllChatsTab, ghostMode, ghostModeLocks, features, tabVisibility -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let itemPresentationData = ItemListPresentationData(presentationData)
        let controllerState = ItemListControllerState(
            presentationData: itemPresentationData,
            title: .text(screen == .ghostMode ? "Ghost Mode" : softgramSettingsTitle),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: itemPresentationData,
            entries: SoftgramSettingsEntry.Kind.sections(for: screen).enumerated().flatMap { section, kinds in
                kinds.map { kind in
                    let enabled: Bool
                    switch kind {
                    case .hideAllAds: enabled = hideAllAds
                    case .hideAllChatsTab: enabled = hidesAllChatsTab
                    case .hideShadowStorageTab: enabled = tabVisibility.hidesShadowStorage
                    case .hideContactsTab: enabled = tabVisibility.hidesContacts
                    case .hideCallsTab: enabled = tabVisibility.hidesCalls
                    default:
                        if let feature = kind.feature {
                            enabled = features.contains(feature)
                        } else {
                            enabled = !kind.ghostModeOption.isEmpty && ghostMode.contains(kind.ghostModeOption)
                        }
                    }
                    let unavailableReason: String?
                    switch kind {
                    case .readOnActions where ghostMode.contains(.delayedSend):
                        unavailableReason = "Unavailable while delayed sending is on; your selection is saved."
                    case .readOnActions where !ghostMode.contains(.messageReads):
                        unavailableReason = "Turn on Hide Message Read Receipts to use this option."
                    case .hideOnlineStatus where ghostMode.contains(.automaticOffline):
                        unavailableReason = "Automatic offline already prevents online status."
                    default:
                        unavailableReason = nil
                    }
                    return SoftgramSettingsEntry(
                        kind: kind,
                        enabled: enabled,
                        locked: !kind.ghostModeOption.isEmpty && ghostModeLocks.contains(kind.ghostModeOption),
                        unavailableReason: unavailableReason,
                        section: Int32(section)
                    )
                }
            },
            style: .blocks,
            animateChanges: false
        )
        return (controllerState, (listState, SoftgramSettingsArguments(openStorageSettings: { pushStorage?() }, openGhostSettings: { pushGhostSettings?() })))
    }
    let controller = ItemListController(context: context, state: state)
    pushStorage = { [weak controller] in
        (controller?.navigationController as? NavigationController)?.pushViewController(shadowStorageController(context: context))
    }
    pushGhostSettings = { [weak controller] in
        (controller?.navigationController as? NavigationController)?.pushViewController(softgramGhostModeSettingsController(context: context))
    }
    return controller
}
