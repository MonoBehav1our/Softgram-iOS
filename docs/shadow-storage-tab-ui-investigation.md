# Shadow Storage UI: investigation of tab bar, list reuse, chat button, delete sheets (read-only, 2026-12-07)

Scope: step B of `docs/shadow-storage-local-copies-design.md`. Nothing was built or run; every statement is from reading
code. Paths are relative to the repo root; `sub/` = `submodules/`. "L" = line numbers at the time of reading.

## 1. Bottom tab bar

### How tabs are built
- Root: `sub/TelegramUI/Sources/TelegramRootController.swift`. `addRootControllers(showCallsTab:showNewsTab:)` L206-278 creates
  a `TabBarControllerImpl` (`sub/TabBarUI/Sources/TabBarController.swift`) and builds `controllers` in this order:
  Contacts (hidden when News is on) -> Calls (if `showCallsTab`) -> News (if `showNewsTab`) -> **Chats** -> Settings
  (`accountSettingsController`, PeerInfoScreen/SettingsScreen). Then `setControllers(controllers, selectedIndex:, searchAfter: chatListController)` L270.
- `updateRootControllers(showCallsTab:showNewsTab:)` L281-304 rebuilds the same array and calls `setControllers` again.
  It force-selects Chats if the selected tab disappeared (L298-302). **Any new tab must be added in both places** or it
  vanishes on the first toggle of Calls/News.
- Callers: `sub/TelegramUI/Sources/ApplicationContext.swift` L154-171 (stored flags), L261 (initial add), L814-847
  (disposables: Calls from `callListSettings`, News from app config + premium; each calls `updateRootControllers`).
  `AppDelegate.swift:1398` passes the initial `showCallsTab`.
- Fields on the root controller L80-85 (`contactsController`, `callListController`, `chatListController`,
  `accountSettingsController`, `newsController`); other code finds tabs by identity or type, e.g. `firstIndex(where: { $0 is ChatListController })`
  L315, L737, L933. Adding a new field + a `$0 === shadowController` lookup follows the same pattern.

### Search tab: it exists
- It is **not** a controller. It is a synthetic item inserted by the tab bar node: `setControllers(..., searchAfter:)`
  computes `searchItemIndex = index(of: searchAfter) + 1` (`TabBarController.swift` L1090-1109) and
  `TabBarContollerNode.swift` L343-352 inserts a `.customItem(id: "chatSearch", title: Common_Search, icon: "Navigation/Search")`
  there (non-selectable; tap calls `openSearch` -> `TelegramRootController.openChatsController(activateSearch: true)`, L210-212).
- Consequence: to get Chats | Shadow Storage | Search, put the new controller **directly after** `chatListController` in both
  arrays and pass **`searchAfter: shadowController`** (not `chatListController`). With the tab hidden, fall back to `searchAfter: chatListController`.
  Without this change Search would sit between Chats and Shadow Storage. Side placement (`sidePlacement != nil`, iPad/landscape)
  drops the search item, no extra work (TabBarContollerNode ~L360).

### Icon, title, badge
- A tab is any `ViewController` whose `tabBarItem` has `title`, `image`, `selectedImage`, optional `animationName` (Lottie from
  `sub/TelegramUI/Resources/Animations/TabChats.json`), `animationOffset`, `badgeValue`. Pattern: `ChatListController.swift` L427-441
  (`useSpecialTabBarIcons()` picks `Chat List/Tabs/Holiday/IconChats`); Calls: `CallListController.swift` L143-152, L205-209
  (re-applied on theme change). Images live in `sub/TelegramUI/Images.xcassets/Chat List/Tabs/*.imageset`.
- `setControllers` waits until every `tabBarItem.image` is non-nil (L1111-1130), so the icon must be set in `init`.
- Badge: Chats sets `tabBarItem.badgeValue` from `renderedTotalUnreadCount` (L538-545). A Shadow tab needs no badge; if wanted, set `badgeValue` the same way.
- Without a Lottie animation (`animationName = nil`) the item still works (plain image); first version should do that and
  add `IconShadowStorage` imageset only. Long-press menu is optional (`tabBarItemContextActionType` default).

### Gating via Softgram settings
- `sub/TelegramCore/Sources/SoftgramSettings.swift`: three mechanisms exist. (a) `Feature` enum (L161-171, UserDefaults key
  `Softgram.Feature.<raw>`, `featureEnabled(_:) -> Signal<Bool>` L191, `setFeatureEnabled` L195); (b) dedicated `ValuePromise`
  toggles like `hideAllChatsTab` (L11-15, L209-215); (c) ghost-mode `OptionSet`. UI rows live in
  `sub/SettingsUI/Sources/SoftgramSettingsController.swift` (Kind enum L13-44, `feature` mapping L58-70, sections L76-86;
  the existing `.shadowStorage` row L43/L84/L166 opens `shadowStorageController`, L268).
