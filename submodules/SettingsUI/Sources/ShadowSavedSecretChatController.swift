import UIKit
import AccountContext
import SwiftSignalKit
import TelegramCore

/// A separate viewer preserves the original message identities instead of converting
/// them to synthetic chat-history ids, which can collide across namespaces.
final class ShadowSavedSecretChatController: UITableViewController {
    private let context: AccountContext
    private let peer: SoftgramShadowStoragePeerStats
    private let disposable = MetaDisposable()
    private let photoDisposable = MetaDisposable()
    private var messages: [SoftgramArchivedMessage] = []

    init(context: AccountContext, peer: SoftgramShadowStoragePeerStats) {
        self.context = context
        self.peer = peer
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { return nil }

    deinit { self.disposable.dispose(); self.photoDisposable.dispose() }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.title = self.peer.title
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(self.close))
        self.disposable.set((self.context.engine.messages.softgramSavedSecretMessages(peerId: self.peer.peerId) |> deliverOnMainQueue).start(next: { [weak self] messages in
            self?.messages = messages
            self?.tableView.reloadData()
        }))
    }

    override func numberOfSections(in tableView: UITableView) -> Int { return 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? 1 : self.messages.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        if indexPath.section == 0 {
            cell.selectionStyle = .none
            cell.textLabel?.text = "Saved messages from this secret session. Saved photos can be opened here."
        } else {
            let message = self.messages[indexPath.row]
            cell.textLabel?.text = message.text.isEmpty ? "[No text]" : message.text
            let date = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(message.timestamp)), dateStyle: .medium, timeStyle: .short)
            cell.detailTextLabel?.text = message.isMediaIncomplete ? "\(date) · Attachment incomplete" : date
            cell.accessoryType = .disclosureIndicator
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1, indexPath.row < self.messages.count else { return }
        let message = self.messages[indexPath.row]
        let id = message.id
        let alert = UIAlertController(title: "Saved message", message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Open saved photo", style: .default, handler: { [weak self] _ in
            guard let self else { return }
            self.photoDisposable.set((self.context.engine.messages.softgramSavedSecretPhoto(message: message) |> deliverOnMainQueue).start(next: { [weak self] data in
                guard let self else { return }
                guard let data, let image = UIImage(data: data) else {
                    let error = UIAlertController(title: "Photo unavailable", message: "A complete saved photo is not available.", preferredStyle: .alert)
                    error.addAction(UIAlertAction(title: "OK", style: .default))
                    self.present(error, animated: true)
                    return
                }
                let viewer = UIViewController()
                viewer.view.backgroundColor = .black
                let imageView = UIImageView(frame: viewer.view.bounds)
                imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                imageView.contentMode = .scaleAspectFit
                imageView.image = image
                viewer.view.addSubview(imageView)
                self.present(viewer, animated: true)
            }))
        }))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive, handler: { [weak self] _ in
            guard let self else { return }
            let confirm = UIAlertController(title: "Delete saved copy?", message: "This removes only this saved copy from this secret session.", preferredStyle: .alert)
            confirm.addAction(UIAlertAction(title: "Delete", style: .destructive, handler: { [weak self] _ in
                guard let self else { return }
                let _ = self.context.engine.messages.softgramRemoveSavedSecretMessage(id: id).startStandalone()
            }))
            confirm.addAction(UIAlertAction(title: "Keep", style: .cancel))
            self.present(confirm, animated: true)
        }))
        alert.addAction(UIAlertAction(title: "Keep", style: .cancel))
        if let popover = alert.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            popover.sourceView = cell
            popover.sourceRect = cell.bounds
        }
        self.present(alert, animated: true)
    }

    @objc private func close() { self.dismiss(animated: true) }
}
