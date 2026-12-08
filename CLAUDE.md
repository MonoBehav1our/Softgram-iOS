# CLAUDE.md

This file provides guidance to AI assistants when working with code in this repository. It holds what applies
anywhere in the codebase: building, testing, driving the simulators, and the rules any change can trip. Each
subsystem's own notes are in a `CLAUDE.md` beside its code, which Claude Code loads when files under that directory
are read; "Subsystem guides" below lists them. **Put a new subsystem's notes there, not here.**

## Softgram — current handoff

**LATEST (2026-12-08 ~04:00 MSK): read [docs/handoff-2026-12-08-overnight.md](docs/handoff-2026-12-08-overnight.md)
first.** It holds the current state, commands, user decisions for local copy v2 and the overnight plan; the notes
below are older history.

### Status — 2026-12-07 00:50 MSK, latest (stages 3–4 recorded)

Earlier notes stopped at stage 2; work continued on 2026-12-06 into stage 3 (archive inventory/cleanup/eviction)
and stage 4 (preserve-before-delete preparation and acknowledgement). Nothing is committed (95 changed/untracked
paths); preserve all of it. No build/test is running.

- Stage 4 app build initially FAILED (`/private/tmp/softgram-stage4-app-build.log`) with two TelegramUI errors in
  `ChatControllerOpenMessageContextMenu.swift`. Fixed: `statusController` is now `ViewController?` (the
  `OverlayStatusController(...)` initializer is a function; its class is private), and the available-actions call passes
  `message._asMessage()`. Rebuild PASSED, exit 0, 90.8 s (mostly cached), no errors; log
  `/private/tmp/softgram-stage4-app-verified.log`, artifact `bazel-bin/Telegram/Telegram.ipa`. `git diff --check` clean.
- Tests: stage-3 full `--suite sync` passed 14/14 (`softgram-stage3-final-sync.log`); stage-4 targeted gate passed for
  `TelegramCoreTests` and `TelegramCoreTestsLeanSyncCore` (`softgram-stage4-targeted-final.log`). The later stage-3
  release-gate sync run (`softgram-stage3-release-gate-sync.log`) has NO result: it was cancelled at 12/14. No full sync
  suite has been run over the stage-4 sources; the app-build fix touched only TelegramUI.
- Stage 4 present: `SoftgramDeletionPreparation.swift` (copy, free-space check, directory fsync, one atomic commit of
  archive/status/outbox, cancel only before commit), `ShadowDeletionTracking.swift` (operation IDs, per-batch progress,
  exact-copy acknowledgement), 14 preparation tests. The preserve-and-delete action remains DISABLED.
- Stage 4 still open: crash recovery of interrupted prepare/publish; revalidation before each batch and pinning against
  cleanup/eviction; old+Lean executor tests for lost response/restart/duplicate acknowledgement; persistent
  pending/failed/confirmed UI; all visual verification. See `docs/shadow-storage-deletion-confirmation.md`.
- **Stage 4 code complete and verified by tests (2026-12-07 ~02:05 MSK).** Full Make.py `--suite sync` PASSED, exit 0,
  14/14 targets; `TelegramCoreTests` 2,153 tests / 236 skipped / 0 failures (1843 s), `TelegramCoreTestsLeanSyncCore`
  2,153 tests / 8 skipped / 0 failures (2084 s). Log `/private/tmp/softgram-stage4-full-sync.log`. Final app build
  PASSED (`/private/tmp/softgram-stage4-app-final.log`, 581 s); `git diff --check` clean.
  Added this round: `State/SoftgramDeletionRecovery.swift` (prepare journal `shadow.prepare.v1`, crash recovery that
  only removes journaled paths of never-committed operations, fail-closed on a damaged journal), pinning of in-flight
  preparations, eviction blocked while a journal is unresolved, pending/failed display with "n of m confirmed";
  tests `SoftgramShadowDeletionExecutorTests` (10, old + Lean executor), `SoftgramDeletionRecoveryTests` (11),
  `SoftgramArchiveEvictionTests` (6), +5 P0 in `SoftgramShadowDeletionPreparationTests`, `AutomaticOfflinePolicyTests` (8).
  Still NOT done for stage 4: preserve-and-delete UI stays disabled (`#if false` in `ChatControllerAdminBanUsers.swift`);
  no visual verification; no real-crash/real-server test of `prepareShadowDeletion`; a failed operation has no
  dismiss/retry action. Next: user's manual simulator check, then decide whether to enable the action for text only.
- **NEW DIRECTION (user, 2026-12-07): per-chat local copies.** Full spec in
  [docs/shadow-storage-local-copies-design.md](docs/shadow-storage-local-copies-design.md); it replaces the earlier
  stage 5/6 sketches (generations per deleted chat, global limit); the Settings submenu is KEPT. Summary: per-chat "Keep
  downloaded" with limit type (none/GB/from date), attachment-type toggles, pinned override and size breakdown in a
  chat-window panel; three delete actions (me / everyone / companion = download per copy settings, then revoke-delete);
  one continuous copy per peer appended to when a chat is restarted; a Shadow Storage TAB between Chats and Search
  listing all copies; Shadow Storage in Settings shrinks to two switches. Work started 2026-12-07 night with the user
  asleep: step A (policy model, persistence, size ledger, tests) and a read-only UI investigation
  (`docs/shadow-storage-tab-ui-investigation.md`). Open questions are listed in the design doc/chat; defaults apply.
- **Local copies, step A DONE (2026-12-07).** `State/SoftgramChatLocalCopyPolicy.swift` (policy, limit, kind toggles,
  pinned override, pure `decideAttachment`, per-peer size ledger, Postbox item-cache collection `-3`, keys
  `shadow.copy.v1.{policy,ledger,catalog}.<peer>`; NOT collection -1, which archive inventory counts) plus four
  `TelegramEngine.Messages` accessors; `SoftgramChatLocalCopyPolicyTests` 13/13 on both targets (targeted only; full sync not
  rerun). Untested: `classify(_:)` mappings for real media, live toggle sequences. Ledger is fed by the FUTURE backfill.
  Assumed: date limit skips only attachments of older messages (text still kept); new copies default to disabled,
  all kinds on except sticker/GIF. UI investigation: `docs/shadow-storage-tab-ui-investigation.md` (tab needs edits in
  both `addRootControllers`/`updateRootControllers`; use a dedicated light list, not ChatListNode; read-only chat
  subject is the riskiest piece; chat-level delete exists in 3 duplicated flows). Next: step B (standalone list module,
  tab behind a flag) once the user answers the open questions.
- **Overnight plan (user asleep, 2026-12-07; user authorised agents, will review in the morning).** Strictly sequential,
  ONE agent runs Bazel at a time: B tabs/settings (running) → B2 policy: message-level date limit (text too) + classify
  tests → C backfill coordinator (off / append-only / full, one continuous copy per peer, ledger, low-space state,
  secret chats too) → D chat quick-settings panel + alert under title → E delete-for-companion for MESSAGES (reuse stage 4,
  policy-aware) → F chat-level delete, remove the old GLOBAL limit (the Settings submenu STAYS and gets a total + per-chat size overview), read-only viewer. Rules: targeted tests per step,
  one full `--suite sync` at the end, app build at the end of UI steps, no commit/push/install, keep the new server-side
  "delete for companion" action behind the disabled flag until the user has seen it in the simulator.
- **Step B DONE (2026-12-07 ~04:00 MSK):** tab settings (`SoftgramSettings.TabVisibility`, keys `Softgram.HideShadowStorageTab` /
  `HideContactsTab` / `HideCallsTab`; defaults: Shadow Storage shown, Contacts+Calls hidden, also for existing installs),
  Settings "Tabs" section + "Shadow Storage" row (old capture screen row renamed "Shadow Storage Settings"),
  `SettingsUI/Sources/ShadowStorageTabController.swift` (ItemListController list of peers with copies + deleted-chat
  snapshots), tab wired in `TelegramRootController`/`ApplicationContext` live. `SoftgramTabSettingsTests` 7/7 on both
  targets; app build PASSED (`/private/tmp/softgram-tabs-app-build.log`, 610 s). Visuals unverified; tapping a row opens
  the normal chat (read-only viewer = step F). Trailing-whitespace in ApplicationContext.swift fixed by the main agent.
- **Independent contract tests DONE for steps A and B (2026-12-07):** `SoftgramChatLocalCopyPolicyContractTests` 187/187 and
  `SoftgramTabSettingsContractTests` 65/65 on both targets, 0 failures (contracts in `docs/contracts/`). B2 done: date
  limit applies to text too (`decideMessage`). Known gaps (contract): `adjustLedger` without `adjust`, negative date/bytes
  built directly, corrupt policy bytes (Postbox asserts), public engine accessors untested (no TelegramEngine fixture),
  Calls-tab combination has no unit seam. One accidental isolation leak (one test line) noted.
- **Step C1 DONE in code (2026-12-07):** capture of new messages into a continuous per-peer copy (`State/SoftgramChatLocalCopy{Store,Capture,Media}.swift`,
  records `shadow.copy.v1.msg.<peer>.<ns>.<id>` in collection -3, attachments under `<mediaBox.basePath>-shadow-copy/`; hooks in
  StateReplay+Messages/Finalize, Holes, HistoryViewStateValidation, ApplyUpdateMessage, DeferredCloudIds, ManagedSecretChatOutgoingOperations;
  secret chats captured via the same hooks, media copied with requireEncryption:false = no vault). Policy has `backfillsHistory` + `mode`.
  Regression of 9 existing classes passed (327 tests per target, 0 failures); capture itself has NO tests yet: independent contract tests
  in progress (contract `docs/contracts/step-c1-chat-local-copy-capture.md`). Known gaps: no backfill (C2), no UI, pin state only at capture,
  scheduled msgs/thumbnails/reply targets not captured, `unavailable` attachments retried only via `retryChatLocalCopyAttachments`,
  captures also fire on hole fills (copy may contain older scrolled-to messages), media copy/bind path never executed in a test.
- **C1 contract tests (2026-12-07 ~04:25):** `SoftgramChatLocalCopyCaptureContractTests` 151/151 on both targets after two defect fixes
  (author id kept via new additive `Transaction.getMessageAuthorId` in Postbox; edit refresh with saved attachments now compares original
  descriptors and keeps attachment state). Regression 478 tests per target, 0 failures. Gaps: hole-fill/applyUpdateMessage/deferred-id/
  secret-outgoing hooks only covered via shared replay path; pinning vs old cleanup/eviction untested; media copy/bind covered only
  through seams. **C2 (full-history backfill, Opus agent) started**; will write `docs/contracts/step-c2-chat-local-copy-backfill.md` and
  end with an app build (`/private/tmp/softgram-c2-app-build.log`). Then: independent tests for C2, D (chat panel), E, F.
- **PAUSED 04:27 MSK 2026-12-07 on the user's request to protect the usage quota (15% left, reset ~05:32).** Nothing is running; C2
  agent was stopped while only reading (no partial files). A one-shot session cron (05:39 MSK) resumes with C2 → independent C2 tests
  → D → E → F → full sync + app build. If the session was closed, resume manually from "Then: independent tests for C2, D, E, F".
- **Testing protocol (user, 2026-12-07):** independent test agents write the tests from a prose contract
  (`docs/contracts/<step>.md`) WITHOUT seeing the implementation; implementers write the contract, not the tests. Full
  rules in the design doc, section "Testing protocol". Retrofit for stage 4 and step A still to do.
- Ghost Mode "online blip / last seen set to the send time" is CLOSED as not fixable client-side (the server stamps
  last seen on send). Do not pursue it again: delaying/simulating network trouble, notification replies and toggling the
  "Last Seen" privacy around a send were considered and dropped by the user. Existing mitigation stays: automatic offline
  after sends, plus an own-presence observer in `Account.swift` and `AutomaticOfflinePolicyTests`
  (added 2026-12-07; 8 tests passed on both targets, observer behaviour on device unverified).
- Not started: stage 5 (whole deleted chats), stage 6 (secret sessions). Do not begin without the user's instruction.
- UI/frame verification and signed-device checks have never been done; XcodeBuildMCP interaction tools were not exposed.
  Do not replace the user's installed app. Helper model override: see AGENTS.md.

### Verified continuation — 2026-12-06 14:07 MSK, latest

User granted Full access and requested continuation. The permission blocker below is resolved.
The original helper retained its old sandbox; a fresh economical Luna helper inherited Full access
and completed the required sequential verification. No build/test remains active from this continuation.

- Exact full Make.py `--suite sync` PASSED, shell exit 0: **14/14 Bazel targets passed**,
  elapsed 2066.887 s. Log `/private/tmp/softgram-stage2-granted-sync.log`.
- `TelegramCoreTests`: 2,079 tests, 236 skipped, zero failures.
  `TelegramCoreTestsLeanSyncCore`: 2,079 tests, 8 skipped, zero failures.
- Final simulator debug app build of the latest sources PASSED, exit 0, 488.116 s.
  Log `/private/tmp/softgram-stage2-app-verified.log`; artifact `bazel-bin/Telegram/Telegram.ipa`.
  This supersedes the earlier intermediate-build limitation.
