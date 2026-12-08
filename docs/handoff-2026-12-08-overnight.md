# Softgram overnight handoff — 2026-12-08 ~04:00 MSK

Read this file FIRST after a restart. It is self-contained. The older notes in `CLAUDE.md` ("Softgram — current
handoff") are history; this file supersedes them where they disagree.

## 0. Ground rules (user, durable)

- Repo `~/Desktop/Softgram/Softgram-iOS` (Telegram iOS fork "Softgram"). Hundreds of uncommitted/untracked files:
  PRESERVE everything. No `git reset/checkout/clean/stash`, no commit, no push.
- Never add authorship/attribution anywhere (commits, PRs, comments, docs): no Co-Authored-By, no "Claude".
- User speaks Russian; reply in Russian. All UI strings in English.
- Work through subagents. Protocol: the IMPLEMENTER writes a prose contract `docs/contracts/<step>.md` and no new
  tests; an INDEPENDENT test agent that has not seen the implementation writes black-box tests from the contract.
  Only the main agent runs Bazel when several agents edit at once (one Bazel at a time).
- Do not replace the user's installed simulator app with data loss; never wipe user data except the agreed local-copy
  wipe below.
- `softgramDeleteForCompanionAvailability` (TelegramCore `State/SoftgramDeleteForCompanion.swift`) is `.on` (real
  server delete) because the user tests on a SECOND test account. Set to `.off` before any real-account use; remind
  the user with each delivered build.
- UI modules must not add `import Postbox` (`build-system/Make/PostboxImportCheck.py`); use Engine types.
- Postbox item cache collection `-3` for all `shadow.copy.v1.*` keys (NOT -1). `CodableEntry` traps on `Int` and
  dictionaries: use Int32/Int64 and flat fields.

## 1. Environment after a macOS update (check before building)

- Xcode/Simulator/Devices windows are NOT needed: everything is CLI. After an OS update run once:
  `sudo xcodebuild -license accept` may be needed (ask the user if it prompts), `xcodebuild -runFirstLaunch`,
  `xcrun simctl list runtimes` (tests need iOS 27.2 sim runtime; `TelegramCoreTestRunner` pinned to 27.2).
- External disk cache: `"/Volumes/SATA SSD/telegram-bazel-cache"` MUST be mounted (`ls "/Volumes/SATA SSD"`). If not,
  ask the user to plug/unlock it; without it builds take hours. Bazel output base stays in `~/Library/Caches/bazel`.
- `/private/tmp` is wiped by reboot: all old logs are gone. Helpers were saved:
  `Softgram-Device/run-and-copy-to-icloud.sh`, `docs/contracts/regression-filter.txt`.
- Keep the Mac awake for night work: wrap long commands in `caffeinate -i`.

## 2. Commands

Simulator app build (~10 min warm):
```sh
cd ~/Desktop/Softgram/Softgram-iOS && caffeinate -i build-input/bazel-9.2.0-darwin-arm64 build //Telegram:Telegram --keep_going \
 --//Telegram:disableProvisioningProfiles --features=swift.use_global_module_cache --verbose_failures --remote_cache_async \
 --define=buildNumber=10000 "--disk_cache=/Volumes/SATA SSD/telegram-bazel-cache" -c dbg --ios_multi_cpus=sim_arm64 \
 --watchos_cpus=arm64_32 '--@build_bazel_rules_swift//swift:copt="-j"' '--@build_bazel_rules_swift//swift:copt="8"' \
 --define=wr_engine_jsc=1 > /private/tmp/softgram-app-build.log 2>&1
```
Regression tests (~5 min), both targets:
```sh
F=$(cat docs/contracts/regression-filter.txt)   # add new contract test classes to this file
python3 build-system/Make/Make.py --overrideXcodeVersion --cacheDir "/Volumes/SATA SSD/telegram-bazel-cache" test \
 --configurationPath build-system/local-configuration.json --xcodeManagedCodesigning \
 --target //submodules/TelegramCore:TelegramCoreTests --target //submodules/TelegramCore:TelegramCoreTestsLeanSyncCore \
 --testFilter "$F" > /private/tmp/softgram-tests.log 2>&1
```
Full sync suite (~35 min, required before delivering a build that changes `Sources/State/`): same command with
`--suite sync` instead of the targets/filter. A test whose Postbox stays retained 5 s after close fails: delayed
closures must capture Postbox weakly (this bit step L; fixed in `SoftgramMediaPool.scheduleReconcile`).

Device IPA for the user's iPhone (SideStore, unsigned, ~30–50 min):
```sh
cd ~/Desktop/Softgram && rsync -a --exclude='.git' --exclude='bazel-*' --exclude='build-input' --exclude='docs' \
 --exclude='prototypes' --exclude='.DS_Store' --exclude='.build' --exclude='__pycache__' --exclude='xcuserdata' \
 --exclude='xcodeproj.bazelrc' --exclude='build-system' --exclude='Telegram/BUILD' Softgram-iOS/ Softgram-Device/source/
nohup Softgram-Device/run-and-copy-to-icloud.sh > /private/tmp/softgram-device-run.out 2>&1 &
```
It builds via `Softgram-Device/build-ipa.sh` (own Bazel root, share extension only, patched provisioning partial in
`Softgram-Device/source/build-system/...`; NEVER rsync build-system or Telegram/BUILD over it) and copies to
`~/Library/Mobile Documents/com~apple~CloudDocs/Softgram/Softgram.ipa` (replace). Verify: `xcrun vtool -show-build`
says `platform IOS`, and grep a new string in the framework.

## 3. State of the code right now (all compiled + regression green, NOT device-verified)

Done this cycle (latest IPA in iCloud built 00:59 2026-12-08 contains all of it):
- Steps G–J: UI fixes, secret-chat pool saving for every delete route, message/chat "Delete for Companion" menus
  (order: For me → For everyone → For Companion; secret chats: For everyone → For Companion), date picker fix, copy
  viewer (chat-style, newest at bottom, edit history), Storage tab title/icon, app-group fallback in AppDelegate.
- Step K (`docs/contracts/step-k-on-off-copy.md`): append-only mode removed, copy is ON/OFF; chat delete window
  prefilled from the current limit (Everything / Size Limit / From date).
- Step L (`docs/contracts/step-l-media-pool.md`): content-addressed shared media pool `<basePath>-shadow-pool/`,
  refcounts in `shadow.copy.v1.pool.*`, reconcile 30 s after first use.
- Regression (27 classes) PASSED both targets after K+L. Full `--suite sync` NOT run after G–L. No independent tests yet
  for G, H, I, J, K, L.

## 4. Device findings from the user (2026-12-08) — the reason for the next work

- Copy of a 350k-message chat: user can scroll back only 1–2 months; waiting for records is very slow.
  Audit: `docs/audits/local-copy-loading-performance-2026-12-08.md` (viewer re-reads+sorts the whole index on every
  backfill write, quadratic window widening, eager media copy, terminal `failed`, etc.).
- Media almost not saved (3.4 MB for 350k messages), "Complete" shown, Restart does nothing.
  Audit: `docs/audits/local-copy-media-download-2026-12-08.md`. Root causes: history-fill hook saves the record first
  with attachments `unavailable`, backfill then skips messages that have a record; no retry; live messages saved
  before auto-download; Complete ignores attachments; 180 s total timeout; stickers/GIF off by default and muted
  videos classified as GIF; pending lost on kill; secret media never downloaded. The audit contains the fix design.
- Context-menu on Shadow Storage rows pops up in the wrong place → remove it.

## 5. User decisions for v2 (authoritative list: `docs/contracts/decisions-2026-12-08-local-copy-v2.md`)

1. Storage rewritten into per-day objects (heavy days split into parts) + tiny day index; per-attachment state in its
   own small keys. NO migration: the new build wipes ALL old-format local copies and their policies (test build, only
   the user's device). The general deleted-message pool (stage-2 archive) is NOT touched.
2. One per-account media worker owns all downloads (design in the media audit): saving and downloading are separate;
   bounded concurrency (~3, one >50 MB), persisted queue, 60 s no-progress timeout, resume partial files, backoff
   30 s→1 h that never gives up, retry on network/app-active, low space pauses media only, background task, all
   types ON by default, muted video = video, link-preview/paid/story media mapped, Complete = walk done AND no
   wanted/downloading/retrying attachment, Restart re-queues every non-saved attachment.
3. Shadow Storage list: tap opens the copy directly (like the chat list), no context menu, no "Open Chat".
4. Copy viewer: liquid-glass "Local copy" notice INSTEAD of the text input bar; title in a glass bubble. TAP title →
   the copy's profile page; LONG PRESS title → search.
5. Copy profile page: like a user profile (screenshot: avatar, name, mobile, username, Profile ID, other info rows,
   tabs Media/Files/... from the copy, copy settings, "Delete Local Copy"). NO action buttons at all (no call,
   video, mute, search, more). Save person data (phone, username, names, photo, access hash) and refresh it when the
   server still serves the user; a hidden/empty value never overwrites a saved one; keep previous values with the
   date the app first noticed the change.
6. Search like stock Telegram: field on top, result list (avatar, name, snippet, date) with "N messages" and
   "Show as Chat" toggle, up/down arrows in chat mode, calendar button in the corner that expands and jumps to a date.
   Show total messages of the chat like Android ("1 of 354534").
7. Search engine: small OWN Rust module (rules_rust already in MODULE.bazel; see `third-party/tinylid` etc. for
   `rust_static_library` examples); word→days dictionary kept inside Postbox (no separate plain-text index file;
   NOT tantivy). Exact, prefix, typos (1 edit for 3–5 letters, 2 for longer), RU/EN word forms (light stemming),
   ё/е, wrong keyboard layout (ghbdtn→привет). Order: exact first, then fuzzy; by date inside each group. Includes
   edit history and deleted messages.
8. Copy progress: "saved / total messages" (total from the server: `messages.getHistory` count / search counter),
   plus media "files X of Y (A of B GB), N retrying, M gone on server". Deleted/secret chats: saved count only.

## 6. Plan for the night (in order; each step = implementer agent with contract → main builds+tests → independent
test agent → fix → next)

- M1 storage v2 + wipe: per-day objects, day index, cursor paging in both directions around an anchor (message or
  date), in-memory index, viewer observes only loaded parts; wipe old copies on first launch (one-time flag).
- M2 media worker per the media audit; capture hooks only register attachments; backfill walks text only; fix
  terminal `failed` (never give up), progress counters, Restart semantics.
- M3 Rust search module + Swift bridge + per-day word sets/dictionary; tests with fixtures.
- M4 UI: Shadow Storage rows tap → copy; viewer glass notice + title bubble; profile page; search UI with arrows,
  calendar jump, counters; progress display.
- Then: add all new contract test classes to `docs/contracts/regression-filter.txt`, regression, full `--suite sync`,
  sim app build, device IPA → iCloud, short report to the user in Russian (what is verified, what is not, reminder
  that delete-for-companion is `.on`).
- Still owed from before: independent tests for G–L, Problem Report feature (share sheet + inactive "send to bot"
  switch, `SoftgramErrorLog`, no message content/phone/keys), blue bar in the old chat list (unresolved).
