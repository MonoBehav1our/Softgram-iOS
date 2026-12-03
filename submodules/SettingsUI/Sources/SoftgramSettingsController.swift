import AccountContext
import Display
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore

public let softgramSettingsTitle = "Softgram settings"

private struct SoftgramSettingsEntry: ItemListNodeEntry {
    enum Kind: Int32 {
        case systemAds
        case hideAllChatsTab
    }

    let kind: Kind
    let enabled: Bool
    let section: ItemListSectionId = 0

    var stableId: Int32 {
        return self.kind.rawValue
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let title: String
        let update: (Bool) -> Void
        switch self.kind {
        case .systemAds:
            title = "System ads"
            update = SoftgramSettings.setSystemAdsEnabled
        case .hideAllChatsTab:
            title = "Hide All Chats tab"
            update = SoftgramSettings.setHideAllChatsTab
        }
        return ItemListSwitchItem(
            presentationData: presentationData,
            systemStyle: .glass,
            title: title,
            value: self.enabled,
            sectionId: self.section,
            style: .blocks,
            updated: update
        )
    }
}

public func softgramSettingsController(context: AccountContext) -> ViewController {
    let state = combineLatest(
        context.sharedContext.presentationData,
        SoftgramSettings.systemAdsEnabled,
        SoftgramSettings.hideAllChatsTab
    )
    |> deliverOnMainQueue
    |> map { presentationData, systemAdsEnabled, hidesAllChatsTab -> (ItemListControllerState, (ItemListNodeState, Any)) in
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
            entries: [
                SoftgramSettingsEntry(kind: .systemAds, enabled: systemAdsEnabled),
                SoftgramSettingsEntry(kind: .hideAllChatsTab, enabled: hidesAllChatsTab),
            ],
            style: .blocks,
            animateChanges: false
        )
        return (controllerState, (listState, ()))
    }
    return ItemListController(context: context, state: state)
}