- `git diff --check` PASSED. No implementation changes were necessary during this continuation.
  All existing modified/untracked work is preserved. No app installation/replacement, user-data cleanup,
  device-snapshot update, commit or push was performed.
- UI/frame verification is still outstanding: XcodeBuildMCP interaction tools are not exposed in
  this session. Per the simulator instructions, hand interactive checks to the user rather than
  using blocked fallbacks or replacing the user's installed app. Build/tests do not verify visuals.

Next: visually verify the stage-2 archive/edit-history/attachment/local-removal UI with the fresh
simulator build, following the installation/data and recording rules. The stage-2 implementation and
known boundaries described below remain applicable. Do not begin stage 3 or enable unfinished
destructive paths without the user's next scope instruction. No need to rerun green suites without
new changes or failures.

### Resume — 2026-12-06 12:10 MSK, latest status

User requested continuation from the handoff. Stage 2 scope remains unchanged. The prior full suite
has no successful final result: its log stopped at 12:04:18 at 12/14 targets; both Swift target
logs contain `test.exited_prematurely`. At 12:07:53, `kill -0` confirmed Make PID 9765 and Bazel
client PID 9809 no longer existed. Do not treat the older running-status note below as current.

The exact Make.py sync command was retried after confirming those clients had ended. It failed
before testing: shell exit 1, Bazel exit 36, output base
`/Users/stassuleymanov/Library/Caches/bazel/_bazel_stassuleymanov/bd5daca9823e35ce64e3f85a6115cdd8`
“must be readable and writable.” Log: `/private/tmp/softgram-stage2-resume-sync.log`.
This session has restricted workspace-write access; escalation is unavailable. No final app build
was launched because the full suite has not passed. No source changes, installs, commits or data
cleanup were performed. `git diff --check` passed on resume.

Next: resume the exact full sync command below with write access to the existing Bazel cache,
collect actual test results, then run the specified final app build and UI/frame validation.
Preserve all existing modified/untracked work. Stage 2 is not verified complete.

### Handoff — 2026-12-06 12:01 MSK, latest

