# Contract: per-chat local copy quick-settings panel and the notice under the chat title (step D, 2026-12-07)

Audience: a test author who must NOT read the implementation (`submodules/TelegramCore/Sources/SoftgramChatLocalCopyPanel.swift`,
`submodules/SettingsUI/Sources/SoftgramChatLocalCopySettingsController.swift`, the TelegramUI files listed in section 9).
Design background: `docs/shadow-storage-local-copies-design.md` ("Per-chat quick settings", user decisions 1-4, 6, 8, 10).
Types from earlier steps (policy, ledger, space status, backfill status) are described in
`docs/contracts/step-a-chat-local-copy-policy.md`, `step-c1-chat-local-copy-capture.md` and
`step-c2-chat-local-copy-backfill.md`; this contract only restates what a panel test needs.

Everything testable is a **pure function** in TelegramCore, enum `SoftgramChatLocalCopyPanel` (public; no Postbox, no
network, no strings shown to the user, no clock, no locale dependence). Tests go in
`submodules/TelegramCore/Tests/` (e.g. `Tests/StateSync/SoftgramChatLocalCopyPanelContractTests.swift`) with
`@testable import TelegramCore`, and run in both `TelegramCoreTests` and `TelegramCoreTestsLeanSyncCore` like the other
local copy tests. The UI (SettingsUI / TelegramUI) has no unit seam beyond these functions; its strings are English
literals and are not part of this contract (they cannot be loaded in a test process anyway, see root CLAUDE.md about
`PresentationStrings`).

## 1. What the user sees

### 1.1 Button in the chat navigation bar
- A right-side navigation bar button (SF Symbol `externaldrive`, accessibility label "Local copy settings") in a chat
  whose peer can have a copy: `SoftgramChatLocalCopyPanel.peerCanHaveCopy(peerId:accountPeerId:) == true`, the chat is
  in standard (non-preview, non-embedded, non-overlay) mode, the chat location is the peer itself (not a reply thread
  / forum topic), there is no special subject (scheduled messages, pinned list, message options, etc.), no message
  selection is active and no side list is shown. The button is visible whether or not a copy is enabled (it is the
  way to enable one).