- Recommended: add `case shadowStorageTab` to `Feature` (default is false because `bool(forKey:)`; design says "always
  available", so either flip the default via `object(forKey:) == nil` in a small helper, or drop the toggle entirely and
  ship the tab always on. **Open question for the user.**) In `ApplicationContext` add a `showShadowTab` flag and a disposable
  next to `showCallsTabDisposable` (L814-828) calling `updateRootControllers`; extend both root-controller signatures
  with `showShadowTab:` (3 call sites + AppDelegate-free, since only ApplicationContext calls them).
- A separate `ShadowStorageSettings` (used in `ShadowStorageController.swift` L228 as `ShadowStorageSettings.changes`) already
  exists for the two capture switches; do not overload it for tab visibility.

## 2. Flat list of chats with a local copy

### Why `ChatListNode` is a poor fit
- `ChatListController` is created through `SharedAccountContextImpl.makeChatListController` (`SharedAccountContext.swift` L2793-2798):
  **two implementations** are live, `ChatListControllerImpl` (`sub/ChatListUI/Sources/ChatListController.swift`, ~6700 lines) and
  `ChatListV2Screen` (`sub/TelegramUI/Components/ChatList/ChatListV2Screen`), latched per process (`chatListV2Enabled`).
  Any change inside the chat list must be done twice. Delete flows are duplicated (see 4b).
- Data source is fixed: `ChatListNode` reads the Postbox chat-list view via `chatListViewForLocation`
  (`sub/ChatListUI/Sources/Node/ChatListNodeLocation.swift` L225+, location `ChatListNodeLocation.initial/navigation` + `ChatListControllerLocation`
  in `sub/AccountContext/Sources/ChatListController.swift` L7-11: `.chatList/.forum/.savedMessagesChats`). `ChatListNodeMode`
  (`ChatListNode.swift` L46-50) only has `.chatList/.peers/.peerType`; `.peers` is a peer *picker* mode but still iterates
  chat-list entries. Chats deleted by `removePeerChat` are `notIncluded` and their history is cleared
  (`sub/TelegramCore/Sources/TelegramEngine/Peers/RemovePeerChat.swift` L27-75), so the Postbox view cannot list them. A custom
  peer-id source would need a new `ChatListNodeLocation` kind, new entries, new holes/paging logic in both screens. Not minimal.

### Recommended: a dedicated light list
- New `ShadowStorageListController` (ViewController + `ListView` or `ItemListController`) fed by a Signal of peer ids.
  Source of truth for "has a copy": `context.engine.messages.softgramShadowStorageStats()` (`SoftgramMessageArchive.swift` L725-740,
  per-peer `SoftgramShadowStoragePeerStats{peerId,title,bytes,messageCount}`) plus `softgramDeletedChatSnapshots()` (L158 of
  `SoftgramDeletedChatSnapshots.swift`) until stage A replaces both with the per-chat copy index (**needs the stage-A index**:
  today's stats are archive-row based, not "chat has copy enabled", so an enabled-but-empty copy would not show).
- Rows: reuse `ChatListItem` (`sub/ChatListUI/Sources/Node/ChatListItem.swift`, `ChatListItemContent` L33) fed with synthetic
  `EngineChatList.Item`s only if the exact look is wanted (cost: it needs a message, read state, interaction object, avatars; unverified
  how brittle it is outside `ChatListNode`). Cheaper and matching today's settings code: `ItemListPeerItem` / `ContactsPeerItem`
  (title, avatar, subtitle = size and message count). `SettingsUI` already depends on `ChatListUI` (`sub/SettingsUI/BUILD` L28), so
  either option compiles in place; a new component under `sub/TelegramUI/Components/ShadowStorage/` is cleaner for upstream merges.
- Offline/always-available holds automatically: no network signals involved. Peers for rows come from `EngineData.Item.Peer.Peer`
  (cached in Postbox even after chat deletion; verify for left channels, **not determined**).

### Read-only opening
- Today's inline paths: `ChatHistoryListNode.swift` L2245-2250 (feeds `softgramArchivedMessages(peerId:)` for non-secret peers when
  `displaysLocalHistory`), `ChatHistoryEntriesForView.swift` L196-232 merges archived rows (`Namespaces.Message.SoftgramArchived = 11`,
  `SyncCore_Namespaces.swift` L18) into the live view, skipping those outside loaded range; `ChatController.swift` L965
  (open -> `openSoftgramArchivedMessage`, `ChatControllerOpenMessageContextMenu.swift` L129), L1631, L2520 (selection filters archived
  ids), L4034-4039; context-menu source L47 of `ChatMessageContextControllerContentSource.swift`; edit history sheet
  `ChatControllerOpenMessageContextMenu.swift` L26-110 (ItemList-based).
