# Step K: a local copy is ON or OFF (append only removed)

User decision, 2026-12-08. Supersedes every mention of "append only" / "New Messages Only" in steps A, C1, C2, D, E, F, G, J
and the design doc ("User decisions" item 2). Those documents were amended; where they still disagree, this file wins.

## 1. The model

A chat's local copy is ON or OFF. There is no third state.

- ON = the former "full copy": new messages are captured (C1) AND the existing history is backfilled in the background
  (C2, resumable, persisted cursor), limits (none / size in bytes / from date), the seven attachment-kind toggles and the
  pinned override apply exactly as before.
- OFF = nothing more is saved. Everything already stored (records, attachments, ledger, backfill state) stays. The
  running walk stops at its next step.

## 2. Signatures (TelegramCore)

```swift
public enum SoftgramChatLocalCopyMode: Equatable { case off, full }          // full == ON; `.appendOnly` no longer exists
struct SoftgramChatLocalCopyPolicy {
    var enabled: Bool                                                         // unchanged
    // `backfillsHistory` is REMOVED (stored property, init parameter and setter).
    var mode: SoftgramChatLocalCopyMode { get set }                           // get: enabled ? .full : .off; set: enabled = (newValue == .full)
    init(enabled:limit:savePhotos:saveVideos:saveFiles:saveVoiceAndRoundVideo:saveAudio:saveStickersAndGifs:saveOther:pinnedOverride:)
}
SoftgramChatLocalCopyBackfillStore.policyChanged(transaction:peerId:from:to:)  // same signature; modes are off/full only
SoftgramDeleteForCompanion.effectivePolicy(_:)         // off -> .full (ON), ON unchanged (was off -> appendOnly)
SoftgramChatLocalCopyPanel.Edit.mode(SoftgramChatLocalCopyMode)                // unchanged case; the UI sends .full / .off
SoftgramChatLocalCopyPanel.BackfillState.notApplicable                         // now means only "copy is OFF"
```

Everything that read `mode == .full` keeps working; because every enabled copy is `.full`, "copy is not full"
(`copyNotFull` refusal of chat deletion, the backfill runner's "stopped") now means exactly "copy is OFF".

## 3. Migration of stored policies (no write needed)

Persistence keys and the item-cache entries are unchanged. The Codable payload still has the key `backfillsHistory`.

- Decode: `enabled` is read as before. `backfillsHistory` is validated when present (a non-Bool value still throws) and
  IGNORED. Hence `{enabled:true}` (old append only), `{enabled:true, backfillsHistory:false}` and
  `{enabled:true, backfillsHistory:true}` (old full) all decode to ON; `{enabled:false, ...}` and `{}` to OFF.
- Encode: `backfillsHistory` is still written, equal to `enabled`, so a downgrade to an older build reads ON as full copy
  and OFF as off. All other keys as before.
- No one-off migration pass and no lazy rewrite: the policy bytes are only rewritten by a normal `setPolicy`.
- A converted old append-only copy has a backfill state that is absent or `idle` (the old append-only transition reset any
  non-idle state to idle and never wrote one). The backfill manager treats `idle` and `running` as runnable for every
  peer whose policy decodes to ON, so it starts the history walk at the next launch / catalog wake-up without any write.
  (An old append-only copy that carries a leftover `complete`/`failed` state is not restarted automatically; the panel's
  "Restart History Download" row does it. Old code reset such states to idle on the switch, so this is not expected.)

## 4. Backfill start / stop rules (`policyChanged`)

`setPolicy` reads the previous mode (absent policy = OFF), writes the policy, then rewrites only the backfill state:

- to OFF: state unchanged; the manager cancels the runner, the runner stops at its next check. Nothing is deleted.
- to ON from OFF: absent or `idle` state stays as is (the manager starts it); `running`/`paused` keeps its cursor and gets
  `topRewalkPending = true`; `complete`/`failed` becomes `running` with the cursor cleared (walk again from the top,
  idempotent), `lastError` cleared, counters kept.
- ON to ON: nothing changes (the former appendOnly->full "fresh running" transition no longer exists).

`_internal_setChatLocalCopyPolicy` additionally sweeps a secret chat's local history when the new mode is ON (as it did for
full).

## 5. Panel (step D, amended)

- The Recording section is ONE switch "Local Copy" (on = `.full`, off = `.off`), footer: turning it off only stops saving.
  Everything else (limit rows, attachment toggles, pinned, storage, history rows, notice) is unchanged.
- `viewData.mode` is `.off` or `.full`; `backfill` is `.notApplicable` only while OFF; `canRestartBackfill` is false while
  OFF. `notice` returns nil while OFF, otherwise the rules of step D (the backfill pause reasons now apply to every ON copy).
- `apply(.mode(m))` writes `enabled = (m == .full)` and keeps limit, kinds and pinned override.

## 6. Chat-level "Delete for Companion" window (step J, reworked)

The window (`deleteSelector: true`, confirm title) opens showing the CURRENT settings, with no "keep as is" row and no way
to save nothing.

- `DeleteChoice`: `everything`, `sizeLimit`, `fromDate` (rows "Everything", "Size Limit", "From <date>").
  `deleteChoices()` is always all three. `defaultDeleteChoice(storedPolicy:)` = the choice of the stored limit
  (`.none` -> everything, `.bytes` -> sizeLimit, `.fromDate` -> fromDate); no copy yet = default policy = everything.
- `selectDeleteChoice(choice, draft:, storedPolicy:, fromDate:, now:)`: keeps the draft's kind toggles and pinned override;
  mode is always `.full`; everything -> `.none`; sizeLimit -> draft's `.bytes(v>0)`, else stored `.bytes(v>0)`, else
  `.bytes(defaultLimitBytes)`; fromDate -> `.fromDate(clampedFromDate(fromDate, now:))`. The screen passes the stored
  limit's date as `fromDate` when the stored limit is a date, else the default date (30 days back), then the picked date.
- On open the screen sets the draft to `selectDeleteChoice(defaultDeleteChoice(stored), draft: stored, ...)`, so confirming
  immediately turns the copy ON with the shown limit (for an existing copy that equals its current limit, GB and date).
- Below the selector: size row ("Maximum Size", only under Size Limit), the date picker row (only under From; the step J
  date-picker fix stays), attachment toggles, pinned override, storage and history sections.
- `validDeleteChoice`, `deleteLimitTypes(for:)` and `DeleteChoice.keepAsIs/downloadEverything/downloadFromDate` are gone.
- Confirm writes the draft (ON) and calls completion; the delete flow's `effectivePolicy` stays a safety net.

## 7. Other behaviour changes

- Message-level "Delete for Companion": a disabled copy is switched ON (full, so history backfill starts) instead of append
  only; an ON copy is untouched.
- Overview rows: `mode` is `.off`/`.full`; `isRecording == policy.enabled` as before.
- Chat deletion: `copyNotFull` refusal now only for an OFF copy; its text reads "The local copy of this chat is turned off."

## 8. Tests to expect (existing files, edited in step K)

Policy decode table (old append-only and full payloads both ON, flag written equal to `enabled`, malformed flag throws),
mode getter/setter with two states, transitions off->on / on->off / on->on, an ON peer with absent state is started by the
manager at launch, panel viewData/notice/apply with two modes, effectivePolicy off->ON. The selector functions of section 6
have no test file yet; a test agent should cover them from this contract.