- Eligible peers: private chats (CloudUser), basic groups (CloudGroup), channels and supergroups (CloudChannel) and
  secret chats (SecretChat, user decision 6). Not Saved Messages (the account's own peer id). No other namespace.
- Tapping opens the panel (1.2) as a modal screen.

### 1.2 The panel ("Local Copy", subtitle = the chat's name)
Sections, top to bottom:
1. **Warning** (only when the notice of section 4 is non-nil): the same text as the notice under the title.
2. **Recording** (amended 2026-12-08, step K): ONE switch "Local Copy" = `SoftgramChatLocalCopyMode` off (`.off`) / on
   (`.full`); it emits `.mode(.full)` / `.mode(.off)`. (Was three check rows with "New Messages Only"; append only is
   removed.) Changeable any time; switching never deletes anything.
3. **Limit**: three exclusive check rows = limit type: No Limit, Size Limit, From Date. Under them:
   - size type: a row "Maximum Size" whose label is `formatLimitGigabytes(limitBytes)`, prefixed by
     `"<p>% of "` where `p = floor(limitUsage * 100)` when `limitUsage` is non-nil (e.g. "42% of 5 GB"). Tapping it
     shows presets (`limitPresetGigabytes`, labelled with `formatLimitGigabytes`) and "Custom…" (a text field parsed
     with `parseLimitGigabytes`; invalid input is ignored, nothing changes).
   - date type: a date picker row "Keep From" (date only, not after today). The chosen date is converted by the UI to
     the local start of that day before `Edit.limitDate` is applied (UI-only, untestable here).
   - a footer explaining the selected type (size: new attachments are not saved past the limit, nothing deleted;
     date: older messages are not saved, text included, already saved ones are kept).
4. **Save Attachments**: one switch per `SoftgramChatLocalCopyAttachmentKind` in `allCases` order (photo, video, file,
   voiceOrRoundVideo, audio, stickerOrGif, other). Each switch shows its stored size (`formatBytes(storedBytes)`) as a
   subtitle when `storedBytes > 0`. Footer: text and message details are always saved (unless older than a date limit).
5. **Pinned Messages**: switch "Always Save Pinned" = `pinnedOverride` (pins for both sides and only-me pins).
6. **Storage Used**: "Total" = `formatBytes(totalBytes)`, "Text and Details" = `formatBytes(textBytes)`, then one row
   per kind with `storedBytes > 0` (in `allCases` order).
7. **History**: "Status" row (text by `BackfillState`, below), "Saved by History Walk" = `messagesCaptured` when
   non-nil, "Saved Back To" = medium date of `oldestTimestamp` when non-nil, and a "Restart History Download" action
   when `canRestartBackfill` (calls the existing `engine.messages.restartChatLocalCopyBackfill(peerId:)`).
8. **Confirm** (only when the screen was created with a `confirmTitle`, step E): a destructive-styled action row.

Status texts by `BackfillState`: notApplicable "Only new messages are saved"; waiting "Waiting to start"; running
"Downloading history…"; paused by reason floodWait / network "Paused: … resumes automatically", lowSpace "Paused: not
enough space on this device", limitReached "Paused: size limit reached", nil "Paused"; complete "Complete"; failed
"Stopped".

Live data: the panel combines `engine.messages.chatLocalCopyState(peerId:)` (policy + ledger),
`chatLocalCopySpaceStatus(peerId:)` and `chatLocalCopyBackfillStatus(peerId:)` and maps them with
`SoftgramChatLocalCopyPanel.viewData`. No new engine accessor was added in step D.

### 1.3 Writing
- Step D (no `confirmTitle`): every edit is applied with `SoftgramChatLocalCopyPanel.apply(_:to:)` to the latest
  policy (a local draft overlays the stored one so quick successive edits never start from a stale value) and written
  immediately with `engine.messages.setChatLocalCopyPolicy(peerId:policy:)`, only when the result differs from the
  base. A "Done" button dismisses. Writing the policy is what resumes a backfill paused for `limitReached`/`lowSpace`
  (step C2 manager rule) and clears a stale C1 space status (step C1 reconcile).
- Step E mode (`confirmTitle != nil`): edits stay in the draft; "Cancel" dismisses without writing and without calling
  `completion`; the confirm row writes the draft policy, then dismisses and calls `completion(policy)`.

### 1.4 Notice under the chat title
- Shown as a title accessory panel directly under the navigation bar (same slot as the pinned-message / invite-request
  bars) while `SoftgramChatLocalCopyPanel.notice(...)` is non-nil for the chat's peer. Text:
  - `.lowDeviceSpace`: "Not enough space on this device. History of this chat is not being saved."
  - `.sizeLimitReached`: "Not enough space: the local copy reached its size limit. History of this chat is not being saved."
  - plus a second line "Tap to change the limit."
- Tapping (or VoiceOver activation) opens the panel of 1.2. Nothing is erased, there is no auto-eviction.
- Precedence: it outranks the pinned message, request-in-progress, bot toast and invite-request bars (title context
  index 5, the highest); the report / add-contact bar and the peer-verification bar still win over it.
- It is not shown in scheduled-messages / pinned-list subjects, threads/topics, embedded or overlay chats, search
  title modes, or for restricted peers (the same rules as the other title panels).

## 2. API (declarations only)

```swift
public enum SoftgramChatLocalCopyPanel {
    public static let bytesPerGigabyte: Int64            // 1_073_741_824 (2^30)
    public static let defaultLimitBytes: Int64           // 5 * bytesPerGigabyte
    public static let limitPresetGigabytes: [Int64]      // [1, 2, 5, 10, 20, 50, 100]
    public static let maximumLimitGigabytes: Double      // 1_000_000

    public enum LimitType: Equatable, CaseIterable { case none, size, date }   // allCases in this order

    public struct KindRow: Equatable {
        public let kind: SoftgramChatLocalCopyAttachmentKind
        public let isSaved: Bool
        public let storedBytes: Int64
        public init(kind: SoftgramChatLocalCopyAttachmentKind, isSaved: Bool, storedBytes: Int64)
    }

    public enum BackfillState: Equatable {
        case notApplicable
        case waiting
        case running
        case paused(reason: SoftgramChatLocalCopyBackfillStatus.PauseReason?, until: Int32?)
        case complete
        case failed(lastError: String?)
    }

    public enum Notice: Equatable { case lowDeviceSpace, sizeLimitReached }

    public struct ViewData: Equatable {          // no public init; produced by viewData(...)
        public let mode: SoftgramChatLocalCopyMode
        public let limitType: LimitType
        public let limitBytes: Int64?
        public let limitDate: Int32?
        public let kinds: [KindRow]
        public let pinnedOverride: Bool
        public let totalBytes: Int64
        public let textBytes: Int64
        public let limitUsage: Double?
        public let backfill: BackfillState
        public let messagesCaptured: Int64?
        public let oldestTimestamp: Int32?
        public let canRestartBackfill: Bool
        public let notice: Notice?
    }

    public enum Edit: Equatable {
        case mode(SoftgramChatLocalCopyMode)
        case limitType(LimitType, fallbackBytes: Int64, fallbackDate: Int32)
        case limitBytes(Int64)
        case limitDate(Int32)
        case kind(SoftgramChatLocalCopyAttachmentKind, Bool)
        case pinnedOverride(Bool)
    }

    public static func peerCanHaveCopy(peerId: PeerId, accountPeerId: PeerId) -> Bool
    public static func limitType(_ limit: SoftgramChatLocalCopyLimit) -> LimitType
    public static func backfillState(mode: SoftgramChatLocalCopyMode, status: SoftgramChatLocalCopyBackfillStatus?) -> BackfillState
    public static func notice(policy: SoftgramChatLocalCopyPolicy, spaceStatus: SoftgramChatLocalCopySpaceStatus, backfill: SoftgramChatLocalCopyBackfillStatus?) -> Notice?
    public static func viewData(policy: SoftgramChatLocalCopyPolicy, ledger: SoftgramChatLocalCopyLedger, spaceStatus: SoftgramChatLocalCopySpaceStatus, backfill: SoftgramChatLocalCopyBackfillStatus?) -> ViewData
    public static func apply(_ edit: Edit, to policy: SoftgramChatLocalCopyPolicy) -> SoftgramChatLocalCopyPolicy
    public static func formatBytes(_ bytes: Int64) -> String
    public static func formatLimitGigabytes(_ bytes: Int64) -> String
    public static func parseLimitGigabytes(_ text: String) -> Int64?
}

// SettingsUI (UI factory, not unit-testable; for step E):
public func softgramChatLocalCopySettingsController(context: AccountContext, peerId: EnginePeer.Id, confirmTitle: String? = nil, completion: ((SoftgramChatLocalCopyPolicy) -> Void)? = nil) -> ViewController
public enum SoftgramChatLocalCopyStrings { ... }   // English literals; noticeText(_:), kindTitle(_:), backfillStatus(_:)
```

## 3. Mapping rules (`viewData`, `limitType`, `backfillState`)

- `mode` = `policy.mode` (off = `!enabled`; full = `enabled`; step K: no append-only mode).
- `limitType(.none) == .none`, `limitType(.bytes(_)) == .size` (also `.bytes(0)`), `limitType(.fromDate(_)) == .date`.
- `limitBytes` = the byte value only for a size limit (`.bytes(0)` gives `0`), else nil. `limitDate` = the timestamp
  only for a date limit (any Int32, including 0 or negative), else nil.
- `limitUsage` = `min(1, max(0, Double(ledger.totalBytes) / Double(limitBytes)))` only for a size limit with
  `limitBytes > 0`; nil otherwise (no limit, date limit, or `.bytes(0)`). Over the limit clamps to exactly 1.0.
- `kinds`: exactly 7 rows, one per `SoftgramChatLocalCopyAttachmentKind.allCases` in that order; `isSaved` =
  `policy.saves(kind:)`; `storedBytes` = `ledger.bytes(for:)` (0 when absent).
- `pinnedOverride` = `policy.pinnedOverride`. `totalBytes` = `ledger.totalBytes`; `textBytes` = `ledger.textBytes`.
- `backfill` = `backfillState(mode:status:)`:
  - mode not `.full` -> `.notApplicable` regardless of the status (also when a status exists and says running).
  - mode `.full` and status nil -> `.waiting`.
  - phase idle -> `.waiting`; running -> `.running`; paused -> `.paused(reason: status.pauseReason, until:
    status.pausedUntil)`; complete -> `.complete`; failed -> `.failed(lastError: status.lastError)`.
- `messagesCaptured` / `oldestTimestamp` = the status's values only when `backfill != .notApplicable` and a status is
  given; nil otherwise (`oldestTimestamp` stays nil when the status has none).
- `canRestartBackfill` = true for `.waiting`, `.paused`, `.complete`, `.failed`; false for `.notApplicable` and
  `.running`.
- `notice` = `notice(policy:spaceStatus:backfill:)` with the same arguments.
- `viewData` never mutates or reads anything else; equal inputs give equal outputs.

## 4. Notice decision (`notice`)

Inputs: the policy, the C1 space status (`SoftgramChatLocalCopySpaceStatus`, reason `lowDeviceSpace` /
`sizeLimitReached` / nil) and the optional C2 backfill status. Rules in order:
1. `policy.mode == .off` -> nil, whatever the statuses say.
2. Let `pause` = `backfill.pauseReason` only when `policy.mode == .full`, a status is given and its phase is `.paused`;
   otherwise nil. (A `lowSpace`/`limitReached` reason on a non-paused phase, is ignored; step K: there is no append-only mode.)
3. `spaceStatus.reason == .lowDeviceSpace` or `pause == .lowSpace` -> `.lowDeviceSpace`.
4. The policy's limit is a size limit (`.bytes(_)`, any value) and (`spaceStatus.reason == .sizeLimitReached` or
   `pause == .limitReached`) -> `.sizeLimitReached`. With no limit or a date limit a leftover size status shows nothing.
