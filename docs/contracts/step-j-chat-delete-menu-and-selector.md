# Contract: chat deletion menu, secret-chat Delete for Companion, "what to keep" selector, date picker fix (step J, 2026-12-07)

Audience: an independent test author. Module TelegramCore (`@testable import TelegramCore`) for everything testable;
the menus and the screen are UI (not unit-testable; checked by reading and by the user in the simulator).

## 1. Chat deletion menus (top to bottom)

Applies to the three duplicated flows: `ChatListControllerImpl` (`deletePeerChat`, `maybeAskForPeerChatRemoval`),
`ChatListV2Screen` (`ChatListV2ScreenActionFlows.swift`, same two functions) and the profile's delete (it calls the chat list's
`maybeAskForPeerChatRemoval`). "Companion" rows appear only while `SoftgramDeleteChatForCompanionUI.isAvailable` (switch
`softgramDeleteForCompanionAvailability != .off`, installed settings builder, and `SoftgramDeleteChatForCompanion.canOffer`).

| Chat | Rows |
|---|---|
| Private non-bot cloud chat | Delete for me, Delete for <name>, Delete for Companion (unchanged) |
| Basic group / supergroup / channel, creator (can delete for all) | Delete for me (leave), Delete for all members/subscribers, Delete for Companion (NEW) |
| Group/channel, not creator | unchanged (leave only; no companion) |
| Bot | unchanged (no companion) |
| Secret chat | Delete for <name> (= for everyone), Delete for Companion (NEW). NO "Clear History", NO "Delete for me" |
| Ordinary chats | "Clear History" unchanged |

## 2. `SoftgramDeleteChatForCompanion` changes

- `canOffer(peerId:accountPeerId:)`: true for CloudUser, CloudGroup, CloudChannel and (NEW) SecretChat; false for the
  account's own peer and any other namespace (`Empty`...). Why it was cloud-only: the flow needs the server history walk (C2),
  the top cloud message id and a bounded server delete; none exists for secret chats. (UI additionally only called it inside
  the private-chat dialog.)
- `softgramRunDeleteChatForCompanion` for a secret peer (never calls `summary`):
  `.applyingPolicy` -> `.preservingCopy` -> `.copyComplete(topMessageId: nil)` -> (`serverDeleteEnabled == false`:
  `.previewFinished`, nothing deleted) else `.removingChat` -> executor `removeChat(peerId, expectedTopMessageId: nil, ...)`
  mapped: `.removed` -> `.completed`; `.historyChanged` -> `.failed(.historyKeptChanging)`; `.refused(p)` -> `.failed(.refused(p))`;
  `.failed(r)` -> `.failed(.removalFailed(reason: r))`; a removal signal that ends without a value ->
  `.failed(.removalFailed(...))`. The policy written is `effectivePolicy` (mode `.full`, other fields unchanged).
  Non-cloud, non-secret peers still emit exactly `[.failed(.notEligible)]` and never call the executor.
- Production executor for a secret peer: `preserveCopy` = `SoftgramSecretChatCopyPreservation.preserveAll`;
  `removeChat` = gate check (`disabledReason` when closed), then `remove(transaction, peerId)` (production: `_internal_removePeerChat(...
  deleteGloballyIfPossible: true)`, i.e. terminate with remote history removal, local clear, preserve-all again) and `.removed`.
  "Completed" = deleted locally and queued, as for message-level in secret chats.
- Changed existing tests: `SoftgramChatDeletionContractTests.testCanOfferNamespaces` (secret now true) and
  `testNotEligibleEmitsOnlyFailureWithoutCallingExecutor` (only `Empty`).

## 3. Selector (pure, `SoftgramChatLocalCopyPanel`)

**Reworked 2026-12-08 (step K; the earlier keepAsIs / downloadEverything / downloadFromDate version is gone).** The selector
is the LIMIT choice only; the copy is always turned ON by confirming; there is no "keep as is" and no "save nothing".

```swift
enum DeleteChoice { everything, sizeLimit, fromDate }                           // CaseIterable
static let datePickerMinimumTimestamp: Int32 = 1_376_438_400
static func hasActiveCopy(policy:) -> Bool                                      // mode != .off
static func deleteChoices() -> [DeleteChoice]                                   // always [everything, sizeLimit, fromDate]
static func deleteChoice(for: SoftgramChatLocalCopyLimit) -> DeleteChoice       // none -> everything, bytes -> sizeLimit, fromDate -> fromDate
static func defaultDeleteChoice(storedPolicy:) -> DeleteChoice                  // == deleteChoice(for: storedPolicy.limit)
static func selectDeleteChoice(_:draft:storedPolicy:fromDate:now:) -> SoftgramChatLocalCopyPolicy
static func startOfDay(_:calendar:) / clampedFromDate(_:now:calendar:) / defaultFromDate(now:calendar:)
```
(`validDeleteChoice` and `deleteLimitTypes` were removed.)

- Default (prefill): the choice matching the stored policy's limit, whether or not the copy is ON; a chat with no copy has
  the default policy (limit none) so `everything`. A stored size limit prefills `sizeLimit` with its GB; a stored date
  limit prefills `fromDate` with its date.
- `selectDeleteChoice`: keeps `draft`'s kind toggles and pinned override; the resulting mode is ALWAYS `.full`;
  `everything` -> limit `.none`; `sizeLimit` -> the draft's limit if it is `.bytes(v>0)`, else the stored policy's if
  `.bytes(v>0)`, else `.bytes(defaultLimitBytes)` (5 GB); `fromDate` -> `.fromDate(clampedFromDate(fromDate, now))`.
- `clampedFromDate`: start of the local day, not before the start of day of `datePickerMinimumTimestamp`, not after the
  start of today. `defaultFromDate(now)` = start of the day 30 days before `now`. A date limit means "from that day onward,
  inclusive" (`decideMessage`, unchanged).
- Existing public functions are unchanged.

Screen (`softgramChatLocalCopySettingsController(..., deleteSelector: Bool = false, ...)`; the chat-level builder installed in
`SharedAccountContext` passes `true`; message-level and the chat-info panel do not): with the selector the Recording section is
replaced by a "Save Before Deleting" section (rows Everything / Size Limit / From <date>; the From row shows the date); there
is no limit-type section; the "Maximum Size" row shows under Size Limit and the date picker row under From; attachment
toggles, pinned override, storage and history sections stay. The window opens with the current settings as they are.
Confirm writes the draft (mode ON); the flow then forces mode full. Fixtures: stored policy `Policy()` (off, limit none)
and `Policy(enabled: true)` (ON), with limits none / bytes / fromDate.

## 4. Date picker bug

Cause: `ItemListDatePickerItem` sets `datePicker.minimumDate = Date()` when `minDate` is nil, and the screen passed
`maxDate = now` and no `minDate`, so minimum == maximum == now: every earlier day and month was disabled, the month wheel
snapped back. Fix: pass `minDate = datePickerMinimumTimestamp` and `maxDate` = end of today. A tapped day is stored as its
local start of day (edit `.limitDate`), shown in the row, persisted by the usual draft/confirm path. The picker stays open
after a day tap (tap the date row to collapse); not auto-collapsed because the month wheel reports through the same callback.

## 5. Quick-settings path from chat info

`PeerInfoProfileItems` row "Local Copy Settings..." -> `interaction.openSoftgramLocalCopySettings` -> `PeerInfoScreen` pushes
`softgramChatLocalCopySettingsController(context:peerId:)` (immediate mode, one Local Copy switch (step K), Done icon). Read-only verification
only; nothing in this step changes it. The title notice still opens the same screen.
