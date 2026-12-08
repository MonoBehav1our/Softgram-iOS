import UIKit
import AccountContext
import Display
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData

final class ShadowDeletedChatSnapshotController: UITableViewController {
    private let snapshot: SoftgramDeletedChatSnapshot
    private let remove: () -> Void

    init(snapshot: SoftgramDeletedChatSnapshot, remove: @escaping () -> Void) {
        self.snapshot = snapshot
        self.remove = remove
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.title = "Saved Chat Snapshot"
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(self.close))
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .trash, target: self, action: #selector(self.confirmRemoval))
    }

    override func numberOfSections(in tableView: UITableView) -> Int { return 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? 1 : self.snapshot.messages.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.textLabel?.numberOfLines = 0
        if indexPath.section == 0 {
            cell.textLabel?.text = "This snapshot may be incomplete. Attachments are not displayed here."
        } else {
            let message = self.snapshot.messages[indexPath.row]
            cell.textLabel?.text = message.text.isEmpty ? "[No text]" : message.text
            cell.detailTextLabel?.text = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(message.timestamp)), dateStyle: .medium, timeStyle: .short)
        }
        return cell
    }

    @objc private func close() {
        self.dismiss(animated: true)
    }

    @objc private func confirmRemoval() {
        let alert = UIAlertController(title: "Delete snapshot?", message: "This removes this saved snapshot. The current chat is not affected.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive, handler: { [weak self] _ in
            guard let self else { return }
            self.remove()
            self.dismiss(animated: true)
        }))
        alert.addAction(UIAlertAction(title: "Keep", style: .cancel))
        self.present(alert, animated: true)
    }
}

private final class ShadowStorageArguments {
    let clear: (SoftgramShadowStoragePeerStats?) -> Void
    let openSnapshot: (SoftgramDeletedChatSnapshot) -> Void
    let openCopy: (EnginePeer.Id) -> Void

    init(clear: @escaping (SoftgramShadowStoragePeerStats?) -> Void, openSnapshot: @escaping (SoftgramDeletedChatSnapshot) -> Void, openCopy: @escaping (EnginePeer.Id) -> Void) {
        self.clear = clear
        self.openSnapshot = openSnapshot
        self.openCopy = openCopy
    }
}

private struct ShadowStorageEntry: ItemListNodeEntry {
    enum Kind: Equatable {
        case summary(String)
        case info(String)
        case header(String)
        case option(ShadowStorageSettings.Option, String, Bool, String?)
        case copyTotal(String)
        case copy(EnginePeer.Id, String, String, String?)
        case peer(SoftgramShadowStoragePeerStats)
        case snapshot(SoftgramDeletedChatSnapshot, String)
        case clear
    }

    let stableId: Int
    let section: ItemListSectionId
    let kind: Kind

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! ShadowStorageArguments
        switch self.kind {
        case let .summary(value):
            return ItemListTextItem(presentationData: presentationData, text: .plain(value), sectionId: self.section)
        case let .info(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .header(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .option(option, title, enabled, detail):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: title, text: detail, value: enabled, maximumNumberOfLines: 2, sectionId: self.section, style: .blocks, updated: { value in
                ShadowStorageSettings.setEnabled(option, enabled: value)
            })
        case let .copyTotal(value):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "All Local Copies", label: value, sectionId: self.section, style: .blocks, disclosureStyle: .none, action: nil)
        case let .copy(peerId, title, size, breakdown):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: title, label: size, additionalDetailLabel: breakdown, sectionId: self.section, style: .blocks, action: {
                arguments.openCopy(peerId)
            })
        case let .peer(peer):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: peer.title, label: ByteCountFormatter.string(fromByteCount: peer.bytes, countStyle: .file), sectionId: self.section, style: .blocks, action: {
                arguments.clear(peer)
            })
        case let .snapshot(snapshot, title):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: title, label: "\(snapshot.messages.count) messages", sectionId: self.section, style: .blocks, action: {
                arguments.openSnapshot(snapshot)
            })
        case .clear:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "Clear saved copies", kind: .destructive, alignment: .center, sectionId: self.section, style: .blocks, action: {
                arguments.clear(nil)
            })
        }
    }
}

/// One line per copy: the attachment-type breakdown of the step F2 overview (text first, then kinds largest first).
private func shadowStorageCopyBreakdown(_ row: SoftgramChatLocalCopyOverviewRow) -> String? {
    var parts: [String] = []
    if row.textBytes > 0 {
        parts.append("\(SoftgramChatLocalCopyStrings.storageText) \(SoftgramChatLocalCopyPanel.formatBytes(row.textBytes))")
    }
    for item in row.attachments {
        parts.append("\(SoftgramChatLocalCopyStrings.kindTitle(item.kind)) \(SoftgramChatLocalCopyPanel.formatBytes(item.bytes))")
    }
    if !row.isRecording {
        parts.append("recording off")
    }
    return parts.isEmpty ? nil : parts.joined(separator: ", ")
}