- Therefore the cheapest read-only viewer is **the normal `ChatControllerImpl` for the peer**: for a deleted cloud user/group chat
  the live view is empty (history cleared), so the list shows only archived rows. Gaps: (1) the input panel and send paths stay
  active; (2) channels keep live history (removePeerChat does not clear it), so live and copy mix; (3) archived rows are
  filtered by `hasEarlierHistory/hasLaterHistory` ranges, fine when live history is empty; (4) secret chats are excluded
  (`peerId.namespace != SecretChat`), they keep `ShadowSavedSecretChatController` (stage 6).
- No existing "read-only" subject: `ChatControllerSubject` (`sub/AccountContext/Sources/ChatController.swift` L829+) has
  `messageOptions`, `pinnedMessages`, `scheduledMessages`, `customChatContents`, etc. `ChatControllerPresentationMode` L1031-1040
  has `.standard(.previewing)` which hides right buttons (`ChatInterfaceStateNavigationButtons.swift` L81) and is used for peeks, not
  suitable for a full screen. Recommended: add a new subject case (e.g. `.shadowCopy`) and gate input panel (look at
  `isNotAccessible` handling and `inputPanelForChatPresentationIntefaceState`), reply/forward/delete menu entries, and the "open live
  chat" action. Not located: the exact list of places that switch on `subject` for hiding input; needs a grep pass when implementing.
- Fallback with zero ChatController changes: extend the existing `ShadowDeletedChatSnapshotController`/`ShadowSavedSecretChatController`
  table viewers (`ShadowStorageController.swift` L10-65, text only, no media). Fine for a skeleton, not for the final design.

## 3. Chat-window quick settings button

- Right buttons are computed in `sub/TelegramUI/Sources/ChatInterfaceStateNavigationButtons.swift`:
  `rightNavigationButtonForChatInterfaceState` L80 (selection cancel, side-list, search for threads, avatar `chatInfoNavigationButton`
  as default) and **`secondaryRightNavigationButtonForChatInterfaceState` L288-313**, which returns `nil` for ordinary peers (only
  Saved Messages "more" and side-list search use it). Applied in `Chat/UpdateChatPresentationInterfaceState.swift` L28-77 (builds
  `rightBarButtons = [right, secondary]`, reordered only when side list is on, L57-61); stored in `ChatController.swift` L322-327;
  tap dispatch `ChatController.swift` L8617-8690 -> `navigationButtonAction` (`Chat/ChatControllerNavigationButtonAction.swift` L126+).
  Action enum: `sub/TelegramUI/Components/Chat/ChatNavigationButton/Sources/ChatNavigationButton.swift` L4-17.
- **Least invasive spot**: return a new `ChatNavigationButton(action: .shadowCopySettings, ...)` from the secondary function when
  `.standard(.default)` and `case .peer = chatLocation` and the peer is not Saved Messages/secret/thread. Edits: +1 enum case, +1 branch
  (~15 lines) there, +1 `case` in `navigationButtonAction` that presents the sheet. Icon via `UIBarButtonItem(image:)` like the search
  buttons (L119-128). No title-view or avatar layout changes. Watch: both buttons plus the avatar means 2 items in the capsule; check
  layout on small widths visually (not verified). Alternative with zero nav-bar change: a menu item in the chat info/"more" context
  (`ChatController.swift` L6470-6486, `ChatListControllerImpl.openMoreMenu`) but that menu is shown only for forum-like chats.
  Another option: a row in PeerInfo (`PeerInfoScreen`), which is **not** quick access and larger upstream surface.
- Sheet style: the current-code idiom for settings sheets is `ViewControllerComponentContainer` + **`ResizableSheetComponent`**
  (`sub/TelegramUI/Components/AdminUserActionsSheet/Sources/AdminUserActionsSheet.swift` L16, L1112, L1520; has toggles/checks and
  a primary button; opened with `self.push(...)` from the chat, `ChatControllerAdminBanUsers.swift` L251/L411/L860). A simpler
  `SheetComponent` variant is in `.../Settings/ArchiveInfoScreen` and `BirthdayPickerScreen`. `AlertScreen` (used for delete
  alerts, `AlertScreen.Action`) is for confirmations only. Recommendation: `ShadowCopySettingsSheet`, a new component module
  modeled on AdminUserActionsSheet (limit-type segmented control, type toggles, pinned override, size breakdown), plus
  `ShadowCopySettingsScreen` entry point exposed through `AccountContext`/`SharedAccountContext` or imported directly by `TelegramUI`
  (TelegramUI already depends on all components). Avoid `ItemListController` in a sheet: not used as sheet elsewhere, and
  ItemList screens in this repo (ShadowStorageController) are pushed, not presented as sheets.

