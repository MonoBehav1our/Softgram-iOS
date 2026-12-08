import UIKit
import Display
import AccountContext
import TelegramCore

// Softgram steps F4 and H: the read-only viewer of a chat's local copy (Shadow Storage). Since step H it is a real chat
// screen built in TelegramUI (`SoftgramLocalCopyViewerController`: the chat's own bubble classes over the chat
// wallpaper, no input panel, nothing that sends or deletes). SettingsUI cannot depend on TelegramUI, so the screen is
// made through `SharedAccountContext.makeSoftgramLocalCopyViewerController`.

/// Pushes the read-only viewer of `peerId`'s local copy on `navigationController`. `openLiveChat` (nil for a chat without
/// a live dialog) adds an "Open Chat" button to the viewer's bottom bar.
public func presentShadowStorageCopyViewer(context: AccountContext, peerId: EnginePeer.Id, title: String, navigationController: NavigationController, openLiveChat: (() -> Void)?) {
    let viewer = context.sharedContext.makeSoftgramLocalCopyViewerController(context: context, peerId: peerId, title: title, openLiveChat: openLiveChat)
    navigationController.pushViewController(viewer)
}
