import UIKit
import AccountContext
import Display
import ItemListPeerItem
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramStringFormatting

private struct ShadowStorageTabRow: Equatable {
    let peerId: EnginePeer.Id
    /// The peer as stored (a secret chat peer has an empty name and no photo of its own).
    let peer: EnginePeer?
    /// What the row shows for name and avatar: for a secret chat, the regular user the chat is with.
    let displayPeer: EnginePeer?
    let title: String
    let subtitle: String
    let isDeleted: Bool
    let isSecret: Bool
    /// The live chat cannot be opened any more (no chat-list row, unknown peer or a terminated secret chat).
    let liveChatIsGone: Bool
    let messageCount: Int
    let snapshot: SoftgramDeletedChatSnapshot?
}

private final class ShadowStorageTabArguments {
    let context: AccountContext
    let openPeer: (ShadowStorageTabRow) -> Void

    init(context: AccountContext, openPeer: @escaping (ShadowStorageTabRow) -> Void) {
        self.context = context
        self.openPeer = openPeer
    }
}

private struct ShadowStorageTabEntry: ItemListNodeEntry {
    enum Kind: Equatable {
        case empty(String)
        case row(Int, ShadowStorageTabRow)
    }

    let kind: Kind

    var section: ItemListSectionId {
        return 0
    }

    var stableId: Int {
        switch self.kind {
        case .empty:
            return -1
        case let .row(index, _):
            return index
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! ShadowStorageTabArguments
        switch self.kind {
        case let .empty(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .row(_, row):
            let sharedPresentationData = arguments.context.sharedContext.currentPresentationData.with { $0 }
            if let peer = row.displayPeer {
                return ItemListPeerItem(
                    presentationData: presentationData,
                    systemStyle: .glass,
                    dateTimeFormat: sharedPresentationData.dateTimeFormat,
                    nameDisplayOrder: sharedPresentationData.nameDisplayOrder,
                    context: arguments.context,
                    peer: peer,
                    presence: nil,
                    text: .text(row.subtitle, .secondary),
                    label: row.isDeleted ? .badge("Deleted") : .none,
                    editing: ItemListPeerItemEditing(editable: false, editing: false, revealed: false),
                    switchValue: nil,
                    enabled: true,
                    selectable: true,
                    sectionId: self.section,
                    action: {
                        arguments.openPeer(row)
                    },
                    setPeerIdWithRevealedOptions: { _, _ in
                    },
                    removePeer: { _ in
                    }
                )
            } else {
                // The peer record is not available locally (for example a deleted chat that was never cached).
                return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: row.title, label: row.subtitle, sectionId: self.section, style: .blocks, action: {
                    arguments.openPeer(row)
                })
            }
        }
    }
}

/// `ItemListController` writes its screen title through `UIViewController.title` every time its state changes, and UIKit
/// copies a view controller's title into its `tabBarItem` (that is how the tab still read "Shadow Storage" although
/// `tabBarItem.title` was set to "Storage" once at creation: the first state emission overwrote it). The tab bar's item
/// width follows `tabBarItem.title`, so the tab keeps its short title here, after every write.
private final class ShadowStorageTabItemListController: ItemListController {
    var shortTabTitle: String? {
        didSet {
            self.applyShortTabTitle()
        }
    }

    private func applyShortTabTitle() {
        if let shortTabTitle = self.shortTabTitle, self.tabBarItem.title != shortTabTitle {
            self.tabBarItem.title = shortTabTitle
        }
    }