## 4. Delete actions

### (a) Messages
- Entry: `ChatControllerLoadDisplayNode.swift` L1792, L1969 -> `presentDeleteMessageOptions(messageIds:options:contextController:sourceView:completion:)`
  in `sub/TelegramUI/Sources/ChatControllerAdminBanUsers.swift` L457-~800 (it builds **both** a context menu `contextItems` and an
  `AlertScreen` `alertActions` in parallel; every action must be added to both). Commit helper `beginDeleteMessagesWithUndo(messageIds:type:)` L424
  -> `engine.messages.deleteMessagesInteractively(type: .forEveryone/.forLocalPeer)` L435/L447.
- Slots: `options.contains(.deleteGlobally)` block: "Delete for everyone / for <name>" at L~600-640, then the **`#if false` block at
  L667-702** ("Delete for <name>" / "Delete for Others") that already calls `engine.messages.enqueueShadowDeletion` and watches
  `shadowDeletionStatus`. "Delete for me" follows (`.deleteLocally`, L704+). Context menus for single-message long-press go through
  `ChatInterfaceStateContextMenus.swift` L2137/L2153 (`interfaceInteraction.deleteMessages`) into the same function: no separate edit.
- Third action ("Delete for companion"): replace the `#if false` guard with a runtime gate (copy exists/enabled for the chat and
  `deleteGlobally` allowed). Required changes to the existing block, not to call sites:
  1. Call `engine.messages.prepareShadowDeletion(peerId:messageIds:)` (`SoftgramDeletionPreparation.swift` L329, returns
     `SoftgramShadowDeletionPreparationState`: `.preparing(completed,total)`, `.committing`, `.queued(operationId)`, `.failed`) instead of
     `enqueueShadowDeletion`. `_internal_enqueueShadowDeletion` (`ShadowDeletionTracking.swift` L306) is the legacy **text-only** path (rejects media).
     Progress UI must be presented while `.preparing` (cancel allowed before `.committing`).
  2. Pre-alert with "space will grow by X" and the same toggles as the quick panel (the sheet from section 3, reused).
  3. After `.queued`, observe `shadowDeletionStatus(operationId:)` (L375) and show the pending/failed/confirmed UI already prototyped
     in the disabled block (L680-690) and `ShadowDeletionDisplayAttribute` (`ChatHistoryEntriesForView.swift` L238-241).
  Missing for message level: copy-settings-aware preparation (type filters, size limit; today it saves everything it can),
  completeness of media (CLAUDE.md: preparation accepts text only for the legacy path), real-server acknowledgement
  verification, mixed selections (design: ignore existing copies and explain).

### (b) Whole chats
- Two parallel implementations: `ChatListControllerImpl.deletePeerChat` (`sub/ChatListUI/Sources/ChatListController.swift` L5441-5772,
  `maybeAskForPeerChatRemoval` L6015-6145, `schedulePeerChatRemoval` L6263-6345) and `ChatListV2Screen`
  (`ChatListV2ScreenActionFlows.swift` L590+, `maybeAskForPeerChatRemoval` L1164, `schedulePeerChatRemoval` L1412, `removePeerChat` call L1479).
  Row swipe/context menu reach it via `ChatContextMenus.swift` and `ChatListV2ScreenRowActions.swift` L243. PeerInfo has its own
  `deletePeerChat(peer:globally:)` (`PeerInfoScreen.swift` L4766, L4820). That is **three** places to touch.
- Private user chats with global removal allowed go to `maybeAskForPeerChatRemoval` (L6015, actions: Delete for me
  `ChatList_DeleteForCurrentUser` L6052, Delete for <name> L6059 with extra confirmation L6063). Groups/channels build actions inline
  (L5534 etc.). The "Delete for companion" action goes next to `ChatList_DeleteForEveryone` (L6059 in classic; L1164+ region in V2).
- Terminal call: `engine.peers.removePeerChat(peerId:reportChatSpam:deleteGloballyIfPossible:)` (`TelegramEnginePeers.swift` L675 ->
  `_internal_removePeerChat`, `RemovePeerChat.swift`). It writes `cloudChatAddRemoveChatOperation`, sets `notIncluded` and **clears the
  local history immediately** for users and groups (L65-72). The chat-list code uses an undo overlay (commit after timeout), so the copy
  must be finished before commit.
