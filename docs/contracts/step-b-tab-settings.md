# Contract: Softgram bottom-tab visibility settings (step B)

Audience: a test author who must NOT read the implementation (`SoftgramSettings.TabVisibility` in
`submodules/TelegramCore/Sources/SoftgramSettings.swift`, and how the app root uses it). Design background:
`docs/shadow-storage-local-copies-design.md`, user decision 9.

## 1. Purpose and user-visible meaning

Softgram settings has a "Tabs" section with three switches: **Hide Shadow Storage tab**, **Hide Contacts tab**,
**Hide Calls tab**. Each switch decides whether that bottom-bar tab is removed from the tab bar. The values are
persisted per device in `UserDefaults.standard` (not per account) and apply live (the tab bar is rebuilt when a value
changes).

Defaults (user decision 9), meaning what a user who never touched the switches gets, INCLUDING users upgrading from an
earlier build that stored none of these keys:
- Shadow Storage tab: **shown** (`hidesShadowStorage == false`)
- Contacts tab: **hidden** (`hidesContacts == true`)
- Calls tab: **hidden** (`hidesCalls == true`)

Because two of the three defaults are `true`, a naive `UserDefaults.bool(forKey:)` (which reads a missing key as
`false`) would invert Contacts and Calls; "missing" must mean "use the default" per key.

## 2. API (declarations only)

```swift
public enum SoftgramSettings {
    public struct TabVisibility: Equatable {
        public var hidesShadowStorage: Bool
        public var hidesContacts: Bool
        public var hidesCalls: Bool
        public init(hidesShadowStorage: Bool, hidesContacts: Bool, hidesCalls: Bool)
        public static let defaults: TabVisibility   // (false, true, true) in the order above
    }

    // internal (reachable with @testable import TelegramCore); the injectable-UserDefaults pair is the test seam:
    static func loadTabVisibility(from defaults: UserDefaults) -> TabVisibility
    static func storeTabVisibility(_ visibility: TabVisibility, to defaults: UserDefaults)

    public static var currentTabVisibility: TabVisibility { get }          // reads UserDefaults.standard
    public static var tabVisibility: Signal<TabVisibility, NoError> { get } // live, replays the current value first
    public static func setHidesShadowStorageTab(_ hidden: Bool)
    public static func setHidesContactsTab(_ hidden: Bool)
    public static func setHidesCallsTab(_ hidden: Bool)
}
```

## 3. Storage keys and read rules

`UserDefaults` keys (Bool values), exact strings:
- `Softgram.HideShadowStorageTab`
- `Softgram.HideContactsTab`
- `Softgram.HideCallsTab`

`loadTabVisibility(from:)` resolves each field INDEPENDENTLY: if `defaults.object(forKey: key)` is a `Bool` that value is
used; if the key is absent, OR holds any non-Bool value (a String such as `"yes"`, an Array, a Dictionary, ...), that
field falls back to its default (`false`, `true`, `true` respectively). Notes for tests: `UserDefaults.set(1, ...)`
stores an NSNumber, which Swift may bridge to `Bool`; avoid such ambiguous values, use clearly non-Bool ones (strings,
arrays).
Consequences:
- Empty store (new install) -> `.defaults`.
- Existing install whose defaults contain only OTHER Softgram keys (`Softgram.HideAllChatsTab`, `Softgram.GhostModeOptions`,
  `Softgram.SystemAdsEnabled`, ...) -> `.defaults`. Unrelated keys never influence the result.
- Partial store (only some of the three keys present) -> present keys win, absent ones keep their default.
- Wrong-typed value in one key affects only that field.

`storeTabVisibility(_:to:)` writes ALL THREE keys as Bools every time (so a stored value equal to a default is still
written explicitly); `store` then `load` round-trips any of the 8 combinations exactly.

## 4. Writers and the signal

`setHides…Tab(_:)` reads the current visibility from `UserDefaults.standard`, changes that one field, then writes ALL
THREE keys (so the **first write persists all three**, freezing the other two at their then-current values, defaults
included; a later change to the defaults in code can not flip a choice already made) and publishes the new value on the
signal. Only the written field changes; the other two keep their current (possibly default) values.

`tabVisibility` is a live signal backed by a `ValuePromise` with repeated values suppressed: a subscriber gets the value
current at subscription immediately, then a value only when the resulting visibility differs from the previously
published one (setting the same value twice emits once). Its initial value is computed from `UserDefaults.standard` the
first time the setting type is touched in the process; `currentTabVisibility` always re-reads `UserDefaults.standard`.
Test caution: the setters and `currentTabVisibility` touch the real standard defaults of the test process; a test of
them must save and restore the three keys, whereas `load`/`store` with a throwaway `UserDefaults(suiteName: unique)`
(removed in `tearDown` via `removePersistentDomain(forName:)`) is side-effect free and is the preferred way to test
the rules above. (`SoftgramTabSettingsTests.swift` shows the convention.)

## 5. Effect on the tab bar (app root; observable only by UI/manual checks, no unit test seam)

The order of tabs, left to right, is built from these conditions (`TelegramRootController.addRootControllers` /
`updateRootControllers`, both using `currentTabVisibility`):
1. Contacts: shown iff the News tab is NOT shown AND `hidesContacts == false`. (When News is on, Contacts is never shown,
   independent of the switch.)
2. Calls: shown iff the account-level Calls-tab setting `showCallsTab` is true AND `hidesCalls == false`.
3. News: shown iff the news feed is enabled for the account (unchanged by Softgram).
4. Chats: always shown.
5. Shadow Storage: shown iff `hidesShadowStorage == false`; it sits immediately after Chats.
6. Settings: always shown.
Search is placed after the Shadow Storage tab when that is shown, otherwise after Chats.

**Calls tab interplay with `callListSettings`:** the official setting ("Show Calls Tab" in the official settings,
stored in the account manager's shared data under `ApplicationSpecificSharedDataKeys.callListSettings` as
`CallListSettings.showTab`, default true when never set) and the Softgram `hidesCalls` switch are ANDed. The Calls tab
shows only if the official setting is on AND `hidesCalls` is false. With the default `hidesCalls == true` the Calls tab is
hidden even though the official setting defaults to on; a user who turns Softgram's "Hide Calls tab" off still gets no
Calls tab if they have turned the official setting off. Neither setting writes to the other.

**Existing installs:** nothing is migrated. Because absent keys read as defaults, an install that previously showed
Contacts and Calls tabs now has them hidden after updating (until the user turns the switches off), and gains the Shadow
Storage tab. A user who has already changed any switch has all three stored.

**Live changes:** any change to the three values (through the signal) rebuilds the tab bar without restart; if the
currently selected tab disappears, Chats becomes selected (otherwise index 0 would silently select Contacts). The first
signal emission (replayed current value) is ignored by the app root because the tabs were just built from it.

A Softgram settings row "Shadow Storage" opens the Shadow Storage list for users who hid its tab; the older capture
screen row is named "Shadow Storage Settings". These are UI facts and not unit-testable here.
