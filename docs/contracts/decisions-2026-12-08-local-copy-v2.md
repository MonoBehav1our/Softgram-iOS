# Local copy v2: user decisions (2026-12-08)

Storage
- Saved messages are grouped into per-day objects (heavy days split into parts), with a day index.
- No migration. The next build wipes all old-format local copies (test build, owner's device only). The general pool of
  deleted messages is not touched.
- The loading and download defects of `docs/audits/local-copy-loading-performance-2026-12-08.md` are fixed with it.

Shadow Storage list
- A tap opens the copy, like a chat in the chat list. No context menu, no "Open Chat".

Copy viewer
- A liquid-glass "Local copy" notice replaces the text input bar.
- Title in a glass bubble. Tap on the title: the copy's profile page. Long press on the title: search.
- Search looks like the stock chat search: field on top, result list with a message count, "Show as Chat" with up/down
  arrows, a calendar button that jumps to a chosen date.
- Search shows the total number of messages in the chat, as Android does ("1 of 354534").

Copy profile page
- Laid out like a user profile: avatar, name, phone, username, Profile ID, other info fields, media/files tabs from the
  copy, copy settings, "Delete Local Copy". No action buttons at all (no call, video, mute, search, more).
- Saved person data is refreshed when the server still serves the profile (store the access hash). A hidden or empty
  value never overwrites a saved one. Keep previous values with the date the app first noticed the new one.

Search engine
- Small own Rust module; the word-to-days dictionary lives in Postbox (never a separate plain-text index on disk).
- Exact word, prefix, typos (1 for 3-5 letters, 2 for longer), Russian/English word forms, ё/е, wrong keyboard layout.
- Order: exact matches first, then fuzzy; by date inside each group. Includes edit history and deleted messages.

Download progress
- Show saved / total messages of the chat (total as reported by the server).