5. Otherwise nil. `floodWait` / `network` pauses never produce a notice. Low space wins over the size limit.

## 5. Edits (`apply`)

`apply` returns a copy of the policy with exactly the described fields changed; every other field is unchanged.
- `.mode(m)`: sets `policy.mode = m` (off clears `enabled`; full sets it). Limit, kinds and pinned are kept (switching never deletes or resets settings).
- `.limitType(t, fallbackBytes, fallbackDate)`: if `limitType(policy.limit) == t` the policy is returned unchanged (the
  current value is kept, fallbacks ignored). Otherwise: `.none` -> `.none`; `.size` -> `.bytes(fallbackBytes)` when
  `fallbackBytes > 0`, else `.bytes(defaultLimitBytes)`; `.date` -> `.fromDate(fallbackDate)` (any value accepted).
- `.limitBytes(b)`: `b > 0` -> `.bytes(b)` (switching to a size limit if needed); `b <= 0` -> unchanged.
- `.limitDate(d)`: `.fromDate(d)` (switching to a date limit if needed).
- `.kind(k, v)`: sets the toggle of kind `k` (photo -> savePhotos, video -> saveVideos, file -> saveFiles,
  voiceOrRoundVideo -> saveVoiceAndRoundVideo, audio -> saveAudio, stickerOrGif -> saveStickersAndGifs, other ->
  saveOther); afterwards `policy.saves(kind: k) == v`.