    override var title: String? {
        didSet {
            self.applyShortTabTitle()
        }
    }
}

/// The Shadow Storage list: every chat that has a local copy, live or deleted. It is used as the root of the Shadow
/// Storage tab (`asTab`) and as a screen pushed from Softgram settings.
///
/// Sources (step F2): every peer of the local-copy overview (`chatLocalCopyOverview`: enabled copies and paused copies
/// that still hold data) plus the peers of the deleted chat snapshots. Shadow storage stats are used only for the
/// message count of a row; a chat that merely has a few saved deleted messages does not get a copy row.
public func shadowStorageTabController(context: AccountContext, asTab: Bool) -> ViewController {
    var openPeer: ((ShadowStorageTabRow) -> Void)?
    let arguments = ShadowStorageTabArguments(context: context, openPeer: { openPeer?($0) })

    let sources = combineLatest(
        queue: .mainQueue(),
        context.engine.messages.chatLocalCopyOverview(),
        context.engine.messages.softgramDeletedChatSnapshots(),
        context.engine.messages.softgramShadowStorageStats()
    )
    typealias Sources = (SoftgramChatLocalCopyOverview, [SoftgramDeletedChatSnapshot], SoftgramShadowStorageStats, [EnginePeer.Id: EnginePeer?])
    let peers: Signal<Sources, NoError> = sources
    |> mapToSignal { overview, snapshots, stats -> Signal<Sources, NoError> in
        var peerIds = Set(overview.rows.map(\.peerId))
        for snapshot in snapshots {
            peerIds.insert(snapshot.peerId)
        }
        return context.engine.data.subscribe(EngineDataMap(peerIds.map(TelegramEngine.EngineData.Item.Peer.Peer.init)))
        |> mapToSignal { peerMap -> Signal<Sources, NoError> in
            // A secret chat peer has no name or photo of its own: resolve the user it is with as well.
            var regularIds = Set<EnginePeer.Id>()
            for (_, maybePeer) in peerMap {
                if let maybePeer, case let .secretChat(secretChat) = maybePeer {
                    regularIds.insert(secretChat.regularPeerId)
                }
            }
            regularIds.subtract(peerMap.keys)
            if regularIds.isEmpty {
                return .single((overview, snapshots, stats, peerMap))
            }
            return context.engine.data.subscribe(EngineDataMap(regularIds.map(TelegramEngine.EngineData.Item.Peer.Peer.init)))
            |> map { regularMap -> Sources in
                var merged = peerMap
                for (id, peer) in regularMap {
                    merged[id] = peer
                }
                return (overview, snapshots, stats, merged)
            }
        }
    }

    let state = combineLatest(context.sharedContext.presentationData, peers)
    |> deliverOnMainQueue
    |> map { presentationData, data -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let (overview, snapshots, stats, peerMap) = data
        let itemPresentationData = ItemListPresentationData(presentationData)

        var sizes: [EnginePeer.Id: Int64] = [:]
        var lastSaved: [EnginePeer.Id: Int32] = [:]
        var deletedPeerIds = Set<EnginePeer.Id>()
        for row in overview.rows {
            sizes[row.peerId] = row.totalBytes
            if !row.hasLiveDialog {
                // No chat-list row: the chat was deleted (or never had a dialog); only the copy remains.
                deletedPeerIds.insert(row.peerId)
            }
        }
        for snapshot in snapshots {
            deletedPeerIds.insert(snapshot.peerId)
            lastSaved[snapshot.peerId] = max(lastSaved[snapshot.peerId] ?? 0, snapshot.createdAt)
        }
        var messageCounts: [EnginePeer.Id: Int] = [:]
        for peerStats in stats.peers {
            messageCounts[peerStats.peerId] = peerStats.messageCount
        }
        // The copy's own message count (overview) wins over the archive statistics.
        for row in overview.rows {
            messageCounts[row.peerId] = row.messageCount
        }
        var latestSnapshots: [EnginePeer.Id: SoftgramDeletedChatSnapshot] = [:]
        for snapshot in snapshots {
            if let current = latestSnapshots[snapshot.peerId], current.createdAt >= snapshot.createdAt {
                continue
            }
            latestSnapshots[snapshot.peerId] = snapshot
        }

        var rows: [(row: ShadowStorageTabRow, bytes: Int64)] = []
        for peerId in Set(sizes.keys).union(deletedPeerIds) {
            var peer: EnginePeer?
            if let maybePeer = peerMap[peerId] {
                peer = maybePeer
            }
            var isSecret = stats.peers.first(where: { $0.peerId == peerId })?.isSecretChat ?? false
            if let peer, case .secretChat = peer {
                isSecret = true
            }
            var displayPeer = peer
            var secretIsTerminated = false
            if let peer, case let .secretChat(secretChat) = peer {
                if let maybeRegular = peerMap[secretChat.regularPeerId], let regular = maybeRegular {
                    displayPeer = regular
                } else {
                    displayPeer = nil
                }
                secretIsTerminated = secretChat.embeddedState != .active
            }
            var title = ""
            if let displayPeer {
                title = displayPeer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
            }
            if title.isEmpty, let statsTitle = stats.peers.first(where: { $0.peerId == peerId })?.title, !statsTitle.isEmpty {
                title = statsTitle
            }
            if title.isEmpty {
                title = isSecret ? "Secret chat" : "Chat \(peerId.id._internalGetInt64Value())"
            }
            let messageCount = messageCounts[peerId] ?? 0
            let bytes = sizes[peerId] ?? 0
            var parts: [String] = []
            if isSecret {
                parts.append("Secret chat")
            }
            if messageCount > 0 {
                parts.append(messageCount == 1 ? "1 message" : "\(messageCount) messages")
            } else {
                parts.append("No messages saved")
            }
            if bytes > 0 {
                parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
            }
            if let date = lastSaved[peerId] {
                parts.append("saved " + stringForMediumDate(timestamp: date, strings: presentationData.strings, dateTimeFormat: presentationData.dateTimeFormat, withTime: false))
            }
            let isDeleted = deletedPeerIds.contains(peerId)
            let liveChatIsGone = isDeleted || peer == nil || secretIsTerminated
            rows.append((ShadowStorageTabRow(peerId: peerId, peer: peer, displayPeer: displayPeer, title: title, subtitle: parts.joined(separator: " \u{00B7} "), isDeleted: isDeleted, isSecret: isSecret, liveChatIsGone: liveChatIsGone, messageCount: messageCount, snapshot: latestSnapshots[peerId]), bytes))
        }
        rows.sort { lhs, rhs in
            if lhs.bytes != rhs.bytes {
                return lhs.bytes > rhs.bytes
            }
            return lhs.row.title.localizedCaseInsensitiveCompare(rhs.row.title) == .orderedAscending
        }

        var entries: [ShadowStorageTabEntry] = []
        if rows.isEmpty {
            entries.append(ShadowStorageTabEntry(kind: .empty("No local copies yet.\n\nChats you keep a local copy of will appear here, including chats that were deleted from Telegram.")))
        } else {
            for (index, item) in rows.enumerated() {
                entries.append(ShadowStorageTabEntry(kind: .row(index, item.row)))
            }
        }

        let controllerState = ItemListControllerState(
            presentationData: itemPresentationData,
            title: .text("Shadow Storage"),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: itemPresentationData,
            entries: entries,
            style: .blocks,
            animateChanges: false
        )
        return (controllerState, (listState, arguments))
    }

    let controller = ShadowStorageTabItemListController(context: context, state: state)
    if asTab {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        // The tab bar tints only template images (the other tabs use bundled template icons or Lottie animations); the
        // context-menu bundle image is a fixed-colour image and rendered dark in the dark theme. Use a template SF
        // Symbol instead.
        let icon = UIImage(systemName: "archivebox", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22.0, weight: .regular))?.withRenderingMode(.alwaysTemplate)
        // The selection bubble is as wide as the item, and an item is as wide as its title; "Shadow Storage" made it
        // much wider than the other tabs. Keep the tab title short (the screen title and VoiceOver keep the full name).
        controller.shortTabTitle = "Storage"
        controller.tabBarItem.title = "Storage"
        controller.tabBarItem.accessibilityLabel = "Shadow Storage"
        controller.tabBarItem.image = icon
        controller.tabBarItem.selectedImage = icon
        controller.statusBar.statusBarStyle = presentationData.theme.rootController.statusBarStyle.style
    }
    openPeer = { [weak controller] row in
        // Chats whose live chat is gone open their local copy (or the saved snapshot of the deleted chat); live chats
        // offer "Open Chat" (the normal chat) or "View Local Copy". Nothing here is a dead end: a copy without messages
        // explains that instead of doing nothing.
        guard let controller, var presenter = controller.view.window?.rootViewController else {
            return
        }
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        let navigationController = controller.navigationController as? NavigationController
        let openLive: (() -> Void)?
        if !row.liveChatIsGone, let peer = row.peer, let navigationController {
            openLive = {
                context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigationController, context: context, chatLocation: .peer(peer)))
            }
        } else {
            openLive = nil
        }
        let viewCopy: () -> Void = {
            if row.messageCount == 0 {
                if let snapshot = row.snapshot {
                    presentShadowStorageDeletedChatSnapshot(context: context, snapshot: snapshot, presenter: presenter)
                } else {
                    let alert = UIAlertController(title: "No messages saved", message: "This local copy has no saved messages yet. Messages are added to it only while it is recording, and only for messages that arrive or are sent after that.", preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .cancel))
                    presenter.present(alert, animated: true)
                }
                return
            }
            if let navigationController {
                presentShadowStorageCopyViewer(context: context, peerId: row.peerId, title: row.title, navigationController: navigationController, openLiveChat: openLive)
            }
        }
        guard let openLive else {
            viewCopy()
            return
        }
        let menu = UIAlertController(title: row.title, message: nil, preferredStyle: .actionSheet)
        menu.addAction(UIAlertAction(title: "Open Chat", style: .default, handler: { _ in
            openLive()
        }))
        menu.addAction(UIAlertAction(title: "View Local Copy", style: .default, handler: { _ in
            viewCopy()
        }))
        menu.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let popover = menu.popoverPresentationController {
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 1, height: 1)
        }
        presenter.present(menu, animated: true)
    }
    return controller
}
