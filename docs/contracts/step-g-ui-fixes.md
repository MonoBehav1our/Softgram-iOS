# Step G: UI fixes (user screenshots, 2026-12-07)

Nothing here was built or run; every change was checked by reading the code only.

## Files changed

- `submodules/SettingsUI/Sources/ShadowStorageTabController.swift`
  - Tab icon: the old image (`Chat/Context Menu/Archive`) is a fixed-colour bundle image. The tab bar only tints images
    whose rendering mode is `.alwaysTemplate`, so it stayed dark in the dark theme. It is now the SF Symbol
    `archivebox` as a template image.
  - Selection bubble: an item's width is its title width plus padding (`TabBarComponent` measures the title). "Shadow
    Storage" made the item and its bubble much wider than the others. The tab title is now "Storage"; the VoiceOver label
    stays "Shadow Storage" and the screen title stays "Shadow Storage".
  - Rows: a secret chat peer has an empty name and no photo of its own, which produced blank titles and the filled
    placeholder avatar. The row now resolves the regular user of the secret chat and uses that user's name and avatar;
    without it the title falls back to the archive statistics title, then "Secret chat" (or "Chat <id>"). The subtitle
    reads "Secret chat . N messages . size . saved <date>", with "No messages saved" when the copy is empty.
  - Why empty copies are listed: the overview lists every peer whose policy is enabled (recording), even before anything
    was captured. That is by design in `SoftgramChatLocalCopyOverview.build`; the row now says "No messages saved".
  - Tapping: a chat whose live chat is gone (no chat-list row, unknown peer or terminated secret chat) opens the copy
    viewer. If the copy has no messages but a deleted-chat snapshot exists, the snapshot viewer opens. If neither has
    messages, an alert "No messages saved" explains why. Live chats keep the Open Chat / View Local Copy sheet. The
    presenter is now the topmost presented controller instead of the window root.
- `submodules/SettingsUI/Sources/ShadowStorageController.swift`: `ShadowDeletedChatSnapshotController` is no longer
  private, and a helper `presentShadowStorageDeletedChatSnapshot` was added for the tab.
- `submodules/SettingsUI/Sources/SoftgramSettingsController.swift`
  - Main screen: section 1 "Shadow Storage Settings" (disclosure), section 2 "Ghost Mode Settings" (disclosure, opens the
    new submenu), then Chat Appearance, Profile Information, Chat Actions & Camera, Tabs (three switches, unchanged).
    The "Shadow Storage" row for the tab list and the "Storage" section are gone. No storage key changed.
  - Ghost Mode submenu (same file, `SoftgramSettingsScreen.ghostMode`): Ghost Mode master switch; Reading (Hide Message
    Read Receipts, Mark as Read on Send or Reaction); Sending (Send 30 Seconds Later); Presence (Go Offline
    Automatically, Do Not Send Online Status, Hide Typing Indicator); Stories (Hide Story Views, Ask Before Opening
    Stories). Each switch has a purpose text. The unavailable-reason logic is unchanged (including the "Automatic offline
    already prevents online status." greyed state).
  - The 30-second text says what the code does (schedules text and files 30 seconds ahead) and that the aim is to keep
    Telegram from setting last seen to the send time, and that Telegram controls last seen so this may not always work
    (CLAUDE.md records it as not fixable client-side).
- Local Copy entry point
  - Removed the navigation-bar button: `ChatNavigationButton.swift` (enum case), `ChatControllerNavigationButtonAction.swift`
    (switch case) and `ChatInterfaceStateNavigationButtons.swift` (button block; the file is back to its original
    content). The notice panel and `openSoftgramLocalCopySettings` stay.
  - `PeerInfoProfileItems.swift` (`infoItems`): a `PeerInfoScreenActionItem` "Local Copy Settings..." (accent text, as
    "Add to Contacts") appended after the Softgram metadata rows, for private chats, groups, channels and secret chats
    (`peerCanHaveCopy`; the id is `data.chatPeer ?? data.peer`, the secret chat id for a secret chat).
  - `PeerInfoInteraction.swift` and `PeerInfoScreen.swift`: new `openSoftgramLocalCopySettings` closure that pushes
    `softgramChatLocalCopySettingsController`.
- `submodules/SettingsUI/Sources/SoftgramChatLocalCopySettingsController.swift`: the modal's Cancel is now the glass
  close icon button (`.icon(.close)`, as `UsernameSetupController` and others use) and Done is `.icon(.done)`. A wide
  text button on one side pushed the centred title/subtitle view off-centre and the pill overlapped the first row.

## Not resolved / uncertain

- Everything is unbuilt and unseen. The avatar overlap in the tab list was attributed to the secret chat placeholder
  avatar; row heights come from `ItemListPeerItem` (`.peerList`, 40 pt avatar) and were not changed.
- The entry row exists only in today's `PeerInfoScreen`. The Profile v2 screen (`ProfileScreen`, off by default behind
  the debug flag) has no such row.
- The row sits in the section the Softgram metadata rows use, so for groups it can appear after other trailing
  content, not directly below Data Center, when `currentPeerInfoSection` has moved on.
- Tab title is shortened to "Storage"; the bubble width of the Cancel/Done change and the tab icon size need a visual check.
- A snapshot-only deleted chat (no copy) opens the legacy snapshot viewer, not `ShadowStorageCopyViewerController`.
