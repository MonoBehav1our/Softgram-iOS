# Shadow Storage: per-chat local copies (design, user-specified 2026-12-07)

Source of truth for stage 5+ direction. Supersedes the "generations per deleted chat", and "global storage limit" ideas in older notes (the Settings submenu is kept, see below) (`shadow-storage-deleted-chat-pipeline.md` stays valid for its technical hazards:
complete history, media durability, acknowledgement). Text in **Defaults** marks decisions taken by the agent where the
user's description was silent or ambiguous; they are reversible and listed in "Open questions".

## Concept

A **local copy** is a per-chat, user-enabled durable mirror ("Keep downloaded"). The user chooses which chats are kept.
Because the choice is explicit there is **no global Shadow Storage limit** (removed). A copy is only ever cleaned by the
user's hand; disabling recording never touches what is already stored.

## Per-chat quick settings (button in the chat window → panel)

- **Limit type**: no limit / size limit (GB) / date limit (keep everything from the chosen date onward, inclusive).
- **Attachment types to save**: separate toggles (photos, videos, files, voice/round video, audio, stickers/GIFs, etc.).
  Text and metadata are always saved.
- **Pinned override**: a special toggle that ignores the type/limit rules for attachments of pinned messages
  (at least "only for me" pins, see open questions).
- **Size readout** next to the controls: total size of the local copy with a breakdown per attachment type.

## Deleting (messages and chats): three actions

1. **Delete for me**: official behaviour. The chat leaves the chat list and exists only in the Shadow Storage tab (if a
   copy exists).
2. **Delete for everyone**: official behaviour plus the copy (if enabled) is kept.
3. **Delete for companion** (new): download according to the chat's copy settings, then send delete-for-everyone to the
   server. Before it, an alert states how much the occupied space will grow and offers the same settings as the quick
   panel. After it the alert says the chat remains in Shadow Storage. (The Telegram API has no "delete only for the
   other side": this is revoke-delete plus a retained local copy. Reuses stage 4 preparation/acknowledgement.)

## One continuous copy per peer

Deleting a chat as in the official client leaves it **only** in Shadow Storage. If the same chat is started again, the
copy is **not** restored into the chat list: the chat appears as new and new messages are **appended to the existing
copy** (one continuous archive per peer, not separate generations). Turning recording off keeps the copy untouched.

## Shadow Storage tab

New tab in the bottom bar between **Chats** and **Search**. It lists every chat that has a local copy (flat list, no
folders). Page behaviour otherwise as the chat list for now. Always available, in every scenario, including offline.
Settings keep the **Shadow Storage submenu** (CORRECTED 2026-12-07: it is NOT removed): the two switches **save deleted
messages** and **save edit history**, plus a storage overview: total size of all local copies and a per-chat list
(size of each copy, sorted, comparable at a glance, with attachment-type breakdown fed by the per-peer ledger).

## Space

iOS cannot reserve disk space; only check free space and warn. If a copy cannot proceed (device low on space, or a size
limit reached) show an alert offering to raise the limit / free space.

## Defaults chosen by the agent (see open questions)

- Private chats, groups and channels use the same mechanism; secret chats stay stage 6.
- Enabling a copy backfills existing history in the background (resumable, with progress); only then is it "complete".
- A size limit stops saving further attachments when reached (text still saved); nothing is evicted automatically.
- Opening a chat from the Shadow Storage tab shows a read-only copy view; a live chat offers "open live chat".
- Message-level delete-for-companion keeps the message visible inline with the deleted mark (stage 2 behaviour).
- Global switches (deleted messages / edit history) keep working independently of per-chat copies.

## User decisions (2026-12-07, answers to the open questions)

1. **Delete for companion**: tapping it opens the same "what to keep" screen as the chat's quick settings; the user
   configures and confirms; then delete-for-everyone is sent and a message says the chat is in Shadow Storage.
2. **Backfill is a user choice**, changeable at any time: *off* (stop saving) / *append only* (new messages only) /
   *full copy* (backfill history too). **Amended 2026-12-08: append-only removed.** A copy is simply ON (full copy:
   history backfilled in the background and new messages appended) or OFF (stop saving; what is stored stays). See
   `docs/contracts/step-k-on-off-copy.md`.
3. **Size limit reached or no space**: do not evict; show an alert **directly under the chat title** saying there is not
   enough space and history is not being saved.
4. **Pinned override** applies to messages pinned for both sides AND pinned only for me.
5. Shadow Storage tab lists **all** chats that have a copy (live and deleted).
6. **Secret chats get the same behaviour immediately** (no separate later stage).
7. Message-level delete-for-companion keeps the message inline with the deleted mark.
8. The two settings switches (save deleted messages / save edit history) are the fallback for chats without a copy; a
   chat's local copy takes priority over them.
9. **Tabs in Softgram settings**: three switches "Hide Shadow Storage tab", "Hide Contacts tab", "Hide Calls tab".
   Defaults: Shadow Storage tab SHOWN; Contacts and Calls tabs HIDDEN. Plus a row in Softgram settings that opens
   Shadow Storage for users who hid its tab.
10. **Date limit applies to everything, text included**: messages older than the date are not saved at all (the earlier
    "text always saved" default is withdrawn). Wording was "затирается всё"; whether tightening the date ALSO erases
    already-stored older data is not confirmed. Default until confirmed: never erase automatically (copies are only
    cleaned by the user's hand); an explicit "remove older than the limit?" confirmation may be offered later.
    TODO (needs a message-level decision in SoftgramChatLocalCopyPolicy.swift; do after step B's build is done).

11. **Shadow Storage submenu in Settings stays**, with the total and per-chat size overview (see above).

## Implementation order

A. Policy model + persistence + size accounting + tests (TelegramCore, no UI).
B. Investigation of tab bar / chat list reuse / delete action sheets (read-only), then UI skeleton.
C. Backfill coordinator (complete history, holes, threads, media durability) and appending to one copy per peer.
D. Quick-settings panel in the chat; size breakdown.
E. Delete-for-companion on messages (reuse stage 4), then on chats (offset-aware history deletion acknowledgement).
F. Read-only viewer; remove the old GLOBAL limit (the submenu stays and gains the total/per-chat size overview).
Each step needs targeted tests, the full sync suite once per stable batch, and a recorded-frame check for UI.

## Testing protocol (user requirement, 2026-12-07)

Tests are written by **independent test agents** that have NOT seen the implementation they test.
1. The implementer writes **no tests** for its own code beyond what is needed to compile. When done it writes a
   **contract** `docs/contracts/<step>.md`: the feature explained fully in prose (purpose, user-visible behaviour,
   every rule/edge case/error path, storage keys and formats where tests need them, threading/async behaviour) plus the
   public API signatures (declarations only, no bodies) and how to construct fixtures.
2. A **fresh test agent** gets only: the contract, the relevant section of this design doc, and permission to read
   existing tests/fixtures (for conventions). It must NOT open the implementation source files under `Sources/` that
   the contract covers, must not grep them, and must say in its report which files it opened. It writes black-box tests
   from the contract, including negative/edge cases the contract implies.
3. Run the tests. A failure is triaged by the main agent: wrong test (contract misread) vs real defect vs unclear
   contract. Defects go back to an implementer; contract gaps are fixed in the contract and the test agent is told.
4. Retrofit: stage 4 and step A (`SoftgramChatLocalCopyPolicy`) currently have tests written by their implementers;
   independent contract-based test passes for them are still to be done.
Hard isolation cannot be enforced by tooling; it relies on these instructions and the file-access report.