- `.pinnedOverride(v)`: sets `pinnedOverride`.
- Applying the same edit twice gives the same result as once (idempotent). No edit touches the ledger.

## 6. Formatting (locale independent; "." decimal separator; English unit names)

`formatBytes(_ bytes: Int64) -> String` (binary units, step 1024):
- negative counts as 0; `0` -> "0 B"; `1...1023` -> "<n> B" (e.g. "1023 B").
- otherwise the value in the largest unit of KB, MB, GB, TB where it is below 1024 after rounding (TB is the last
  unit; larger values stay in TB, e.g. 2048 TB -> "2048 TB").
- below 10 of the unit: rounded to one decimal, a ".0" is dropped ("1 KB" for 1024, "1.5 KB" for 1536, "9.9 MB");
  a value that rounds to 10.0 is printed as an integer ("10 KB" for 10_230 bytes).
- 10 and above: rounded to the nearest integer, halves away from zero ("15 MB", "1000 KB").
- a value that rounds up to 1024 of its unit moves to the next unit: 1_048_575 bytes -> "1 MB" (never "1024 KB").
- Examples: 1024 -> "1 KB"; 1536 -> "1.5 KB"; 1_048_576 -> "1 MB"; 5 * 2^30 -> "5 GB"; 1_610_612_736 -> "1.5 GB";
  `Int64.max` -> "8388608 TB".

`formatLimitGigabytes(_ bytes: Int64) -> String`: `bytes / 2^30` with at most two decimals, trailing zeros and a
trailing "." removed, then " GB": 5 * 2^30 -> "5 GB"; 1.5 GB -> "1.5 GB"; 0.25 GB -> "0.25 GB"; 0 or negative -> "0 GB";
1 byte -> "0 GB" (rounds to 0.00).