/// Presents the saved snapshot of a deleted chat modally over `presenter`.
func presentShadowStorageDeletedChatSnapshot(context: AccountContext, snapshot: SoftgramDeletedChatSnapshot, presenter: UIViewController) {
    let viewController = ShadowDeletedChatSnapshotController(snapshot: snapshot, remove: {
        let _ = context.engine.messages.softgramRemoveDeletedChatSnapshot(id: snapshot.id).startStandalone()
    })
    presenter.present(UINavigationController(rootViewController: viewController), animated: true)
}

func shadowStorageController(context: AccountContext) -> ViewController {
    var clear: ((SoftgramShadowStoragePeerStats?) -> Void)?
    var openSnapshot: ((SoftgramDeletedChatSnapshot) -> Void)?
    var openCopy: ((EnginePeer.Id) -> Void)?
    let arguments = ShadowStorageArguments(clear: { clear?($0) }, openSnapshot: { openSnapshot?($0) }, openCopy: { openCopy?($0) })
    let archives = combineLatest(context.engine.messages.softgramShadowStorageStats(), context.engine.messages.softgramDeletedChatSnapshots(), context.engine.messages.softgramSecretStorageStats())
    // Step F2: total and per-chat sizes of the per-chat local copies, with peer names.
    let copies: Signal<(SoftgramChatLocalCopyOverview, [EnginePeer.Id: EnginePeer?]), NoError> = context.engine.messages.chatLocalCopyOverview()
    |> mapToSignal { overview -> Signal<(SoftgramChatLocalCopyOverview, [EnginePeer.Id: EnginePeer?]), NoError> in
        return context.engine.data.subscribe(EngineDataMap(overview.rows.map { TelegramEngine.EngineData.Item.Peer.Peer(id: $0.peerId) }))
        |> map { peers in
            return (overview, peers)
        }
    }
    let state = combineLatest(context.sharedContext.presentationData, ShadowStorageSettings.changes, archives, copies)
    |> deliverOnMainQueue
    |> map { presentationData, _, archives, copies -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let (stats, snapshots, secretPeers) = archives
        let (overview, copyPeers) = copies
        let itemPresentationData = ItemListPresentationData(presentationData)
        var entries: [ShadowStorageEntry] = [
            .init(stableId: 0, section: 0, kind: .header("Automatic Saving")),
            .init(stableId: 1, section: 0, kind: .option(.deletedMessages, "Deleted Messages", ShadowStorageSettings.isEnabled(.deletedMessages), nil)),
            .init(stableId: 2, section: 0, kind: .option(.editHistory, "Edit History", ShadowStorageSettings.isEnabled(.editHistory), nil)),
            .init(stableId: 3, section: 0, kind: .info("Used for chats without a local copy. A chat's local copy takes priority over these switches.")),
            .init(stableId: 10, section: 1, kind: .header("Local Copies")),
            .init(stableId: 11, section: 1, kind: .copyTotal(SoftgramChatLocalCopyPanel.formatBytes(overview.totalBytes)))
        ]
        for (index, row) in overview.rows.enumerated() {
            let title: String
            if let maybePeer = copyPeers[row.peerId], let peer = maybePeer {
                title = peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
            } else {
                title = "Chat \(row.peerId.id._internalGetInt64Value())"
            }
            entries.append(.init(stableId: 1000 + index, section: 1, kind: .copy(row.peerId, title, SoftgramChatLocalCopyPanel.formatBytes(row.totalBytes), shadowStorageCopyBreakdown(row))))
        }
        entries.append(.init(stableId: 999_999, section: 1, kind: .info(overview.rows.isEmpty ? "No chat has a local copy yet. Turn one on from the button in a chat." : "Sorted by size. Local copies are never removed automatically; there is no global limit. Each chat can have its own limit.")))
        entries.append(.init(stableId: 2_000_000, section: 2, kind: .header("Saved Deleted Messages and Edits")))
        entries.append(.init(stableId: 2_000_001, section: 2, kind: .summary(stats.inventoryComplete ? "Archive: \(ByteCountFormatter.string(fromByteCount: stats.totalBytes, countStyle: .file))" : "Archive size unavailable")))
        for (index, peer) in stats.peers.enumerated() {
            entries.append(.init(stableId: 2_000_100 + index, section: 2, kind: .peer(peer)))
        }
        if !secretPeers.isEmpty {
            entries.append(.init(stableId: Int.max / 4, section: 3, kind: .header("Saved Secret Chats")))
            for (index, peer) in secretPeers.enumerated() {
                entries.append(.init(stableId: Int.max / 4 + 1 + index, section: 3, kind: .peer(peer)))
            }
        }
        if !snapshots.isEmpty {
            entries.append(.init(stableId: Int.max / 2, section: 3, kind: .header("Saved Chat Snapshots")))
            for (index, snapshot) in snapshots.enumerated() {
                let peerName = stats.peers.first(where: { $0.peerId == snapshot.peerId })?.title ?? "Saved chat"
                let date = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(snapshot.createdAt)), dateStyle: .medium, timeStyle: .short)
                entries.append(.init(stableId: Int.max / 2 + 1 + index, section: 3, kind: .snapshot(snapshot, "\(peerName) · \(date)")))
            }
            entries.append(.init(stableId: Int.max - 2, section: 3, kind: .info("Snapshots may be incomplete. Their text is shown separately from the live chat.")))
        }
        if stats.inventoryComplete { entries.append(.init(stableId: Int.max - 1, section: 3, kind: .clear)) }
        entries.append(.init(stableId: Int.max, section: 3, kind: .info("Saved deleted messages and edits are only removed by you. Clearing removes ordinary saved messages, edit history and attachments, including older copies. Pending operations, other retained data and local copies of chats remain.")))
        return (
            ItemListControllerState(presentationData: itemPresentationData, title: .text("Shadow Storage"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)),
            (ItemListNodeState(presentationData: itemPresentationData, entries: entries, style: .blocks, animateChanges: false), arguments)
        )
    }
    let controller = ItemListController(context: context, state: state)
    openSnapshot = { [weak controller] snapshot in
        guard let presenter = controller?.view.window?.rootViewController else { return }
        let viewController = ShadowDeletedChatSnapshotController(snapshot: snapshot, remove: {
            let _ = context.engine.messages.softgramRemoveDeletedChatSnapshot(id: snapshot.id).startStandalone()
        })
        presenter.present(UINavigationController(rootViewController: viewController), animated: true)
    }
    openCopy = { [weak controller] peerId in
        controller?.push(softgramChatLocalCopySettingsController(context: context, peerId: peerId))
    }
    clear = { [weak controller] peer in
        guard let controller else { return }
        if let peer, peer.isSecretChat {
            guard let presenter = controller.view.window?.rootViewController else { return }
            let viewer = ShadowSavedSecretChatController(context: context, peer: peer)
            presenter.present(UINavigationController(rootViewController: viewer), animated: true)
            return
        }
        let confirm: (Int32?, Bool) -> Void = { [weak controller] before, mediaOnly in
            guard let controller else { return }
            let scope = peer.map { "in \($0.title)" } ?? "in all chats"
            let message: String
            if mediaOnly {
                message = "Delete saved attachments \(scope)? Saved text and edit history will remain. Pending saves and deletions are protected."
            } else if before != nil {
                message = "Delete saved messages, edit history and attachments \(scope) when the oldest saved version is before the selected date? All saved revisions for those messages will be deleted. Pending saves and deletions and other retained data will remain."
            } else {
                message = "Delete saved messages, edit history and attachments \(scope)? Pending saves and deletions and other retained data will remain."
            }
            let alert = textAlertController(context: context, title: "Clear saved copies?", text: message, actions: [
                TextAlertAction(type: .genericAction, title: "Delete", action: {
                    let _ = context.engine.messages.softgramClearShadowStorage(peerId: peer?.peerId, before: before, mediaOnly: mediaOnly).startStandalone()
                }),
                TextAlertAction(type: .defaultAction, title: "Keep", action: {})
            ])
            controller.present(alert, in: .window(.root))
        }
        guard peer != nil, let presenter = controller.view.window?.rootViewController else {
            confirm(nil, false)
            return
        }
        let menu = UIAlertController(title: peer?.title, message: "Manage saved copies", preferredStyle: .actionSheet)
        menu.addAction(UIAlertAction(title: "Clear saved copies", style: .default, handler: { _ in confirm(nil, false) }))
        menu.addAction(UIAlertAction(title: "Clear attachments only", style: .default, handler: { _ in confirm(nil, true) }))
        menu.addAction(UIAlertAction(title: "Clear before date…", style: .default, handler: { [weak controller] _ in
            guard let presenter = controller?.view.window?.rootViewController else { return }
            let input = UIAlertController(title: "Clear before date", message: "Enter a date as YYYY-MM-DD. A message is grouped with its saved edit history: if the message or any revision is older than this date, the message and all its saved revisions and attachments will be deleted.", preferredStyle: .alert)
            input.addTextField { field in
                field.placeholder = "YYYY-MM-DD"
                field.keyboardType = .numbersAndPunctuation
            }
            input.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            input.addAction(UIAlertAction(title: "Continue", style: .default, handler: { [weak input] _ in
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = Calendar(identifier: .gregorian)
                formatter.dateFormat = "yyyy-MM-dd"
                formatter.isLenient = false
                if let value = input?.textFields?.first?.text, let date = formatter.date(from: value), formatter.string(from: date) == value {
                    confirm(Int32(clamping: Int64(date.timeIntervalSince1970)), false)
                }
            }))
            presenter.present(input, animated: true)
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