**User requested a handoff now. Stop new implementation in this session.** Preserve every modified/untracked file.
The current authorized task is stage 2 only: ordinary deleted/edit message archive, attachments and local deletion.
Do not silently begin stages 3–6. The user explicitly asks for economical multi-agent work: persistent operational
instructions are in [AGENTS.md, Multi-agent work and quota economy](AGENTS.md#multi-agent-work-and-quota-economy-explicit-user-preference).
Do not use the expensive main model to poll long checks or repeatedly report counters.

**Important: one full sync suite is STILL RUNNING. Do not start a duplicate.**

- Command (already launched):
  `python3 build-system/Make/Make.py --overrideXcodeVersion --cacheDir "/Volumes/SATA SSD/telegram-bazel-cache" test --configurationPath build-system/local-configuration.json --xcodeManagedCodesigning --suite sync`
- Log: `/private/tmp/softgram-stage2-full-sync.log`.
- Bazel invocation: `59616d9c-833d-4811-b612-e4ce075f9392`.
- Owner was the Luna helper `/root/revision_suppression`; its unified exec session is `95181`.
  The helper ended monitoring on the handoff request but left the command running. Tool-session access may not
  transfer to a new agent; inspect the log and OS processes rather than launching a replacement.
- At 12:01 MSK: Make.py Python PID **9765**, Bazel client PID **9809**, server PID **5339**.
  Both full Swift targets were actually executing, about five minutes into testing; Bazel showed `12 / 14 tests`.
  No final suite outcome existed and no failure had been seen. The suite initially waited normally for the app-build
  lock; that app build has finished. PIDs/status are time-sensitive: recheck once on resume.
- The planned FOLLOW-UP app build was CANCELLED BEFORE LAUNCH at the handoff request. The helper is not supposed
  to start it after the suite. A new agent must collect the suite outcome and explicitly continue the sequence.

**Verified stage-2 results so far:**

- Final targeted gate PASSED: **62 tests across 16 classes, zero failures, exit 0**; Bazel elapsed 83.371 s,
  test action 13.9 s. Log `/private/tmp/softgram-stage2-targeted-final.log`; detailed log under
  `/private/tmp/softgram-sync-validation-testlogs/submodules/TelegramCore/TelegramCoreTests/test.log`.
  This covers metadata/replies, legacy records, edit detection, nested/inline resources, local removal and late
  capture, availability/failing restore, resource lengths, suppression and renewed resource credentials.
- An early stage-2 simulator app build PASSED (518.0 s, shell exit 0), log
  `/private/tmp/softgram-stage2-debug-build.log`. A later build also PASSED (625.966 s, shell exit 0), log
  `/private/tmp/softgram-stage2-debug-final.log`; session52874 was collected and closed. **That build started before
  the last media-content normalization changes, so do not claim its IPA matches all final sources.** Rebuild after
  the full suite. Existing `bazel-bin/Telegram/Telegram.ipa` is an intermediate artifact, not final verification.
- The earlier 59-test run had one flaky assertion checking an asynchronous purge too early. The test now checks
  immediate storage suspension and waits for physical removal; the final 62-test gate passed.
- `git diff --check` was clean before this documentation update; run it once after editing handoff/docs.
- No installed user app was replaced; no login/session data, device snapshot or device IPA was changed. No commit,
  reset, cleanup of user files or push was performed. Branch remains master, one pre-existing commit ahead of origin.

**Implementation map for stage 2:**

- `State/SoftgramMessageArchive.swift`: backward-compatible optional presentation metadata/media descriptors;
  independently identified `SoftgramMessageRevision` snapshots; text/formatting/media edit detection with owning
  Postbox on every production edit path; pending notification capture receives Postbox; read-only synthetic message
  reconstruction with UTF-16 entity-offset correction; capture-aware local revision removal and all-generation
  cleanup references; validated archive attachment preparation APIs.
- New `State/SoftgramArchiveMessageMetadata.swift`: entities, authors/peers, forwarding, grouping, supported
  reply/quote attributes, shallow available reply text and referenced inline media metadata. Protected/restricted/
  ephemeral reply targets are excluded. Rich text with unsupported embedded media is marked incomplete.
- `State/SoftgramShadowMedia.swift`: one publication path for deleted messages and a specific revision; matching
  attempt/record checks prevent late capture from resurrecting deleted copies. Nested and inline media capture,
  known-length checks, conservative missing-reference flags, repeated-deletion generation retention, generation-only
  restoration, and explicit unavailable result if opening cannot restore the saved resource. Live IDs are never used
  as fallback for old attachments. Inline restoration is separate from loading large revision attachments.
- New helpers: `SoftgramArchiveMediaResources.swift` (recursive resource graph),
  `SoftgramArchiveResourceSizes.swift` (known lengths/conflicts), `SoftgramArchiveWebpage.swift` (safe preview copies),
  `SoftgramArchiveMediaContent.swift` (authored comparison without renewable credentials),
  `SoftgramRevisionSuppression.swift` (removed-version fingerprints; later distinct edits still allowed).
- Edit callers changed in `HistoryViewStateValidation.swift`, `Holes.swift`, `StoredMessageConfirmation.swift`,
  `Sync/StateReplay+Messages.swift`. The core validation-store helper now explicitly receives Postbox too.
- `TelegramUI/Sources/ChatHistoryEntriesForView.swift`: rebuilds archived entries through saved metadata.
  `Chat/ChatControllerOpenMessageContextMenu.swift`: reactive formatted edit history, saved attachment opening,
  local-history removal and history access from deleted messages. `ChatController.swift`: archived taps use the
  validated standalone archive path rather than looking up a live version.
- New test classes: `SoftgramArchiveStage2Tests`, `SoftgramArchiveMessageMetadataTests`,
  `SoftgramArchiveMediaResourcesTests`, `SoftgramArchiveResourceSizesTests`, `SoftgramArchiveWebpageTests`,
  `SoftgramArchiveInlineMediaTests`, `SoftgramArchiveMediaContentTests`, `SoftgramArchiveRemovalTests`,
  `SoftgramArchiveAvailabilityTests`, `SoftgramRevisionSuppressionTests`.
- README and `docs/state-sync.md` describe the actual behavior/limits. Do not discard existing stage-1 and older work.

**Next exact actions on resume:**

1. Read the running suite's log and check PID state. Let one cheap monitor collect its final exit/result and actual
   counts/skips/failures; no expensive polling, no duplicate full suite. If it failed, fix the concrete failure first.
2. If the suite passed, run the final simulator app build for the latest sources (it is not running now):

```sh
build-input/bazel-9.2.0-darwin-arm64 build //Telegram:Telegram --keep_going \
  --//Telegram:disableProvisioningProfiles --features=swift.use_global_module_cache \
  --verbose_failures --remote_cache_async --define=buildNumber=10000 \
  "--disk_cache=/Volumes/SATA SSD/telegram-bazel-cache" -c dbg \
  --ios_multi_cpus=sim_arm64 --watchos_cpus=arm64_32 \
  '--@build_bazel_rules_swift//swift:copt="-j"' \
  '--@build_bazel_rules_swift//swift:copt="8"' --define=wr_engine_jsc=1 \
  > /private/tmp/softgram-stage2-app-verified.log 2>&1
```

3. Record its actual result, `git diff --check`, and visual verification status. Keep unfinished destructive UI disabled.
   No XcodeBuildMCP interaction tools were exposed in this session, so **UI/frame validation has NOT been done**.
   Follow AGENTS/CLAUDE simulator rules; do not replace the user's default simulator app to work around missing tools.
4. Review the remaining limitations below before calling stage 2 complete. Do not begin stage 3 without the user's
   next scope instruction. If new code changes, repeat only the checks actually required by those changes.

**Known boundaries / unfinished work:** Cached ordinary image/file and simple webpage resources are preserved;
missing remote resources are not automatically downloaded. Unsupported rich-page/story resources are marked
incomplete. This is not a guaranteed full-fidelity durable copy for remote deletion. Crash-orphan reconciliation and
interrupted-capture lifecycle are not finished. Stage-3 inventory must account for every edit-media generation,
legacy/orphaned records and pending attempts; limits/eviction are still incomplete. Stages 4–6 (safe preserve-before-
delete, whole deleted chats, secret sessions) remain disabled/incomplete. No secret-vault expansion was done.

**Build/tool cautions:** Make.py ignores `--bazelArguments`; separate-root test isolation must use direct Bazel plus
an explicit `--symlink_prefix`. Final targeted runs used `/private/tmp/softgram-sync-validation-bazel` with shared
`"/Volumes/SATA SSD/telegram-bazel-cache"`; main full suite uses the normal Library/Caches root. `bazel-bin/out/testlogs` links can point
to the latest build configuration, so prefer the command log/actual output base when locating live test logs.
Only about **28 GiB** were free at handoff; avoid creating more duplicate caches. Logs under `/private/tmp` may not
survive a reboot; absence of a log is not proof of success.

### Earlier verified stage-1 results (historical)

**Verified continuation result, 2026-12-06:** Build/test stabilization succeeded. No active build or test
was left running. The app was NOT installed over the user's existing app. Visual/frame verification and signed-device
push behavior remain unverified; XcodeBuildMCP interaction tools are not exposed in this session.

- Full debug simulator app build PASSED, shell exit 0, 1516.855 s. Fresh artifact:
  `bazel-bin/Telegram/Telegram.ipa` (714 MB); log `/private/tmp/softgram-debug-build.log`.
- All 12 Lean/runtime targets PASSED in the first full sync invocation
  `08eeaa5d-0747-4777-8608-af1bb3190170` (2452.7 s). That run's two Swift targets failed test compilation;
  the test-call errors were subsequently fixed. The long ModelLeanTests/HistoryWorldTests compilation finished.
- Both full Swift targets PASSED after the fixes, without a test filter, in an isolated Bazel root:
  `TelegramCoreTests`: 2051 tests, 236 skipped, zero failures, Bazel 2057.4 s;
  `TelegramCoreTestsLeanSyncCore`: 2051 tests, 8 skipped, zero failures, Bazel 2262.7 s.
  Combined invocation elapsed 2287.205 s, `Executed 2 out of 2 tests: 2 tests pass`.
  Log `/private/tmp/softgram-sync-validation-full-swift.log`; detailed logs under
  `/private/tmp/softgram-sync-validation-testlogs/submodules/TelegramCore/`.
  This covers the full sync suite's targets across the recorded runs; no single final invocation of `--suite sync`
  was rerun after the fixes. Lean sources were not changed during this continuation.
- Targeted gate before the full Swift runs: 40 tests across six classes, zero failures.
  Logs `/private/tmp/softgram-sync-validation-six-classes.log` and `.test.log`.
- `git diff --check` PASSED. All prior modified/untracked work is preserved. No commit/push was made.

**Fixes in this continuation:** corrected missing fixture text arguments in SoftgramDeletedChatSnapshotsTests and
`peerId:` labels in SoftgramSnapshotMessageCodecTests; changed TelegramCoreTestRunner from unavailable iOS 26.5 to
installed 27.2 (27.3 is also installed). NotificationService now passes Postbox to the public deletion archive helper,
so captioned/captionless incoming/outgoing files are captured before later cache cleanup; the regression checks bytes
restored after forced purge. Staging-directory failure now clears only its matching mediaCaptureId and retains an
incomplete snapshot (three regression tests). ShadowDeletionStatus now explicitly encodes fixed-width Int64 progress
and string state for Postbox, avoiding both Int and single-value enum traps (two coding tests). Real messages are
archived BEFORE push-preview restoration in notification, pending restoration, received-deletion confirmation and
both replay paths, preventing temporary messages from erasing isNotificationPreview. New tests also verify full
message precedence. State-sync documentation was updated.

**Build command caveats:** Make.py's global `--bazelArguments` is declared but ignored. Do not rely on it to isolate
output symlinks. The helper used direct Bazel with `--output_user_root=/private/tmp/softgram-sync-validation-bazel`
and `--symlink_prefix=/private/tmp/softgram-sync-validation-`; the four main output symlinks were restored to the
original Library/Caches root after the first Make.py attempt. Full app build through Make.py failed analysis because
extension provisioning profiles are absent; direct Bazel succeeded with `--//Telegram:disableProvisioningProfiles`
and the same debug simulator/cache/Swift/configuration flags printed by Make.py. No build-helper source was changed.

**Next:** continue the agreed sequence below with ordinary deleted/edit archive completeness, attachments and local
copy deletion; do not assume the whole Shadow Storage feature is done. Visual verification of the inherited UI still
needs an interactive simulator session. Keep unfinished destructive UI disabled and preserve existing archive data.

**Latest quota preference:** user explicitly requests a cheap subagent for monitoring long builds/tests while the
main model waits silently; do not poll or send repetitive progress updates from the main model. This was done with
`gpt-6-luna`, low reasoning, for the remaining build/full-test monitoring. Use one narrow implementation/review helper
where useful; do not expand unfinished subsystems in parallel.

### Earlier access and stopped-session notes (historical)

**Access restored, 2026-12-06:** User enabled Full access after the failed attempt below.
The same sync suite now runs successfully past Bazel startup (invocation
`08eeaa5d-0747-4777-8608-af1bb3190170`); final results pending. The access blocker below is historical.

**Resume attempt, 2026-12-06 (new session):** Read the handoff and inspected the modified checkout.
Re-ran the exact mandatory sync command below. It exited before compilation: Bazel exit 36,
`Output base directory '/Users/stassuleymanov/Library/Caches/bazel/_bazel_stassuleymanov/bd5daca9823e35ce64e3f85a6115cdd8' must be readable and writable.`
This session has workspace-write access, not the Full access described by the previous session;
sandbox escalation is unavailable. No Swift test result or app build was obtained. No implementation
was changed, and the known notification deletion defect remains unfixed. Resume with build/tests
in a session that can access the existing Bazel cache; preserve the sequential order below.


The user explicitly requested stopping now to conserve quota and handing off to new agents. No implementation
should continue in the stopped session. Preserve all modified/untracked files; do not reset or discard prototypes.

**Resume in this order:** (1) build and test the current checkout, fix failures; (2) finish ordinary deleted-message
and edit archive with attachments and local deletion; (3) finish storage inventory, per-chat cleanup and oldest-first
limit eviction; (4) finish safe preserve-before-delete messages with progress/acknowledgement; (5) whole deleted chats,
full history/media capture and resumed conversations; (6) secret sessions and lifecycle. Do not expand subsystems in
parallel before stabilizing the existing code. Keep destructive unfinished UI disabled. README now lists current and
planned features before concise technical instructions. Full local mirroring of all chats was discussed only, not
authorized as an additional implementation requirement.

**Latest preferences override earlier notes:** the user does NOT require separate encryption at rest for secret-chat
archives. Do not spend more effort expanding the custom vault; assess a simpler storage integration without discarding
existing data or weakening existing app-level protection. The user authorizes the orchestrator to choose smaller
subagent models/effort to conserve quota. Prefer one narrow helper rather than three expansive implementation agents.
Last helper was gpt-6.2-sol / medium, read-only review, and has finished.

**Real verification:** Full access now works. Started the mandatory sync suite with the command below; it successfully
compiled dependencies and checked axioms (1085 theorems using standard axioms). It was deliberately interrupted with
SIGINT at the user's stop request, before Swift test results, so it has NOT passed or failed on code. Bazel returned 8
because of interruption. Make.py exited; no active build was left running. Previously reported sandbox/network blocks
are historical, not the current blocker. Cache should retain completed work. Resume the same command:

```sh
python3 build-system/Make/Make.py --overrideXcodeVersion --cacheDir "/Volumes/SATA SSD/telegram-bazel-cache" \
 test --configurationPath build-system/local-configuration.json --xcodeManagedCodesigning --suite sync
```

Run the app debug build afterward and visual frame validation per AGENTS.md. Do not replace the user's installed
app without respecting the simulator/data instructions. No full build, XCTest success or visual verification exists.

**Last concrete changes/findings:** `ChatHistoryEntriesForView.swift` clamps persisted completedCount before dropFirst
to avoid crashing on negative progress. This UI change is not verified by the sync suite. Pending push snapshots are
protected during bulk cleanup; outgoing edit capture and tests were added in the preceding work. `git diff --check`
was clean before this handoff. One known unfixed defect from read-only review: NotificationService.swift .deleteMessage
calls `_internal_softgramArchiveNotifiedDeletions(transaction:ids:)` without Postbox, then purges media. That helper
calls `softgramArchiveReceivedDeletions` with default nil postbox, so capture is not scheduled and media-only messages
are skipped. Minimal next fix: optional Postbox parameter on the public helper, pass stateManager.postbox from the
notification deletion transaction, then test ordering/capture before purge. Do this after the interrupted build is stopped.

Older progress notes below describe partial code and unresolved risks, not completed features. Especially preserve
the warnings about missing full inventory/eviction, history completeness, attributes, pending cleanup, media races and
disabled preserve-delete/secret/deleted-chat switches. Full access enables checking these; syntax parsing is insufficient.

Latest user direction (2026-12-06): proceed sequentially, starting with build/tests of the existing changes before
adding functionality. The user no longer requires separate at-rest encryption for saved secret chats; do not spend
further work expanding the custom vault solely for that requirement. Preserve existing work until its migration is
understood. The user authorizes choosing smaller subagent models and reasoning levels to conserve quota. Full access
now works: the sync suite started successfully; record its actual result before declaring it passed.

### Paused mid-implementation: Shadow Storage

**Later progress, 2026-12-06:** Changes remain uncommitted and the feature is incomplete. The secret archive now
uses AES-GCM records bound to the session and a Keychain key; `SoftgramSecretMediaVault.swift`,
`SoftgramSecretMediaCapture.swift` and `SoftgramSecretMediaCoordinator.swift` add encrypted chunked media capture
without plaintext staging. The screen lists encrypted secret sessions returned by `softgramSecretStorageStats`;
the secret switch remains disabled. No complete incoming/outgoing/delete lifecycle, media types, streaming player,
missing-file download, usage accounting, session cleanup or legacy plaintext migration exists. Review transaction
rollback, capture/delete/read races and Keychain failure; text attributes are still incomplete. Native crypto smoke
tests passed, but project build and XCTest have not run.

Ordinary archive media restore now uses isolated resource IDs and a serial queue; cleanup must not touch the live
resource. Previously restored common-cache copies may remain. Filesystem/Postbox deletion is not crash-atomic;
orphan cleanup and low-disk restore errors remain. `SoftgramArchiveEviction.swift` implements and tests an
oldest-first planner but is not connected: inventory excludes secret/deleted-chat generations and old unindexed
records, and pending/capture pinning, revalidation, filesystem cleanup, warnings and triggers must be completed.

Deleted-chat work adds a limited text codec retaining supported attributes and peer mentions, local-history snapshot
and revalidation, and `SoftgramLocalHistoryPreparation.swift` to fill known main history holes. It is not complete:
unknown server/thread history, attachments, progress UI, server confirmation, resuming a chat, generation accounting
and pinning are missing. It is not wired to destructive UI. The preserve-and-delete action remains disabled.
Notification-preview bulk cleanup now skips pending deletions; a test was added. Outgoing text edit history is captured
with matching direction; a test was added. The README documents current versus planned functionality.

The batch-mode Bazel retry bypassed localhost but could not resolve `bcr.bazel.build`; ordinary mode could not write
the Bazel output root. User switched to Full access, but the currently running session did not acquire it. User plans
to reload the session before tests. Recheck permissions and run the full sync suite, app build and visual verification;
do not infer correctness from syntax checks. Three collaborating agents were stopped to conserve the user's quota.

The user explicitly stopped all agents mid-work because usage limits were exhausted. Preserve all uncommitted and
untracked files. This is an interrupted intermediate state, not a finished feature or a verified build. Before
continuing, inspect `git status`, the actual code and the notes below; do not enable either disabled switch or the
preserve-and-delete action until their complete behavior and safety are verified.

- **Deleted chats:** `State/SoftgramDeletedChatSnapshots.swift` contains a separate generation/catalog store and
  engine observation/removal; `ShadowStorageController.swift` has a conditional text-only snapshot viewer. Nothing
  automatically creates a complete snapshot before deleting a chat. `State/SoftgramSnapshotMessageCodec.swift` is
  an interrupted, unverified narrow text-only codec; its tests are also unverified. It rejects media and several
  message attributes. See `docs/shadow-storage-deleted-chat-pipeline.md` for missing history-hole, thread, media,
  disk-space and deletion-acknowledgement work. The UI was not visually checked.
- **Secret chats:** `State/SoftgramSecretChatArchive.swift`, `ShadowSavedSecretChatController.swift`, and their
  tests remain unfinished. The prior plaintext helper has since been replaced by the encrypted path described in
  the later-progress note above. Normal Postbox may be unencrypted (`AppDelegate.swift` sets
  `forceEncryptionIfNoSet: false`), so never write secret content to its ordinary archive. Secret lifecycle,
  media and safe enablement remain incomplete. The unavailable switch defaults to false.
- **Media:** `SoftgramArchivedMessage` now has capture IDs and optional storage generations;
  `SoftgramShadowMedia.swift` stages each capture separately and cleanup targets a generation. These changes and
  tests have not been built or run. The previously noted missing `generation:` argument was corrected in the secret
  path; recheck it in the full build. Review crash recovery,
  orphan files, resource completeness and capture/deletion races before relying on this code.
- **Other gaps:** automatic storage-limit eviction and full accounting remain absent; preserve-before-delete accepts
  text only and its UI remains disabled. No full-history/media capture or verified server acknowledgement is ready
  for destructive actions. The prior compiler warnings in `ChatControllerAdminBanUsers.swift` were addressed with
  the unfinished action under `#if false`.
- **Verification:** `git diff --check` passed at the pause. Earlier Swift syntax parsing passed, but agents were
  interrupted during subsequent edits; parsing does not type-check. No recent Bazel tests, full build, simulator
  visual checks or device checks passed: sandbox Bazel cannot bind localhost and CoreSimulatorService is inaccessible.
  Run the appropriate sync suite and build in an environment with access before treating changes as working. Do not
  assume the interrupted code compiles. Do not push or overwrite the user's existing work.

This repository is the user's Telegram-iOS fork, **Softgram**. The user primarily runs builds in Xcode on an iOS
Simulator and asks for subagents for substantial or explicitly delegated work. Follow the user's latest instructions.
The rest of this file contains inherited Telegram project guidance; prefer the local configuration described here for
this fork. Do not copy real API credentials into logs, commits, or replies.

- Main workspace: `~/Desktop/Softgram/Softgram-iOS`. Display name is Softgram and bundle ID is `com.softgram.ios`.
  Preserve local work. `git status --short --branch` currently shows commit `290ff3101b` one commit ahead of
  `origin/master`. Its push failed because the sandbox could not resolve GitHub. Verify the current state before
  retrying. Do not push without the user's authorization.
- Simulator builds use Xcode 27.2 with `--overrideXcodeVersion`, `build-system/local-configuration.json`,
  `--xcodeManagedCodesigning` and no provisioning profiles. The generated Xcode project uses `xcodeproj.bazelrc`.
  Share Extension was enabled and the user confirmed it appears in the simulator share sheet. Notification Content,
  Notification Service and Broadcast Upload were added to the same selection, but their build and runtime have not
  been confirmed. User generally runs the Xcode build and supplies errors. Do not assume simulator access or replace
  an installed app without considering its data.
- A separate device snapshot and build script exist at `~/Desktop/Softgram/Softgram-Device`; its unsigned
  `Softgram.ipa` was installed with SideStore. It is an independent snapshot, not automatically synchronized with
  main. Keep the existing IPA, simulator configuration, caches and current icons intact unless asked to change them.
  That IPA excludes app extensions. A paid Apple developer account is planned for properly signed device features.
  SideStore had an independent Device Reachability/LocalDevVPN failure; don't diagnose its install errors as a missing
  bundle ID without evidence.
- The repo was partly deleted during iCloud confusion. Missing files were recovered from Trash and Git; all 14
  top-level submodule commits were restored. Preserve recovered uncommitted changes. Some original submodule-local
  changes may not have been recoverable. The intentionally removed Telegram alternate icons are replaced by four
  Softgram icons. `tools/ascii-icon-studio.html` generates their assets.

### Softgram implementation map

- Settings and defaults: `submodules/SettingsUI/Sources/SoftgramSettingsController.swift` and
  `submodules/TelegramCore/Sources/SoftgramSettings.swift`. Features include ad hiding, hiding All Chats,
  bubble tails, timestamp seconds, profile metadata, call confirmation, rear camera, double-tap edit and chat swipe
  options. Do not implement the previously deferred mention/reply notification toggle unless asked.
- Ghost Mode covers read receipts, stories, online/typing, automatic offline, read on actions, and a 30-second
  scheduled send for text and media. It has a main-screen control and a temporary story-view prompt. Preserve these
  behaviours and user's chosen UX. The 30-second sending/online behaviour has had unresolved real-device reports.
- Local deleted/edit history: `submodules/TelegramCore/Sources/State/SoftgramMessageArchive.swift`,
  `StateReplay+Messages.swift`, `Telegram/NotificationService/Sources/NotificationService.swift`,
  `submodules/TelegramUI/Sources/ChatHistoryEntriesForView.swift`, and
  `Chat/ChatControllerOpenMessageContextMenu.swift`. Push snapshots were added before the latest commit, but
  end-to-end push/deletion was not validated on a signed device. Push can contain only preview text.
- Chat navigation, search, folder and header animations live across `submodules/ChatListUI` and
  `submodules/TelegramUI/Components/ChatList` and `NavigationBarComponent`. Compare against established native
  Telegram behaviours before touching transitions. Respect the user's existing UI choices.

### Review findings to investigate when asked

Future experiment (requires working signed-device push notifications and a developer account): when a message push
arrives, try fetching and preserving the full message before it is deleted, falling back to the notification preview
when the fetch loses the race. Consider optional media downloads and storage limits. Verify on two accounts that the
background fetch neither marks messages read nor exposes the account as online; push delivery, background runtime and
the server retaining the message are not guaranteed. Do not treat this as implemented or validated.

### Shadow Storage — agreed design, partially implemented

The user wants an optional Shadow Storage section under Softgram settings. Store deleted messages, edit history,
deleted chats and secret chats under separate switches. Secret chat storage includes disappearing and protected
content; disabling it retains prior copies, and enabling it should capture all still-available content. Manual
deletion of a saved copy must suppress re-saving that same content. Secret sessions remain separate. Default limit
5 GB; slider 1, 2, 5, 10, 20, 50, 100 GB, Unlimited, and manual GB input. Show usage per chat, automatically evict
oldest saved messages when the configured limit is reached, explain this in settings, and warn when space is low.
Per-chat management includes deleting its saved history, removing entries older than a chosen date, and removing
attachments while retaining text. Clear all requires a confirmation with gray Delete on the left and blue Keep on
the right. Physically insufficient disk space must stop a preserve-and-delete operation before any server deletion.

Where Telegram permits deletion for everyone, offer Delete for Everyone (no local copy) and Delete for [peer]
(preserve a complete local copy first, show download progress, then request deletion for everyone). Show pending
until actual server confirmation; failures must not look successful. Mixed selections ignore existing local copies
and explain that in the confirmation. Already deleted copies offer Delete local copy. Deleted chats appear in Shadow
Storage; if the conversation resumes, new messages appear in the ordinary chat with a permanent boundary before the
old deleted history, which remains independently manageable in Shadow Storage. Where global deletion is not allowed,
retain the ordinary leave action with a local copy. Preserve the user's explicit intent across the supported chat types.

This is not yet a complete feature. The current work includes partial image and file preservation for already
downloaded resources and a prototype for tracking deletion RPC outcomes; neither has been validated end to end.
Media can remain incomplete, automatic eviction and complete storage accounting are absent, and deleted-chat and
secret-chat switches do not yet implement the full design. The preserve-before-delete path currently accepts only
text. Its indexed accounting rejects unreadable media and overflow, but cannot account for all legacy or orphaned
files. Captured-media completeness is conservatively retained as incomplete until the expected resources can be
verified. See `docs/shadow-storage-deletion-confirmation.md` for the required acknowledgement semantics. Never enable
the preserve-and-delete UI until the full copy and real server acknowledgement are reliable. Screenshot restrictions and notification in secret
chats were changed in code, but need visual/device verification. Sync tests could not start in the sandbox: Bazel
cannot bind its localhost port; CoreSimulatorService is also inaccessible.

The user requested review of Softgram changes only, no new features, removal or change of feature intent. Findings
below are code-review observations, not all reproduced; verify before modifying. Review baseline is `4334a025cf`
and review included `290ff3101b`.

1. Deleted archive accepts incoming messages only and requires nonempty text. Media without captions and outgoing
   deletions are not preserved. `SoftgramMessageArchive.swift:155`.
2. `ChatHistoryEntriesForView.swift` limits visible archives with `.suffix(80)`; older entries within the loaded
   range may never appear.
3. Push snapshots require a supported `loc-key`, retain at most 200 for two days, and store notification body as
   message text without distinguishing an incomplete preview. Missing local peer during restoration can drop the
   snapshot permanently. Check notification service and archive together, including deletion updates and offline sync.
4. A message edited in the same second as its original timestamp can lose its first revision on sync paths using
   strict timestamp comparison. Investigate stale update handling before allowing equal timestamps.
5. Ghost scheduled send can bypass “Mark as Read on Send or Reaction”. Automatic Offline also suppresses online while
   the separate online toggle is off; confirm intended interaction before altering it.
6. Softgram settings and switch accessibility actions have hard-coded English. A locked switch's VoiceOver activation
   may bypass its lock; this is a hypothesis requiring an accessibility test.

Run targeted checks and the inherited sync suite when the affected code requires it. Record concrete failures and
environment restrictions. Do not claim compilation, simulator visuals, signed push or SideStore installation were
verified without observing them.

## Build

The app is built using Bazel via the `Make.py` wrapper. There is no selective per-module build — the only supported invocation builds the full `Telegram/Telegram` target.

**Command:**

```sh
python3 build-system/Make/Make.py --overrideXcodeVersion \
 --cacheDir "/Volumes/SATA SSD/telegram-bazel-cache" \
 build \
 --configurationPath build-system/appstore-configuration.json \
 --gitCodesigningRepository git@gitlab.com:peter-iakovlev/fastlanematch.git \
 --gitCodesigningType development --gitCodesigningUseCurrent --buildNumber=1 --configuration=debug_sim_arm64
```

Add `--continueOnError` after `build` (forwards to bazel's `--keep_going`) when verifying changes that may surface errors in many files at once — it lets the full set of errors land in one pass instead of stopping at the first failing target.

The build needs `TELEGRAM_CODESIGNING_GIT_PASSWORD` in the environment. It is set in `~/.zshrc` but Claude Code's bash tool does NOT source shell config by default. Prefix build commands with `source ~/.zshrc 2>/dev/null;` to pick it up.

**Running tests.** `Make.py test` runs Bazel tests (same config + codesigning as `build`, forced `debug_sim_arm64`), iOS
and host (macOS) tests in one bazel run that builds only tests and runs every one even after another failed. With no
option it runs every test of the workspace (`--suite all`: `//...` but what `.bazelignore` leaves out, vendored trees
with Bazel files of their own and symlinked second copies of packages; wildcards skip `manual` tests), about 80 minutes
on a warm cache, 40 of them `ComposerHarnessTests`.
`--suite sync` runs state sync's: both TelegramCore targets (old path and Lean core path), the Lean
core's proofs (which every app build checks too) and `#guard`s and the Lean runtime's tests, about 30
minutes, mostly the two TelegramCore targets side by side. **Every change to state sync or the Lean core runs it**
(`Sources/State/`, `TelegramCore/SyncCore/`, `Tests/StateSync/`, `third-party/lean-runtime/`); no CI job does. The suites
are `TEST_SUITES` in `Make.py`; a suite runs four tests at a time (`TEST_SUITE_JOBS`), since more at once timed tests
out and filled the disk, and those tagged `exclusive` (timed checks that broke beside other tests) alone after the rest.
`--target <label>` runs one test instead (or one package's, `//<package>:all`); repeated, it runs several side by
side in one bazel run, e.g.:

```sh
source ~/.zshrc 2>/dev/null; python3 build-system/Make/Make.py --overrideXcodeVersion --cacheDir "/Volumes/SATA SSD/telegram-bazel-cache" \
 test --configurationPath build-system/appstore-configuration.json \
 --gitCodesigningRepository git@gitlab.com:peter-iakovlev/fastlanematch.git \
 --gitCodesigningType development --gitCodesigningUseCurrent --target //submodules/TextFormat:TextFormatTests
```

An `ios_unit_test` here needs an `ios_test_runner` pinned to a real device/OS (e.g. `iPhone 17` / `26.5`) — the default runner picks an invalid device and the test process exits 15.

**A failing iOS test run must not sit in `simctl diagnose`** for up to 10 minutes after its last test:
`MODULE.bazel` patches xctestrunner so that it does not (why, and what the patch changes:
`build-system/bazel-patches/CLAUDE.md`). **If a failing run still
stalls after its `Test Suite … failed` line:** `pgrep -fl "simctl diagnose"`. A hit means the patch is not in effect;
killing that process is safe (it only collects logs) and the run returns at once with its real result. Scripts that call
xcodebuild themselves pass `-collect-test-diagnostics never`, as two arguments.

Pure C++ units have host `cc_test`s that bypass Make.py entirely (macOS build, no codesigning):
`./build-input/bazel-9.2.0-darwin-arm64 test //submodules/TgVoipWebrtc:broadcast_audio_core_test --test_output=all`
(likewise `:mtproto_dtls_transport_test`, the AV1 ones `:svt_av1_encoder_test`, `:av1_round_trip_test`,
`:av1_videotoolbox_decoder_test`, `:av1_platform_factories_test`, `:av1_send_codec_test`, `:av1_encoder_fallback_test`, the 1:1 call's
`:video_stats_log_test`, the debug playout recording's `:call_playout_recorder_test` (`TG_CALL_PLAYOUT_WAV=1`), the iOS camera capturer's frame rotation `:camera_frame_rotation_test`, group AV1's
`:group_video_payload_types_test`, `:av1_top_stream_encoder_test`, `:av1_top_layer_factory_test`,
`:group_av1_decision_test` and
`//third-party/svt-av1:svt_av1_api_test`, and outside tgcalls `//third-party/libprisma:SyntaxHighlighterTests` and
`//third-party/webrtc:neteq_normal_test`, NetEq in our WebRTC fork, whose header gives the ASan flags it needs; Opus
DRED in group calls: `//third-party/opus:opus_dred_smoke_test`, `//third-party/webrtc:opus_dred_encoder_test`,
`:opus_dred_decoder_test`, `:neteq_dred_test`, `//submodules/TgVoipWebrtc:group_opus_dred_test` (and
`:group_opus_dred_unavailable_test`, the same against a build without DRED; libopus is built without its neural
weights, which these read from the blob `//third-party/opus:opus_dnn_weights`), and the quality report
`bazel run //third-party/webrtc:opus_dred_quality`, design `docs/superpowers/specs/2026-11-26-opus-dred-group-calls-design.md`). The
tgcalls ones follow a plain `CHECK_TRUE` + `main()` pattern, are listed
explicitly in `submodules/TgVoipWebrtc/BUILD` (group sources are not globbed), and must be added to the
`exclude:` list in `tgcalls/Package.swift` so SwiftPM does not compile their `main()`. The first run compiles
WebRTC for the host (~2.5 min); later runs take seconds. The binary is version-stamped and
arch-suffixed (`bazel-9.2.0-darwin-arm64`), not the bare `bazel-8.4.2` the tgcalls CLAUDE.md names; `versions.json`
is the single pin.

Host `swift_test`s run the same way (`… bazel-9.2.0-darwin-arm64 test //submodules/MetalEngine:MetalPipelineCacheTests`; one test
via `--test_filter=MetalPipelineCacheTests/<name>`, comma lists are not supported): `MetalPipelineCacheTests` (runs
on the Mac's GPU), `//submodules/MTProtoRustEngine:MTProtoRustEngineMappingTests`,
`//submodules/UrlWhitelist:UrlWhitelistTests`, `//submodules/MosaicLayout:MosaicLayoutTests` (the album mosaic engine),
`//third-party/widget-sandbox:WidgetSandboxIntlTests`,
`//submodules/TelegramUI/Components/Chat/ChatInputDictationEngine:ChatInputDictationEngineTests` (tinyasr + tinylid with
their real models: the dictation's language choice, coordinator and replayed clips),
`//submodules/TelegramUI/Components/StreamingTextReveal:StreamingTextRevealTests` (the streamed-message reveal pace),
`//Tests/WatchAppModel:WatchAppModelTests` (the embedded watch app's message model, `Telegram/CLAUDE.md`),
`//submodules/TelegramUI/Components/ChatList/ChatListV2Model:ChatListV2ModelTests` (chat list v2's rules),
`//submodules/TelegramUI/Components/MediaEditor/StoryCaptionsModel:StoryCaptionsModelTests` (story captions' phrasing and wrapping),
`//submodules/TelegramAudio:AudioSessionConcurrencyPolicyTests` (the concurrent audio session's policy).

**App-side `ios_unit_test` targets**, each run via `--target` (what each one pins, and what app code can and cannot do
in a test process: [`docs/app-unit-tests.md`](docs/app-unit-tests.md)): `//submodules/TextFormat:TextFormatTests`,
`//submodules/Postbox:PostboxTests` (add new Postbox regression tests under `submodules/Postbox/Tests/`),
`//submodules/TelegramCallsUI:TelegramCallsUITests`, `//submodules/TelegramVoip:TelegramVoipTests`,
`//submodules/TelegramAudio:TelegramAudioTests`,
`//submodules/TelegramUI/Components/Chat/ChatTextInputPanelNode:ChatTextInputPanelNodeTests`,
`//submodules/TelegramUI/Components/Chat/ChatMessageTextBubbleContentNode:ChatMessageTextBubbleContentNodeTests`,
`//submodules/TelegramUI/Components/PeerInfo/PeerInfoPaneNode:PeerInfoPaneNodeTests`,
`//submodules/TelegramUI/Components/PeerInfo/ProfileModel:ProfileModelTests`,
`//submodules/TelegramUI/Components/PeerInfo/ProfileMotion:ProfileMotionTests`,
`//Telegram/NotificationService:NotificationServiceTests`, `//Telegram:IntentsExtensionTests`,
`//Telegram:WidgetExtensionTests`,
`//submodules/TelegramUI/Components/Chat/EditableTokenListNode:EditableTokenListNodeTests`,
`//submodules/PeerAvatarGalleryUI:PeerAvatarGalleryUITests`, `//submodules/GalleryUI:GalleryUITests`,
`//submodules/MediaPlayer:UniversalMediaPlayerTests`,
`//submodules/UndoUI:UndoUITests`, `//submodules/SearchBarNode:SearchBarNodeTests`,
`//submodules/AttachmentUI:AttachmentUITests`,
`//submodules/WebUI:WebUITests`,
`//submodules/UrlHandling:UrlHandlingTests`,
`//submodules/ListSectionHeaderNode:ListSectionHeaderNodeTests`,
`//submodules/ShareItems:ShareItemsTests`,
`//submodules/ContactsPeerItem:ContactsPeerItemTests`,
`//submodules/ContactListUI:ContactListUITests`,
`//submodules/PeerInfoUI:PeerInfoUITests`,
`//submodules/TelegramUI/Components/ChatControllerInteraction:ChatControllerInteractionTests`,
`//submodules/ReactionSelectionNode:ReactionContextGeometryTests`,
`//submodules/TelegramUI/Components/ContextControllerImpl:ContextControllerImplTests`,
`//submodules/PasswordSetupUI:PasswordSetupUITests`,
`//submodules/ItemListUI:ItemListUITests`,
`//submodules/ItemListPeerActionItem:ItemListPeerActionItemTests`,
`//submodules/LegacyMediaPickerUI:LegacyMediaPickerUITests`,
`//submodules/TelegramUI/Components/ChatTitleView:ChatTitleViewTests`,
`//submodules/TelegramUI/Components/Chat/ChatEmptyNode:ChatEmptyNodeTests`,
`//submodules/TelegramUI/Components/Chat/ChatHistoryListViewBackend:ChatHistoryListViewBackendTests`,
`//submodules/TelegramUI/Components/InteractiveTextComponent:InteractiveTextComponentTests`,
`//submodules/TelegramUI/Components/Chat/ChatSendStarsScreen:ChatSendStarsScreenTests`,
`//submodules/TelegramUI/Components/Stories/StoryContainerScreen:StoryContainerScreenTests`,
`//submodules/TelegramUI/Components/PeerAllowedReactionsScreen:PeerAllowedReactionsScreenTests`,
`//submodules/TelegramUI/Components/PeerInfo/PeerInfoRatingComponent:PeerInfoRatingComponentTests`,
`//submodules/TelegramUI/Components/LegacyMessageInputPanel:LegacyMessageInputPanelTests`,
`//submodules/TelegramUI/Components/VideoMessageCameraScreen:VideoMessageCameraScreenTests`,
`//submodules/TelegramUI/Components/EntityKeyboard:EntityKeyboardTests`,
`//submodules/TelegramUI/Components/MediaGrid:MediaGridAccessibilityTests`,
`//submodules/SparseItemGrid:SparseItemGridTests`,
`//submodules/TelegramUI/Components/DCTMultiAnimationRendererImpl:DCTMultiAnimationRendererImplTests`,
`//submodules/TelegramPresentationData:TelegramPresentationDataTests`,
`//submodules/TranslateUI:TranslateUITests`,
`//submodules/TelegramUI/Components/TextProcessingScreen:TextProcessingScreenTests`,
`//submodules/TelegramUI/Components/ShareScreen:ShareScreenTests`,
`//submodules/TelegramUI/Components/Chat/ChatCompanion:ChatCompanionTests`,
`//submodules/TelegramUI/Components/GlassBackgroundComponent:GlassBackgroundComponentTests`,
`//submodules/TelegramUI/Components/Chat/ChatSideListPanel:ChatSideListPanelTests`,
`//submodules/TelegramUI/Components/PeerInfo/AccountPeerContextItem:AccountPeerContextItemTests`,
`//submodules/TelegramUI/Components/Stories/StoryFooterPanelComponent:StoryFooterPanelComponentTests`,
`//submodules/TelegramUI/Components/MediaScrubberComponent:MediaScrubberComponentTests`,
`//submodules/TelegramUI/Components/ChatList/ChatListV2ListHost:ChatListV2ListHostTests`,
`//submodules/TelegramUI/Components/MotionBake:MotionBakeTests` (a layer subtree recorded onto a flight: the chat list's and
News's headers),
`//submodules/TelegramUI/Components/ListViewItemCoreListHost:ListViewItemCoreListHostTests`,
`//submodules/MtProtoKit:MtProtoKitTests` (also `swift test` in `submodules/MtProtoKit` on macOS), and the targets the
subsystem guides name. `PresentationStrings` cannot be built in a test process (it asserts without the app bundle's
`PresentationStrings.data`), so keep a decision under test strings-free. The RichTextEditor SwiftPM package keeps its
own suite (`swift test` / `Scripts/iostest.sh`). Most modules still have no tests.

### Verification runs: minutes, and no release build for compiler crashes

A change is verified with the debug build and the tests, not with a local `release_sim_arm64`, `-Osize`/WMO or
`release_arm64` build whose only purpose is to catch a release-only compiler crash (such as the SimplifyCFG one
below): CI's release build catches those, and a local one costs 15-25 minutes. Build release locally when the change
is itself release-only: the framework export lists (a new extension, app library or framework; `Telegram/CLAUDE.md`),
per-module `-O` code or anything measured at release optimization (size, timing), or a signed build for a device.
Gates are sized to finish in minutes (seed counts of hundreds, not thousands; a 20-run loop only for an ordering
change), and anything that needs no iOS runs natively on the Mac.

### Updating the running simulator after a rebuild (whole-`.app` copy)

`simctl install` will NOT replace an already-installed app when the build number is unchanged (installd keeps a hard-link cache), so a rebuilt binary silently doesn't take effect. **Preferred fix: copy the whole freshly-built `.app` over the installed bundle in place.** This is more robust than swapping only the `Frameworks/TelegramUIFramework` binary (no risk of app↔framework version skew), and it preserves the account/login because the **data container is a separate path** (`.../data/Containers/Data/Application/<uuid>/`, keyed by bundle id) — only the **bundle** container is replaced, and the install-DB entry stays valid since the path + bundle id are unchanged.

```sh
K3=4483DD69-685A-4FE1-89BE-65F992C271F2   # iPhone 18 Pro K3 (use the dedicated K-sims, not the shared default)
# K1=03A7DA9C-1832-49B8-9858-2F54F2FB5A04, K2=E643A78E-DB62-4DA4-9F54-BD0836F434AF (both iPhone 18 Pro).
BUNDLE=ph.telegra.Telegraph
# Fresh build output: go through `bazel-bin`, which bazel repoints at the LAST build's configuration.
# Never `find` under `bazel-out`: it keeps every configuration ever built, so `… | head -1` can return a
# stale *device* archive, which copies fine and then refuses to launch ("request was denied by service
# delegate (SBMainWorkspace)"); `lipo -archs` can't tell device from simulator arm64.
# Source the .ipa, never `Telegram_archive-root/` (see below): the .ipa is rewritten every build.
STAGE=$(mktemp -d)
unzip -q -o bazel-bin/Telegram/Telegram.ipa -d "$STAGE"
SRC="$STAGE/Payload/Telegram.app"
DEST="$(xcrun simctl get_app_container "$K3" "$BUNDLE" app)"   # installed bundle path
# GUARD before the destructive rm: never rm the installed app unless SRC actually resolved,
# or a failed cp leaves the sim with NO app installed (relaunch then fails).
[ -x "$SRC/Telegram" ] || { echo "no fresh bundle at SRC=$SRC — aborting"; exit 1; }
xcrun simctl terminate "$K3" "$BUNDLE" 2>/dev/null            # terminate before replacing the running binary
rm -rf "$DEST" && cp -Rp "$SRC" "$DEST"                        # replace bundle in place; data container untouched
rm -rf "$STAGE"   # every staging left behind keeps ~580 MB in $TMPDIR
xcrun simctl launch "$K3" "$BUNDLE"
```

The sim ignores code signing, so the unsigned bundle runs fine.

**`Telegram_archive-root/` goes stale silently — do not install from it.** It is written by the
Make.py wrapper's post-build packaging, which re-runs only when the packaging action is not a cache hit, so after an
incremental build it still holds a PREVIOUS build's binaries while `bazel-bin/Telegram/Telegram.ipa` is rewritten.
Nothing shows it: bazel stamps `Jan 1 1980` on everything there (mtime is useless), and the stale bundle launches and
behaves normally, as older code than the source you are reading. If you ever do copy from archive-root, verify first:
`md5 -q .../Telegram_archive-root/Payload/Telegram.app/Frameworks/TelegramUIFramework.framework/TelegramUIFramework`
against the same path unzipped out of the `.ipa`, and treat a mismatch as stale.

(The older framework-only `cp` of `TelegramUIFramework` still works and is faster, but prefer the
whole-`.app` copy to avoid version skew.)

### Driving the simulator UI: use the Xcode MCP server

**XcodeBuildMCP is configured for this project** (`~/.claude.json` → `projects["…/telegram-ios"].mcpServers.XcodeBuildMCP`, run as `npx -y xcodebuildmcp@latest mcp`). Its tools appear as `mcp__XcodeBuildMCP__*` and are the way to **interact with** a running simulator — screenshots, `describe_ui` accessibility dumps, taps/swipes/typing, log capture. Reach for it whenever a change needs verification that a build alone can't give: flipping a Debug Settings flag, opening a chat, scrolling a list, checking that something rendered.

Do **not** fall back to `cliclick` / `osascript` / `screencapture -R` for this. Those need macOS Accessibility and Screen Recording privileges that the terminal running Claude Code does not have (`cliclick` reports "Accessibility privileges not enabled"; `screencapture -R` fails with "could not create image from rect"), and with several K-sims booted at once there is no way to identify the right Simulator window anyway. `xcrun simctl io <udid> screenshot` **does** work without extra privileges and is fine for a passive look, but it cannot drive anything.

If the `mcp__XcodeBuildMCP__*` tools are absent from a session's tool list (the server can be configured without its tools being exposed), say so and hand the interactive checks to the user rather than attempting the privilege-blocked fallbacks.

**Simulators get slow with time and need periodic restarts.** After hours of use (installs, test runs, recordings) a
simulator's input path slows down: on 2026-11-16 every axe event on K2 took about a second, so a scripted 60 Hz drag
arrived as one move per second and a "fling" as a slow drag, while nothing on screen looked wrong. Restart it
(`xcrun simctl shutdown <udid>; xcrun simctl boot <udid>`, after checking that nobody is using it) before gesture or
timing checks and whenever a single `axe touch` takes more than a fraction of a second (`time axe touch …`), and read a
gesture check's recorded frames, not only where the content came to rest.

### Streaming a connected device's log

Telegram's log files (app and call logs) live in the app group container, which `xcrun devicectl device copy from`
cannot read (it allows only `Library`, `Documents` and `tmp`). A debug build launched with `TG_LOG_TO_CONSOLE=1` prints
the app log and the calls' WebRTC log to stdout instead, which `devicectl` streams:
`xcrun devicectl device process launch --console --terminate-existing --device <udid> -e '{"TG_LOG_TO_CONSOLE":"1"}'
ph.telegra.Telegraph > log.txt` (debug builds only: `AppDelegate`, `installConsoleCallLogSinkIfRequested`).

### Visual features and animations: verify from recorded frames

Any visual change, and always an animated one, is verified by recording the simulator and reading its frames, not by
a green build: [`AGENTS.md`](AGENTS.md), "Visual features and animations" (`simctl io recordVideo`, then
`tools/animation_sheet.py` for labelled frame sheets, per-frame numbers and per-element tracks in points).

**Never animate a text view's size.** A text that changes inside an animated update gets its new bounds at once, and
only its position animates, about an anchor point at the edge it is aligned to. `VStack` and `HStack` animate their
children's bounds, so such a text must not sit in one. The technique and where ComponentFlow does it for you:
[`AGENTS.md`](AGENTS.md), "Animated text: anchor it, never animate its size".

### CI builds and external downloads

GitLab CI (`.gitlab-ci.yml`) builds, uploads to TestFlight and verifies in tart VMs on the runner host; how they run,
lock and reach the bazel cache is `build-system/Make/CLAUDE.md`. **Every external download must carry a checksum.**
bazel-remote serves an archive from its store only when the request names its sha256; without one every ephemeral VM
downloads it again from the internet and misses the 60s `--remote_timeout` (the build log fills with
`Remote Cache: DEADLINE_EXCEEDED`, which reads like the VM cannot reach the cache). rules_rust 0.74.0 knows checksums
only up to Rust 1.98.0, so `MODULE.bazel` supplies 1.98.1's in
`rust.toolchain(sha256s = …)`. **Bumping the Rust version means updating that dict** (each archive's checksum is at
`static.rust-lang.org/dist/<archive>.sha256`), or dropping it once rules_rust's `known_shas.bzl` covers the version.

## Code Style Guidelines
- **Naming**: PascalCase for types, camelCase for variables/methods
- **Imports**: Group and sort imports at the top of files
- **Error Handling**: Properly handle errors with appropriate redaction of sensitive data
- **Formatting**: Use standard Swift/Objective-C formatting and spacing
- **Types**: Prefer strong typing and explicit type annotations where needed
- **Documentation**: Document public APIs with comments

## Project Structure
- Core launch and application extensions code is in `Telegram/` directory
- Most code is organized into libraries in `submodules/`
- External code is located in `third-party/`
- App-side tests: "Running tests" above

## RichTextEditor editor & the `ChatInputContent` composer

The from-scratch WYSIWYG rich-text editor (`submodules/TelegramUI/Components/RichTextEditor`, with its own guides) is
the native chat-composer backend. By default the composer is a **dual-field switch**: the legacy input, latching to the
native editor only when content becomes legacy-non-representable. `ios_rich_input_mode = 1` makes it always native on
the legacy editor; Debug Settings ▸ "Input V3" (`useInputDecEngine`, iOS 18.4+) always native on the engine editor.
`ChatInputContent` (a TelegramCore value model), not `NSAttributedString`, is the composer currency. The app-side
integration is [`docs/richtext-composer.md`](docs/richtext-composer.md): the model and its invariants, composer ↔ editor
wiring, the formatting / custom-emoji / mention / date / code-block / inline-media round-trips, rich-message send / edit
/ pending display, the long-press-Send preview, **media pre-upload** (attached media uploads at once and is promoted to
cloud media, surviving the editor closing and reopening) and draft persistence (local, cross-device media sync,
re-login restore). Both editor hosts (composer, article editor) lay text out pixel-identically to the InstantPage V2
renderer with the chat-message metrics (`RichTextRenderMetrics`), and libprisma highlights code blocks in both through a
host seam (the package cannot depend on the highlighter). Message rendering:
[`docs/instantpage-richtext.md`](docs/instantpage-richtext.md).

## Subsystem guides

A nested guide loads by itself once a file under its directory is read; read it first when planning a change to that
subsystem from elsewhere.

- **Embedded watch app** (`--embedWatchApp`): `Telegram/CLAUDE.md`. `Telegram/WatchApp/` is a synced snapshot of
  `~/build/tgwatch`: never hand-edit it.
- **InputDec engine and kernel**: this repo owns `RichTextEditor/Sources/RichTextInputDecUpstream/` and
  `RichTextInputDecObjC/` (edit them here; their own tests are in `RichTextEditor/Host/Engine/`). Guides there and in
  `Sources/RichTextEngineEditor/` (the "Input V3" editor) and `Sources/RichTextEditorUIKit/InputBackend/`.
- **TelegramApi** (generated from `swift_scheme.tl`): `submodules/TelegramApi/CLAUDE.md`. Only TelegramCore may
  `import TelegramApi`; elsewhere it would still compile. The news feed, agent, bot profile widget and page block group
  APIs sit behind `#if` conditions there ("Parking an API"): at layer 236 the news feed and the bot profile widget are on,
  the agent and page block groups parked (the server's schema of 2026-11-30, later); News, an agent bot's provider rows
  and model chip, and a bot's widget page follow them.
- **Chat history list, send animation, a non-contact's unaccepted chat**: `submodules/TelegramUI/Sources/CLAUDE.md`;
  the CoreList backend: `submodules/TelegramUI/Components/CoreList/CLAUDE.md`,
  [`docs/chat/corelist-chat-history-backend.md`](docs/chat/corelist-chat-history-backend.md).
- **News tab** (its CoreList feeds and header, Compact / Expanded posts):
  `submodules/TelegramUI/Components/News/CLAUDE.md`.
- **Opening chats, history fills** (holes, poll gate, forum topics and skeletons, News feed opens, non-member read
  state): `submodules/TelegramCore/Sources/State/CLAUDE.md`; a post's comments:
  `submodules/TelegramCore/Sources/TelegramEngine/Messages/CLAUDE.md`.
- **Account state sync** (`AccountStateManager`, `Sources/State/Sync/`: updates, getDifference, the
  `differenceTooLong` reset, history fills confirming stored messages; `Tests/StateSync`): the same
  `submodules/TelegramCore/Sources/State/CLAUDE.md`, and the map [`docs/state-sync.md`](docs/state-sync.md). **The
  rule is that nothing in it gives up on an error** (logout aside; the guide names today's exceptions), and the
  notification extension never resets the account.
- **Lean sync core** (Lean 4 compiled to C and linked into TelegramCore; its proofs, bindings generator, stdlib
  shaker and vendored runtime): `submodules/TelegramCore/SyncCore/CLAUDE.md`; the design is
  [`docs/superpowers/specs/2026-10-26-lean-sync-core-design.md`](docs/superpowers/specs/2026-10-26-lean-sync-core-design.md).
  Every app build checks its proofs and its size budget; the first build downloads the pinned Lean release (562 MB).
- **Rich-text messages, InstantPage V2**: `submodules/InstantPageUI/CLAUDE.md`,
  [`docs/instantpage-richtext.md`](docs/instantpage-richtext.md).
- **Message widgets** (incl. `ChatMessageWidgetBubbleContentNode`):
  `submodules/TelegramUI/Components/MessageWidget/CLAUDE.md`,
  [`docs/message-widgets-native-runtime.md`](docs/message-widgets-native-runtime.md),
  [`Tests/WidgetHarness/CLAUDE.md`](Tests/WidgetHarness/CLAUDE.md). `build-system/Make/QuickJSImportCheck.py` (every
  `Make.py build`/`test`) confines QuickJS to the widget runtime's backend (`WidgetRuntime/Sources/Engine/QuickJS/`).
- **Audio session** (`ManagedAudioSession`: the concurrent session, the default, and the stack it replaced, which
  Debug Settings ▸ "Concurrent Audio Session [Restart App]" or the server's killswitch bring back; the shared route
  code, the restart after CallKit): `submodules/TelegramAudio/CLAUDE.md`.
- **Native HLS player** (incl. `TelegramUniversalVideoContent/Sources/HLSNative/`): `submodules/HLSPlayback/CLAUDE.md`.
- **Broadcast playback** (group-call broadcast, played by the app since it left tgcalls: the controller and its lab):
  `submodules/BroadcastPlayback/CLAUDE.md`; the app-side player's listener platform inside the group call context:
  `submodules/TelegramVoip/CLAUDE.md`.
- **Broadcast audio core** (the C++ player that replaces a call's playout with broadcast audio, and the shared call
  audio device's mixer): `submodules/TgVoipWebrtc/BroadcastAudio/CLAUDE.md`.
- **Broadcast decoders** (part headers, listener audio and video decoding for the app-side broadcast player):
  `submodules/TgVoipWebrtc/BroadcastMedia/CLAUDE.md`.
- **Broadcast runner** (the new player in the tgcalls testbench): `Tests/BroadcastRunner/CLAUDE.md`.
- **Rust MTProto engine**: `submodules/MTProtoRustEngine/CLAUDE.md`. **A false logout is the worst outcome there is**:
  read it before touching logout, permanent-key or authorization code in TelegramCore, MtProtoKit or the engine, and
  never loosen the gates it lists.
- **Network telemetry**: `submodules/TelegramCore/Sources/Network/CLAUDE.md`. **WEB proxy carrier**:
  `submodules/WebProxyTransport/CLAUDE.md`.
- **Postbox** (`SqliteValueBox` self-heal, shared-media tombstones): `submodules/Postbox/CLAUDE.md`. Upgrading
  SQLCipher / FFmpeg: `submodules/sqlcipher/CLAUDE.md`, `submodules/ffmpeg/CLAUDE.md`.
- **CI VMs, CI compiler-crash repro**: `build-system/Make/CLAUDE.md`; xctestrunner patch: `build-system/bazel-patches/`.
- **Composer harness** (`Tests/ComposerHarness`, a loginless app hosting the real chat composer, for regression
  tests): [`Tests/ComposerHarness/CLAUDE.md`](Tests/ComposerHarness/CLAUDE.md).
- **MediaGrid** (`submodules/TelegramUI/Components/MediaGrid`, the layer-based photo grid on CoreList's scroll engine,
  with its demo app): `submodules/TelegramUI/Components/MediaGrid/CLAUDE.md`.
- **Framework export lists** (`TelegramUIFramework`, `TelegramCoreFramework` and `WidgetRuntimeFramework` export only
  what their clients use, in release builds only): `Telegram/CLAUDE.md`. A new extension, app library or framework
  must be added to the rule's lists or the *release* link fails; nothing may look up the app's own symbols by name at
  runtime (`dlsym`).
- **Screen sharing in calls** (ScreenCaptureKit on iOS 27, ReplayKit before; device-only framework, weakly linked):
  `submodules/TelegramCallsUI/CLAUDE.md`. So are **group call captions**, the UI only so far (scripted text in a debug
  build launched with `TG_GROUP_CALL_CAPTIONS_SCRIPTED=1`).
- **Photo picker grid (MediaGrid v2)**: the layer grid `submodules/TelegramUI/Components/MediaGrid/CLAUDE.md` (its
  PhotoKit stack `MediaGridPhotoLibrary` is described there too); the picker seam and killswitch
  `submodules/MediaPickerUI/CLAUDE.md`.
- **Chat list v2** (`ChatListV2Screen` on CoreList, hosting the old screen's rows; the server killswitch, the Debug
  Settings opt-out and the launch latch): `submodules/TelegramUI/Components/ChatList/ChatListV2Screen/CLAUDE.md`. **The
  default since 2026-11-25**: the server's `ios_killswitch_disable_chat_list_v2` (any value) keeps the old screen for
  everybody, Debug Settings ▸ "Chat list: legacy screen [Restart App]" for one device.
- **Profile v2's page scroll** (on CoreList's engine: the pull as its drag mapping, the release rule, the tab
  hand-over): `submodules/TelegramUI/Components/PeerInfo/ProfileScreen/CLAUDE.md`. Profile v2 is off by default: Debug
  Settings ▸ "Profile v2" turns it on (a bot whose profile is its widget page always opens on it).
- **Settings v2** (the Settings tab on profile v2's page core, its flag, killswitch and launch latch, what it shares
  with profile v2): `submodules/TelegramUI/Components/PeerInfo/ProfileScreen/CLAUDE.md` ("Settings v2"). Off by
  default: Debug Settings ▸ "Settings v2 [Restart App]".
- **Profile Media tab on MediaGrid** (levels 3/5/15, sparse history holes, killswitch):
  `submodules/TelegramUI/Components/PeerInfo/PeerInfoVisualMediaPaneNode/CLAUDE.md`.
- **Theme settings and the bubble-free mode** (what older builds read, the per-mode accessors):
  `submodules/TelegramUIPreferences/CLAUDE.md`.
- **On-device speech** (dictation and voice-message transcription, aligned with the integration guide
  `docs/superpowers/specs/2026-11-17-speech-on-device-guide.md` and being aligned with its successor of 2026-11-24,
  `docs/superpowers/specs/2026-11-24-speech-guide-v2-alignment-design.md`: tinyasr for the languages the server's packs list,
  tinylid's verdicts and routes, Settings ▸ Data and Storage ▸ Transcription; the models download from
  `messages.getTranscriptionModels` on use):
  `submodules/TelegramUI/Components/Chat/ChatInputDictationEngine/CLAUDE.md`, the libraries' `third-party/tinyasr/` and
  `third-party/tinylid/`.
- **Chat companion** (Utyan in private chats, its behavior, renderer and asset exporter; off since 2026-11-19, its
  resources not shipped): `submodules/TelegramUI/Components/Chat/ChatCompanion/CLAUDE.md`.
- **Story captions** (word-timed subtitles in stories: asset-time timings, one renderer for preview and export, the
  transcription job, the DEBUG fixture): `submodules/TelegramUI/Components/MediaEditor/CLAUDE.md`.
- **Smaller ones**: links with a login part (`submodules/UrlWhitelist/`), the code-block highlighter's recursion bound
  (`third-party/libprisma/`), an Apple Metal binary-archive bug (`submodules/MetalEngine/`), wallpaper soft light
  (`submodules/GradientBackground/`), app-side tests ([`docs/app-unit-tests.md`](docs/app-unit-tests.md)), VoiceOver
  screen status and how to check a screen ([`docs/accessibility/voiceover-inventory.md`](docs/accessibility/voiceover-inventory.md)).

## The system ICU: only the SDK's headers are public

`libicucore` ships with iOS, but only the functions `$SDK/usr/include/unicode/*.h` declare (character properties, case
mapping, UTF, IDNA, regex) are public API. Any other (`unumf_*`, `udat_*`, `ucol_*`, `ubidi_*`, `uloc_*`, …) links,
since the SDK's `libicucore.tbd` exports it, and App Store review then rejects the build ("Non-public API usage"). Never
declare an ICU function by hand: locale formatting goes through Foundation, as message widgets' Intl does.
`build-system/Make/ICUImportCheck.py` fails `Make.py build` on any libicucore import of the built `.ipa` that the
SDK's headers do not declare.

## iOS 26/27 windows and touch delivery

Three measured facts that are invisible from the code
([`docs/ios27-windows-and-touches.md`](docs/ios27-windows-and-touches.md) has the evidence):

- **Never call `+[UIRemoteKeyboardWindow remoteKeyboardWindowForScreen:create:]`** — it traps
  (`brk #0`) when the binary is linked against the iOS 27 SDK, which this project is. Get the keyboard
  window via `-[UIApplication internalGetKeyboardForScene:]`, which goes through the window scene's
  `keyboardSceneDelegate`. It legitimately returns nil (keyboard never created, or keyboard UI hosted
  out of process), so nil must mean "no keyboard surface", never a missing window.
- **An app can never place a window above the keyboard.** `UIRemoteKeyboardWindow` is at level
  `1e7 + 1` and `-[UIWindow _adjustedWindowLevelFromLevel:]` clamps app windows to `1e7`. Content that
  must appear over the keyboard has to be parented *into* the keyboard window — which is what
  `NavigationController`'s `globalOverlayContainerParent` and `GlobalOverlayPresentationContext` do.
- **A layer that renders nothing receives no real touches**, although `-hitTest:` still returns it:
  `backgroundColor` unassigned (`layer.backgroundColor == nil`) and no `contents` means taps never
  arrive. Transparent `layer.contents` fixes it; a near-zero background alpha only works above an
  undocumented threshold. Watch for `NavigationBackgroundNode(color: .clear)`, whose `updateColor`
  early-return means the colour is never assigned even once.

## iPhone Duo layout (reserved corners)

`ContainerViewLayout.reservedCorners` carries iPhone Duo's corner blocks (the status corner: clock, camera), additional
to `safeInsets`. Both take the system's sizes (occlusion regions, safe area) whenever the system's report fits the
window's posture; a per-posture table names the posture and stands in with its settled sizes for the up to 0.65s after
every rotation and fold that the report is transitional (`iPhoneDuoReservedArea`). Never hardcode the island's size: read
`reservedCorners`. The rules, the layout API and how to check a screen are in
[`docs/iphone-duo-layout.md`](docs/iphone-duo-layout.md); the all-screens audit is
[`docs/superpowers/duo-screen-audit-2026-10.md`](docs/superpowers/duo-screen-audit-2026-10.md). None of this shows up
as a build error:

- **Folded portrait has a side inset** (right 84, the camera block only at the top). Code that assumes "portrait has
  no side insets" is the main hazard. `UIScreen.main` is the cover screen while unfolded (use
  `mainWindowScreenBounds`), and unfolded landscape is a regular-width phone, not an iPad.
- **Content keeps to the band; bottom buttons and panels span the strip** with `bottomEdgeSideInsets()`, keeping
  clear only of folded landscape-left's bottom block. Exceptions keep the band: small centred controls on the axis of
  band-centred content, tall sheets that scroll up to the top, panels that grow upward, draggable captions.
- **Every Duo fix must reduce to the old expression** with equal side insets and no reserved corners, which is also
  why every bug shape is invisible on other devices. Verify on the Duo simulator (deep links + lldb rotation), not by
  build and review alone: the node a fix changes may not be the one on screen.

## Swift 6.4: `[weak]` in a local closure that also captures a `var`

Swift 6.4 (Xcode 27) miscompiles this shape, at `-Onone` as well as `-O`: a closure literal stored in
a local `let`, with a `[weak x]`/`[unowned x]` capture list, that **also captures a mutable local** and
never escapes (only called directly). `MandatoryAllocBoxToStack` moves the capture box to the stack and
destroys it right after the closure is formed, before the closure is ever called. For an NSObject-derived
`x` the load then reads a dead slot (a crash in `objc_msgSend` on device; macOS 27 traps "not in the weak references
table"); for a native Swift class it silently returns nil, so `guard let x else { return }` skips the work. Closures passed straight to a
non-escaping parameter, or a declared `weak var w = x` captured instead, are compiled correctly.

Write such a closure with a strong capture (`{ [self] i in`), which cannot cycle because it never
escapes (as `processPollOptionItem` in ComposePollScreen and `processTodoItemItem` in ComposeTodoScreen do). In a
binary the fingerprint is a weak/unowned `…Init` whose stack slot gets `…Destroy`ed before the first call to a closure
specialized as `Arg[n] = Stack Promoted from Box`.

## Swift 6.4: SimplifyCFG crash in release builds only

`BorrowUtils.swift:551: Fatal error: cannot get borrow introducers for unknown guaranteed value`,
in pass `SimplifyCFG` (jump threading), crashes `swift-frontend` at `-Osize` while debug builds of the
same source compile, so it first shows up on CI. The known trigger, in `QrStudioCodePaths.init`: a nested
function called from loops, with the cross-module-inlined `QrCodeMatrix.isEye(x:y:)` (an `&&`/`||` chain reading
`self.size` of the borrowed matrix, a struct holding an array). Calling a static `QrCodeMatrix.isEye(x:y:size:)` with a
local `size` avoids it; removing other constructs of the function did not.

Replaying the crashing frontend command from a CI log, without corrupting bazel's module cache:
`build-system/Make/CLAUDE.md`.

## Per-module `-O` and pixel loops

Almost every submodule builds `-Onone` under `--configuration=debug_*`. Exactly **two** override it with
`copts = ["-O"]`: `submodules/GradientBackground` and `submodules/AnimatedStickerNode`. Nothing about a
call site reveals which side of that line it is on. (Third-party C/C++ that runs inside a chat layout pass is
`-O2` in every configuration too: `third-party/quickjs-ng` and twidget's LiteHTML (`OPTIMIZE` in
`third-party/twidget/BUILD`); `-O0` doubles a message widget's boot.)

This matters whenever per-pixel work is written in Swift. Measured over 1.41 Mpx, the wallpaper
soft-light blend runs **3.4 ms at `-O` and 1083 ms at `-Onone`** — the same source, a factor of ~300,
no build error, no symptom but a hitch. A hand-written loop that replaces a CoreGraphics call can
therefore be *much* faster in release and *much* slower in debug, which is the one direction a
release-only benchmark cannot show you.

Consequences:

- **Benchmark at the optimization level the module actually builds at.** `swiftc -O` numbers are
  meaningless for an `-Onone` module.
- `composeSoftLightOverBackground` lives in `GradientBackground` **only** because of that copt, and is
  called from `WallpaperBackgroundNode` (which is `-Onone`). Moving it "back where it belongs" for
  tidiness silently reintroduces the 1083 ms. The function comment says so; keep it.
- Swift's wide-SIMD lowering is poor at `-Onone` — `SIMD4`/`SIMD16` arithmetic there is *slower* than
  scalar (measured 1083 ms vs 448 ms for the same blend). SIMD only pays inside an `-O` module.
- Bulk `SIMD` conversions (`loadUnaligned` into `SIMD4<UInt8>`, `SIMD16<UInt8>(floatVector)`) lower
  badly even at `-O`: per-lane element access beat a 32-bit word load 3.3 ms vs 28.6 ms on the same
  kernel. Measure the load shape; do not assume the "vectorized-looking" one wins.

Reimplementing a CoreGraphics operation (CoreGraphics' soft light, `vImageScale_ARGB8888`) and the transparent
wallpaper pattern that a compose must keep: `submodules/GradientBackground/CLAUDE.md`.

## Neighbor descriptors

A `ListViewItem` does not see its neighbors. It sees `ListViewItemNeighbors` — two `AnyEquatable`
descriptors that the adjacent items published via `neighborDescriptor`, read through facet protocols
(`ItemListNeighborFacet`, `HeaderNeighborFacet`, and module-local ones); `nodeConfiguredForParams`, `updateNode`
and `ListViewItemNode.layoutForParams` take no `previousItem:`/`nextItem:`.

**A descriptor must encode everything a neighbor reads.** `ListViewImpl` relayouts a row exactly
when its `ListViewItemNeighbors` value changes (`ListViewItemNode.appliedNeighbors` vs
`ListView.neighbors(at:)`), so a fact omitted from a descriptor goes stale on screen. When adding a
neighbor-dependent behavior, add the fact to the neighbor's payload — never widen the API back to
passing items.

`neighborDescriptor` has **no default implementation**, deliberately: a conservative default would compile
everywhere and silently make such items relayout on every transaction. `AnyEquatable.noNeighborInfluence` is the one-line answer
for items whose neighbors read nothing about them.

`nil` on a side means *no neighbor*; a non-nil descriptor whose facet does not resolve means *a
neighbor that publishes nothing relevant*. Several items depend on that distinction
(`ContactsPeerItem` renders `first` and `firstWithHeader` differently).

**Header families.** "Does this neighbor take part in my header run" is a `ListViewItemHeaderFamily` tag on
`HeaderNeighborFacet`, never a concrete-type cast: consumers that group with any header-bearing neighbor ignore it,
narrow ones compare it (`ContactListActionItem` checks `.contactList` rather than importing `ContactsPeerItem`).

**Neighbor reads hide behind more than `previousItem as?`**: `is <Type>`, helper parameters named `(top:bottom:)`,
bare `== nil` presence checks. `previousItem` is also an overloaded name: `let previousItem = self.item` inside a node's
`asyncLayout` is the node's *previous item state*, nothing to do with neighbors.

Types: `Display/AnyEquatable.swift`, `Display/ListViewItemNeighbors.swift`,
`ItemListUI/ItemListNeighborFacet.swift`,
`ChatMessageItemCommon/{ChatHistoryItemNeighbors,ChatMessageMergeFingerprint}.swift`.

## View frame ownership

A view does not control its own `frame`. The parent (or a layout system) sets the frame; the view positions its own subviews against `self.bounds` in response.

This matters in two places specifically:

- **Reusable components (`UIView`/`ASDisplayNode` subclasses).** Public methods like `update(...)` / `apply(...)` rebuild internal state, mutate child frames, and read `self.bounds` to lay them out — but they do not write `self.frame`. The caller has already chosen the frame; mutating it from inside the component overrides that choice and fights the parent's next layout pass.
- **`asyncLayout`-style content nodes.** The measure pass runs off-main and returns a size; the apply step runs on main and the chat layout system positions the node. A child view that writes `self.frame` from `update()` corrupts the size the parent just measured.

Rare exceptions: top-level view-controller views integrating with the system's first-responder/inset model. If you find yourself wanting `self.frame = …` from inside a child view, refactor so the parent positions it instead.

## Postbox → TelegramEngine refactor (in progress)

A gradual migration removes direct `import Postbox` from consumer submodules in favour of `TelegramEngine`, in waves.
Wave outcomes, the tally of Postbox-free modules, wave-selection guidance, the typealias/wrapper reference and the
`TelegramEngine.Resources` facade inventory (authoritative: `TelegramEngine/Resources/TelegramEngineResources.swift`) are
in [`docs/superpowers/postbox-refactor-log.md`](docs/superpowers/postbox-refactor-log.md); the current wave count and the
open migration candidates are in the `project_postbox_refactor_next_wave.md` memory file.

### Rules that apply to every wave

1. `TelegramCore` does **not** `@_exported import Postbox`. Once a consumer drops `import Postbox`, every remaining Postbox-type reference must use an engine-typealiased equivalent.
2. **Never typealias `Postbox`, `Account`, or `MediaBox`.** These umbrella types rename without encapsulating. Narrow utility typealiases (`MemoryBuffer`, `PostboxDecoder`, `PostboxEncoder`, `AdaptedPostboxDecoder`, `MediaResource`, …) remain allowed and expected.
3. No new engine wrapper **structs** unless the wave's spec explicitly allows — only typealiases and thin forwarding methods.
4. **Discovery first:** before adding any new engine wrapper/typealias, grep `submodules/TelegramCore/Sources/TelegramEngine/` for existing equivalents. Record the search result in the commit message.
5. **Abandonment protocol:** if a module can only be refactored by violating rule 2 or by editing a module outside the current wave's list, mark the task Abandoned with a recorded reason. Do NOT substitute a new module mid-wave.
6. Full project build per wave (`Make.py build --continueOnError`). When a wave touches a module that has an `ios_unit_test` target, run it too (`Make.py test --target <label>`).
7. **TelegramCore never imports UIKit/Display.** `TelegramCore` is shared with the Telegram-Mac codebase; its Bazel `deps` and source files must not reference UIKit, Display, or any Apple-UI framework. UIKit-needing helpers (image scaling, rendering, etc.) stay in consumer-side submodules.
8. **Never substitute Postbox protocols (`Media`, `Peer`, `Message`) with `Any` / `AnyObject`** in code that previously used them. Type erasure throws away the domain semantics that the next reader expects. Use the matching engine wrapper (`EngineMedia`, `EnginePeer`, `EngineMessage`) — extending it as needed (e.g. add a missing case-init or convenience). If neither typealias nor wrapper covers the use site, restore the original Postbox import + type for now and flag the case for a future facade. Existing `Any`/`AnyObject` parameters predating the refactor are not in scope for this rule.
9. **Functionality must not change.** Converting between types is allowed (wrap/unwrap, typealias swaps, retyping to a wrapper); behaviour is not. A green build is not proof: review the diff for equality and identity (`EngineMessage` is a class with field-wise `==`; two wrappers of one message are not `===`), hashing, overload resolution after an import is dropped, signal emission (optional vs `.never()`), default arguments and lifetimes. Record how equivalence was checked in the wave's log entry.
10. **TelegramCore's public API changes in place**, model types included: no additive accessor, init or overload is kept beside the raw one, and nothing is kept for Telegram-Mac (it follows the same refactor). Persisted encodings (PostboxCoding, FlatBuffers) stay byte-identical; keeping raw storage internal behind a retyped public surface is the default shape for model types.
11. Every wave appends its outcome to `docs/superpowers/postbox-refactor-log.md` in its own commit.
12. **The guard only shrinks.** `build-system/Make/PostboxImportCheck.py` runs before every `Make.py build`/`test` and fails when an in-scope Swift file imports Postbox without being listed in `submodules/Postbox/AllowedImporters.txt`, or a listed file no longer does. Bazel `visibility` on `//submodules/Postbox:Postbox` (`clients`, `test_clients` in its BUILD) fails a dep from any other package. A wave that frees files or packages removes them from both lists in the same commit; adding to either is a deliberate exception, made in review. The same check guards `.postbox` access:
    - An in-scope file whose code contains `.postbox` must be listed in `submodules/Postbox/AllowedPostboxAccess.txt`, and every listed file must still use it. Comments and strings don't count; code inside string interpolation does.
    - A wave that removes a file's last `.postbox` use deletes its line in the same commit.
    - `python3 build-system/Make/PostboxImportCheck.py --report` prints the access measures each wave records.

    Tests: `python3 -m unittest discover -s build-system/Make/tests`.

### Engine typealias cheat sheet, forwarders, `MediaResource` migration

The typealias cheat sheet (`PeerId` → `EnginePeer.Id`, …), TelegramCore's free-function forwarders and the
`MediaResource` → `EngineMediaResource` consumer migration are in the refactor log, before its wrapper inventory.
`grep -rh 'public typealias Engine' submodules/TelegramCore/Sources` lists every alias. Prefer non-`EngineRaw*` ones.
A `TelegramEngine.<Area>` facade that leaks raw `MediaResource` changes its signature in place to
`EngineMediaResource`; do **not** add opt-in `EngineMediaResource` overloads beside it.

### Engine wrapper cheat sheet

Postbox types that have an engine wrapper. Prefer these to `EngineRaw*` aliases; the full table, with unwrap methods, is in the log's "Engine wrapper inventory". Not all of them are value types: `EngineMessage`, `EngineRenderedPeer` and `EngineMediaResource` are classes, so two wrappers of one raw object are not `===` (rule 9).

```
Peer → EnginePeer (_asPeer())             RenderedPeer → EngineRenderedPeer
Message → EngineMessage (_asMessage())     Media → EngineMedia (_asMedia())
MediaResource → EngineMediaResource (_asResource()); .Id, .ResourceData, .FetchStatus for its id/data/status
PeerPresence → EnginePeer.Presence         CombinedPeerReadState → EnginePeerReadCounters
ChatListTotalUnreadState → EngineTotalReadCounters   PeerGroupId → EngineChatList.Group
```

`EngineMedia.init(_:)` has a `preconditionFailure()` for any `Media` class outside its cases. Each TelegramCore media class has a case. An app-side pseudo-media class must conform to `EngineCustomMedia`, and wraps as `.custom`; today that is the three link-preview placeholders in `WallpaperPreviewMedia`. `build-system/Make/PostboxImportCheck.py` enforces this on every `Make.py build`/`test`: it fails on any in-scope class, struct, enum, protocol or extension whose inheritance list names `Media` (or `EngineRawMedia`) anywhere without also naming `EngineCustomMedia` (a grep for `: Media` misses `: EngineRawMedia` conformers).

## tgcalls Testbench

This repo includes a tgcalls testbench (CLI tool, Go/Pion SFU, Docker build) layered on top of the iOS source. All testbench code, build instructions, and architecture docs live inside the tgcalls submodule:

- `submodules/TgVoipWebrtc/tgcalls/CLAUDE.md` — top-level testbench overview, build/run commands
- `submodules/TgVoipWebrtc/tgcalls/tools/cli/CLAUDE.md` — CLI test tool architecture
- `submodules/TgVoipWebrtc/tgcalls/tools/go_sfu/CLAUDE.md` — Go SFU internals
- `submodules/TgVoipWebrtc/CLAUDE.md` — tgcalls library internals + macOS/Linux build patches
- `submodules/TgVoipWebrtc/tgcalls/tgcalls/v2wasm/CLAUDE.md` — pump-boundary call core: `InstanceV2ReferenceImpl`'s control logic behind a C ABI, runnable natively or as a WASM module in the vendored WAMR interpreter. **Ships as call versions `18.0.0` (native core) and `19.0.0` (the same source as wasm embedded in the binary)** so a server-side A/B can measure the substrate alone; the client advertises both and the server reconciles. `customParameters.wasm_core_path` and the filesystem module loader are compiled out of the app (`TGCALLS_ALLOW_EXTERNAL_WASM_CORE`, CLI target only) — never add that define to the `TgVoipWebrtc` objc_library.

Build the test binary from this directory with:

`./build-input/bazel-9.2.0-darwin-arm64 build //submodules/TgVoipWebrtc/tgcalls/tools/cli:tgcalls_cli`
- **Step C2 DONE in code (2026-12-07 morning, resumed after pause):** `State/SoftgramChatLocalCopyBackfill.swift` (state `shadow.copy.v1.backfill.<peer>`, source seam `SoftgramChatLocalCopyBackfillSource`, runner, manager started in Account.swift, engine accessors `chatLocalCopyBackfillStatus`/`restartChatLocalCopyBackfill`), `setPolicy` hooks mode transitions. Contract `docs/contracts/step-c2-chat-local-copy-backfill.md`. Regression 452 tests/target 0 failures; app build PASSED (`/private/tmp/softgram-c2-app-build.log`). Gaps: production source/manager timers/Account wiring never executed; lowSpace pause resumes only on policy change/restart/launch; full sync still owed. Next: independent C2 contract tests, then D, E, F.
- **C2 independent tests written (2026-12-07):** `Tests/StateSync/SoftgramChatLocalCopyBackfillContractTests.swift` (118 tests; last read result 110 pass / 3 fail per target, final rerun unread). Real defect: when a source signal delivers synchronously during subscribe (`.single(page)`, `.fail(error)`, sync download result) the runner never emits an outcome (testSynchronouslyDelivered{FetchResult,FetchError,DownloadResult}IsProcessed). Fix in `SoftgramChatLocalCopyBackfill.swift`, rerun both targets. Disk was full during the run; user approved cleanup (iCloud archive copy, iOS DeviceSupport, trash, ollama, colima, /private/tmp/softgram*; 63 GB free now). Then D, E, F, full sync + app build.
- **C2 independent tests PASS (2026-12-07):** defect (sync-delivered source signal replaced the next step's disposable) fixed via `track(_:)` helper in `SoftgramChatLocalCopyBackfill.swift`. 118 backfill contract tests + 7 regression classes: 570 tests/target, 0 failures (log `/private/tmp/softgram-c2-backfill-fix-tests.log`). Full sync + app build for the post-fix state still owed. Next: step D.
- **Step D DONE in code (2026-12-07):** chat nav button + `softgramChatLocalCopySettingsController(context:peerId:confirmTitle:completion:)` (SettingsUI, ItemListController, reusable for step E), notice under title via `ChatTitlePanelContext.softgramLocalCopyNotice`, pure functions `SoftgramChatLocalCopyPanel` in TelegramCore. Contract `docs/contracts/step-d-chat-local-copy-panel.md`. App build PASSED (`/private/tmp/softgram-d-app-build.log`), regression 534 tests/target 0 failures. Visuals unverified. Gaps: Saved Messages/topics excluded, low-space notice has no free-space watcher, pure functions have no independent tests yet. Next: independent D tests, E, F.
- **Disk cache moving to external APFS volume `/Volumes/SATA SSD/telegram-bazel-cache` (user approved 2026-12-07; Time Machine Nov backups deleted by user, 190 GB free there).** Use `--disk_cache=/Volumes/SATA SSD/telegram-bazel-cache` once the copy is verified; the volume must be mounted/unlocked for fast builds. Output base stays on the Mac.
- **D independent tests PASS (2026-12-07):** SoftgramChatLocalCopyPanelContractTests 58/58 on both targets, no defects. Next: cache move (waiting for user chown of /Volumes/SATA SSD/telegram-bazel-cache), E, F.
- **Step E DONE in code (2026-12-07):** delete-for-companion for MESSAGES. `State/SoftgramDeleteForCompanion.swift` (switch `softgramDeleteForCompanionAvailability = .off`; `.previewWithoutServerDelete` runs the whole flow without any server request, for simulator checking; `.on` = real delete-for-everyone), UI `ChatControllerSoftgramDeleteForCompanion.swift`, entry in `ChatControllerAdminBanUsers.swift` (old `#if false` replaced). FINDING: `ChatControllerOpenMessageContextMenu.swift` had an UNGATED "Delete for everyone and keep local copy" entry calling `prepareShadowDeletion` for real; now gated by the same switch (hidden). Contract `docs/contracts/step-e-delete-for-companion.md`. App build PASSED (`/private/tmp/softgram-e-app-build.log`), regression 559 tests/target 0 failures. Gaps: no E tests yet (independent pass owed), visuals/e2e unverified, attachments stored twice (copy + stage-4 snapshot), full sync owed.
- **E independent tests PASS (2026-12-07):** SoftgramDeleteForCompanionContractTests 140/140 on both targets (4 classes), no defects. Gaps: settleTimeout, webpage media, peer-level copy protection, journal read of deleteForCompanionResumeState. Next: cache switch, F.
- **Disk cache MOVED (2026-12-07):** now `/Volumes/SATA SSD/telegram-bazel-cache` (116 GB, verified identical copy; old `~/telegram-bazel-cache` deleted). Use `"--disk_cache=/Volumes/SATA SSD/telegram-bazel-cache"` in all Bazel commands; volume must be mounted/unlocked, otherwise builds are slow.
- **Step F DONE in code (2026-12-07):** F1 old global limit removed (maintenance no longer evicts, stage-4 preparation ignores it, limit row removed; one adapted test `SoftgramArchiveMaintenanceTests.testManagedArchiveStartupRecoversJournalBeforeApplyingLimit`); F2 `State/SoftgramChatLocalCopyOverview.swift` + Settings "Local Copies" section (total + per-chat rows) + tab uses it; F3 `State/SoftgramDeleteChatForCompanion.swift` + `ChatListUI/Sources/SoftgramDeleteChatForCompanionUI.swift` (private non-bot chats only, behind the same `.off` switch, completeness check + final check+delete in one transaction); F4 `SettingsUI/Sources/ShadowStorageCopyViewerController.swift` (plain table, newest 300, no attachment opening). Contract `docs/contracts/step-f-chat-deletion-and-viewer.md`. App build PASSED (`/private/tmp/softgram-f-app-build.log`), regression 795 tests/target 0 failures. Owed: independent F tests, full `--suite sync`, final app build, visual check by the user.
- **F independent tests PASS (2026-12-07):** SoftgramChatDeletionContractTests 125/125 on both targets (4 classes), no defects; gap: prepareShadowDeletion ignoring old limit untested. Full --suite sync running next (log /private/tmp/softgram-final-sync.log), then final app build.
- **FULL --suite sync PASSED (2026-12-07 after steps C2-F):** 14/14 targets (TelegramCoreTests 1944 s, TelegramCoreTestsLeanSyncCore 2183 s), log `/private/tmp/softgram-final-sync.log`. Latest app build with these exact sources: step F build PASSED (`/private/tmp/softgram-f-app-build.log`); no source change since. Owed to the user: visual check in simulator (tab, chat button/panel, notice, settings overview, viewer), set softgramDeleteForCompanionAvailability = .previewWithoutServerDelete to see the delete flow without server effects; decide whether tightening the date limit erases stored data (default: never). Retrofit of independent tests for stage 4 still open.
- **2026-12-07 (user request, second test account): `softgramDeleteForCompanionAvailability` is now `.on`** — delete-for-companion really deletes on the server (also the context-menu 'Delete for everyone and keep local copy' entry). Test `testShippedSwitchIsOn` updated. App must be rebuilt for it to take effect; set back to `.off` before any real-account use.