`parseLimitGigabytes(_ text: String) -> Int64?`:
- trims whitespace/newlines; an optional case-insensitive "gb" suffix (with or without a space before it) is removed;
  "," is treated as ".".
- the remainder must be non-empty, ASCII digits and at most one "." (so "1e3", "-1", "+2", "1.2.3", "abc", "" -> nil);
  "1." and ".5" are accepted as 1 and 0.5.
- the number must be > 0 and <= `maximumLimitGigabytes`; result = `round(number * 2^30)` bytes, nil if that is 0.
- Examples: "5" -> 5_368_709_120; " 1,5 gb " -> 1_610_612_736; "10GB" -> 10 * 2^30; "0" -> nil; "1000001" -> nil.

## 7. Eligibility (`peerCanHaveCopy`)

True exactly when `peerId != accountPeerId` and `peerId.namespace` is one of `Namespaces.Peer.CloudUser`,
`CloudGroup`, `CloudChannel`, `SecretChat`. Construct ids with `PeerId(namespace:id:)`, e.g.
`PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(5))` (see existing tests for the
id constructor they use). Other namespaces (e.g. `Namespaces.Peer.Empty`) -> false.

## 8. Fixtures

- Policies: `SoftgramChatLocalCopyPolicy(enabled:limit:savePhotos:...:pinnedOverride:)` or set `.mode`.
- Ledgers: `SoftgramChatLocalCopyLedger(textBytes:attachmentBytes:revision:)` with `[kind: bytes]` (non-positive
  entries are dropped by its init), or `adjust(...)`.
- Space status: `SoftgramChatLocalCopySpaceStatus(reason: .lowDeviceSpace / .sizeLimitReached / nil)` or `.none`.
- Backfill status: `SoftgramChatLocalCopyBackfillStatus` has only the implicit memberwise initializer (internal):
  with `@testable import TelegramCore` build it as
  `SoftgramChatLocalCopyBackfillStatus(phase:pauseReason:pausedUntil:beginningReached:oldestMessageId:oldestTimestamp:pagesFetched:messagesSeen:messagesCaptured:noProgressCount:lastError:)`
  (argument order as listed; types: Phase, PauseReason?, Int32?, Bool, MessageId?, Int32?, Int64, Int64, Int64, Int32,
  String?). Phases: idle, running, paused, complete, failed. Pause reasons: floodWait, lowSpace, limitReached, network.
- No Postbox, account or network is needed for any function in this contract.

## 9. Not unit-testable (UI wiring; verify by build and on the simulator)

- `SettingsUI/Sources/SoftgramChatLocalCopySettingsController.swift`: the ItemList screen (modal), presets sheet,
  custom input alert, date picker (start-of-day conversion), Done / Cancel / confirm flows.
- `TelegramUI/Sources/ChatInterfaceStateNavigationButtons.swift` (secondary right button),
  `Components/Chat/ChatNavigationButton` (`ChatNavigationButtonAction.softgramLocalCopySettings`),
  `Chat/ChatControllerNavigationButtonAction.swift` (dispatch), `Chat/ChatControllerSoftgramLocalCopy.swift`
  (notice subscription and opening the panel), `ChatSoftgramLocalCopyNoticeTitlePanelNode.swift` (the notice bar),
  `ChatInterfaceTitlePanelNodes.swift` (panel selection), `ChatPresentationInterfaceState`
  (`ChatTitlePanelContext.softgramLocalCopyNotice(String)`, index 5), `ChatController.swift` (disposable + start).
- If a test host for SettingsUI is ever wanted: an `ios_unit_test` in `submodules/SettingsUI` could construct the
  controller, but `PresentationStrings`/app bundle resources are not available in a test process, so prefer the
  TelegramCore functions above.

## 10. Known gaps (honest)

- Visuals were not verified (no simulator interaction in this session): button icon/size in the title capsule,
  panel layout, date picker behaviour, notice height in both themes.
- The button appears in every eligible chat (by design it is the way to enable a copy); its visual weight next to the
  avatar is unverified.
- Forum topics / reply threads show neither the button nor the notice (chat location is not the peer).
- The notice reflects C1/C2 state only; there is no free-space watcher (C2 gap), so a low-space notice clears only
  after a policy write, a restart, the next launch or a successful capture.
- Delete actions (step E) are not part of D; `confirmTitle`/`completion` exist but are unused.