- What is missing for chat-level companion deletion:
  1. A chat-level preparation: `prepareShadowDeletion` takes explicit `messageIds`; for a chat it needs "complete history of the peer"
     (backfill, holes, threads; see `docs/shadow-storage-deleted-chat-pipeline.md`) before anything is sent. This is stage C, not just UI.
  2. An operation with shadow acknowledgement: `CloudChatRemoveMessagesOperation.shadowOperationId` exists
     (`SyncCore_CloudChatRemoveMessagesOperation.swift` L30) but the chat-removal operation (`cloudChatAddRemoveChatOperation`) and
     history clearing (`CloudChatClearHistoryOperation`) carry no such id, and `RemovePeerChat.swift` has no Softgram hooks. Needs
     offset-aware acknowledgement (design step E) and status tracking in `ShadowDeletionTracking`.
  3. Per-chat policy lookup (stage A) and the copy remaining the single continuous archive per peer when the chat is re-created.
  4. Group/channel semantics: "delete for everyone" exists only for creators (`canDeletePeerGloballyAsCreator`), so for non-creators
     the action must degrade to "leave + keep copy" (design text in CLAUDE.md "Where global deletion is not allowed").
  5. The Shadow tab must list the chat after `removePeerChat` (peer data in Postbox after removal: not verified).

## 5. Upstream-merge risk and order

| Touch point | Files | Risk | Why |
|---|---|---|---|
| New tab controller + list (new module) | new Components dir, BUILD | Low | Additive; only BUILD wiring |
| Root controller tab wiring | `TelegramRootController.swift` (2 arrays, 1 `searchAfter`), `ApplicationContext.swift`, AppDelegate none | Medium | Upstream edits these lists when tabs change (News tab was added here already) |
| `SoftgramSettings.Feature` + settings row | `SoftgramSettings.swift`, `SoftgramSettingsController.swift` | Low | Fork-only files |
| Tab icon asset | `Images.xcassets` | Low | New imageset |
| Chat nav button | `ChatInterfaceStateNavigationButtons.swift`, `ChatNavigationButton.swift`, `ChatControllerNavigationButtonAction.swift` | Medium | Small hunks in upstream-owned, frequently edited files |
| Quick settings sheet | new component | Low | Additive |
| Read-only chat subject | `ChatControllerSubject`, input panel gating, `ChatController*.swift` | High | Many switch sites in the heaviest upstream files |
| Message delete third action | `ChatControllerAdminBanUsers.swift` (existing fork block) | Medium | Block is already fork-owned; surrounding code is upstream |
| Chat delete third action | `ChatListController.swift`, `ChatListV2ScreenActionFlows.swift`, PeerInfoScreen | High | Huge duplicated flows, three copies |
| Core: chat-level operation/ack | `RemovePeerChat.swift`, `CloudChatRemove*` | High | Core sync logic; keep additive via new operation types |

### Recommended order (minimal diff first)
1. Stage A (core policy, per-chat copy index, tests). Prerequisite for every UI that depends on "has a copy".
2. New module: `ShadowStorageListController` (flat list, peers from the stats signal, tap opens existing snapshot viewer). No upstream edits.
3. Root wiring: tab behind a `Feature` flag, `searchAfter` change, icon. 3 small hunks in 2 upstream files.
4. Quick settings sheet component (standalone), opened first from the existing Settings -> Shadow Storage screen to test without touching chat code.
5. Chat nav button (secondary right button) that presents the sheet. 3 small hunks.
6. Message-level Delete for companion: enable the existing fork block with `prepareShadowDeletion` + progress + pre-alert (single file).
7. Read-only viewer: new subject case and input gating, replacing the text-only snapshot controller in the list's tap action.
8. Chat-level Delete for companion last, after stage C/E core work; implement in one shared helper called from the three flows to limit duplication.
9. Remove old global limit / submenu (step F).

## Not determined
- Whether `ChatListItem` can be used outside `ChatListNode` with synthetic data (not prototyped).
- Peer/avatar data availability for chats after `removePeerChat` and for left channels.
- All switch sites on `ChatControllerSubject` for hiding input/reply/forward in a read-only mode.
- Visual fit of two right-hand buttons plus avatar in the chat title capsule; tab bar fit with 5-6 items plus search on small screens.
- Which chat-list implementation (V1/V2) is active on the user's builds; both need the delete-flow change.
- Whether the tab toggle should exist at all (design says always available).
