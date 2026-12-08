import Foundation
import XCTest
import SwiftSignalKit
@testable import TelegramCore

/// Black-box tests written from docs/contracts/step-b-tab-settings.md only.
/// load/store use a throwaway UserDefaults suite; the setter/signal tests save and restore the real keys.
final class SoftgramTabSettingsContractTests: XCTestCase {
    private typealias TV = SoftgramSettings.TabVisibility

    private let shadowKey = "Softgram.HideShadowStorageTab"
    private let contactsKey = "Softgram.HideContactsTab"
    private let callsKey = "Softgram.HideCallsTab"

    private var suiteName: String!
    private var suite: UserDefaults!

    override func setUp() {
        super.setUp()
        self.suiteName = "SoftgramTabSettingsContractTests." + UUID().uuidString
        self.suite = UserDefaults(suiteName: self.suiteName)
        self.suite.removePersistentDomain(forName: self.suiteName)
    }

    override func tearDown() {
        self.suite.removePersistentDomain(forName: self.suiteName)
        self.suite = nil
        self.suiteName = nil
        super.tearDown()
    }

    private func load() -> TV {
        return SoftgramSettings.loadTabVisibility(from: self.suite)
    }

    private var allCombinations: [TV] {
        var result: [TV] = []
        for a in [false, true] {
            for b in [false, true] {
                for c in [false, true] {
                    result.append(TV(hidesShadowStorage: a, hidesContacts: b, hidesCalls: c))
                }
            }
        }
        return result
    }

    // MARK: Defaults

    func testDefaultsShadowStorageIsShown() {
        XCTAssertFalse(TV.defaults.hidesShadowStorage)
    }

    func testDefaultsContactsIsHidden() {
        XCTAssertTrue(TV.defaults.hidesContacts)
    }

    func testDefaultsCallsIsHidden() {
        XCTAssertTrue(TV.defaults.hidesCalls)
    }

    func testDefaultsEqualsExplicitTriple() {
        XCTAssertEqual(TV.defaults, TV(hidesShadowStorage: false, hidesContacts: true, hidesCalls: true))
    }

    func testMemberwiseInitKeepsFieldOrder() {
        let value = TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false)
        XCTAssertTrue(value.hidesShadowStorage)
        XCTAssertFalse(value.hidesContacts)
        XCTAssertFalse(value.hidesCalls)
    }

    func testEquatableDistinguishesEachField() {
        let base = TV.defaults
        var a = base; a.hidesShadowStorage.toggle()
        var b = base; b.hidesContacts.toggle()
        var c = base; c.hidesCalls.toggle()
        XCTAssertNotEqual(base, a)
        XCTAssertNotEqual(base, b)
        XCTAssertNotEqual(base, c)
        XCTAssertEqual(base, TV.defaults)
    }

    // MARK: Empty / legacy / unrelated stores

    func testEmptyStoreLoadsDefaults() {
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testEmptyStoreDoesNotReadMissingKeysAsFalse() {
        let value = self.load()
        XCTAssertTrue(value.hidesContacts)
        XCTAssertTrue(value.hidesCalls)
    }

    func testLoadDoesNotWriteAnything() {
        _ = self.load()
        XCTAssertNil(self.suite.object(forKey: self.shadowKey))
        XCTAssertNil(self.suite.object(forKey: self.contactsKey))
        XCTAssertNil(self.suite.object(forKey: self.callsKey))
    }

    func testStoreWithOnlyUnrelatedSoftgramKeysLoadsDefaults() {
        self.suite.set(true, forKey: "Softgram.HideAllChatsTab")
        self.suite.set(7, forKey: "Softgram.GhostModeOptions")
        self.suite.set(false, forKey: "Softgram.SystemAdsEnabled")
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testUnrelatedKeysWithOppositeBoolsDoNotInfluence() {
        self.suite.set(false, forKey: "Softgram.HideAllChatsTab")
        self.suite.set(true, forKey: "Softgram.SystemAdsEnabled")
        XCTAssertEqual(self.load(), TV.defaults)
        self.suite.set(true, forKey: "Softgram.HideAllChatsTab")
        self.suite.set(false, forKey: "Softgram.SystemAdsEnabled")
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testSimilarlyNamedKeysDoNotInfluence() {
        self.suite.set(true, forKey: "Softgram.HideShadowStorage")
        self.suite.set(false, forKey: "Softgram.HideContacts")
        self.suite.set(false, forKey: "Softgram.HideCalls")
        self.suite.set(true, forKey: "softgram.hideshadowstoragetab")
        self.suite.set(false, forKey: "softgram.hidecontactstab")
        XCTAssertEqual(self.load(), TV.defaults)
    }

    // MARK: Partial stores

    func testOnlyShadowStorageKeyPresentTrue() {
        self.suite.set(true, forKey: self.shadowKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: true))
    }

    func testOnlyContactsKeyPresentFalse() {
        self.suite.set(false, forKey: self.contactsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: true))
    }

    func testOnlyCallsKeyPresentFalse() {
        self.suite.set(false, forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: false, hidesContacts: true, hidesCalls: false))
    }

    func testOnlyContactsKeyPresentTrueKeepsOtherDefaults() {
        self.suite.set(true, forKey: self.contactsKey)
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testShadowStorageAndContactsPresentCallsDefaults() {
        self.suite.set(true, forKey: self.shadowKey)
        self.suite.set(false, forKey: self.contactsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: true))
    }

    func testContactsAndCallsPresentShadowStorageDefaults() {
        self.suite.set(false, forKey: self.contactsKey)
        self.suite.set(false, forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: false))
    }

    func testShadowStorageAndCallsPresentContactsDefaults() {
        self.suite.set(true, forKey: self.shadowKey)
        self.suite.set(false, forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: false))
    }

    func testPartialStoreMixedWithUnrelatedKeys() {
        self.suite.set(false, forKey: "Softgram.HideAllChatsTab")
        self.suite.set(false, forKey: self.contactsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: true))
    }

    // MARK: Wrong-typed values

    func testStringInShadowStorageKeyFallsBackToDefaultOnly() {
        self.suite.set("yes", forKey: self.shadowKey)
        self.suite.set(false, forKey: self.contactsKey)
        self.suite.set(false, forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: false))
    }

    func testStringInContactsKeyFallsBackToTrueOnly() {
        self.suite.set(true, forKey: self.shadowKey)
        self.suite.set("no", forKey: self.contactsKey)
        self.suite.set(false, forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: false))
    }

    func testStringInCallsKeyFallsBackToTrueOnly() {
        self.suite.set(true, forKey: self.shadowKey)
        self.suite.set(false, forKey: self.contactsKey)
        self.suite.set("no", forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: true))
    }

    func testStringFalseInContactsKeyIsNotTreatedAsBool() {
        self.suite.set("false", forKey: self.contactsKey)
        XCTAssertTrue(self.load().hidesContacts)
    }

    func testStringTrueInShadowStorageKeyIsNotTreatedAsBool() {
        self.suite.set("true", forKey: self.shadowKey)
        XCTAssertFalse(self.load().hidesShadowStorage)
    }

    func testEmptyStringFallsBackToDefault() {
        self.suite.set("", forKey: self.callsKey)
        XCTAssertTrue(self.load().hidesCalls)
    }

    func testArrayValuesFallBackToDefaults() {
        self.suite.set(["a", "b"], forKey: self.shadowKey)
        self.suite.set(["a"], forKey: self.contactsKey)
        self.suite.set([String](), forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testDictionaryValuesFallBackToDefaults() {
        self.suite.set(["k": "v"], forKey: self.shadowKey)
        self.suite.set(["k": "v"], forKey: self.contactsKey)
        self.suite.set([String: String](), forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testDataValuesFallBackToDefaults() {
        self.suite.set(Data([1, 2, 3]), forKey: self.shadowKey)
        self.suite.set(Data([1, 2, 3]), forKey: self.contactsKey)
        self.suite.set(Data(), forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testAllThreeWrongTypedLoadsDefaults() {
        self.suite.set("x", forKey: self.shadowKey)
        self.suite.set(["x"], forKey: self.contactsKey)
        self.suite.set(["x": "y"], forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testWrongTypedValueDoesNotAffectNeighboursInEveryPosition() {
        let wrong: [Any] = ["yes", ["a"], ["k": "v"]]
        for w in wrong {
            self.suite.removePersistentDomain(forName: self.suiteName)
            self.suite.set(w, forKey: self.shadowKey)
            self.suite.set(false, forKey: self.contactsKey)
            self.suite.set(false, forKey: self.callsKey)
            let a = self.load()
            XCTAssertEqual(a, TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: false))

            self.suite.removePersistentDomain(forName: self.suiteName)
            self.suite.set(true, forKey: self.shadowKey)
            self.suite.set(w, forKey: self.contactsKey)
            self.suite.set(false, forKey: self.callsKey)
            let b = self.load()
            XCTAssertEqual(b, TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: false))

            self.suite.removePersistentDomain(forName: self.suiteName)
            self.suite.set(true, forKey: self.shadowKey)
            self.suite.set(false, forKey: self.contactsKey)
            self.suite.set(w, forKey: self.callsKey)
            let c = self.load()
            XCTAssertEqual(c, TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: true))
        }
    }

    // MARK: Explicit values

    func testAllEightExplicitCombinationsLoadExactly() {
        for expected in self.allCombinations {
            self.suite.set(expected.hidesShadowStorage, forKey: self.shadowKey)
            self.suite.set(expected.hidesContacts, forKey: self.contactsKey)
            self.suite.set(expected.hidesCalls, forKey: self.callsKey)
            XCTAssertEqual(self.load(), expected)
        }
    }

    func testExplicitValuesEqualToDefaultsLoadAsDefaults() {
        self.suite.set(false, forKey: self.shadowKey)
        self.suite.set(true, forKey: self.contactsKey)
        self.suite.set(true, forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV.defaults)
    }

    func testExplicitOppositeOfEveryDefault() {
        self.suite.set(true, forKey: self.shadowKey)
        self.suite.set(false, forKey: self.contactsKey)
        self.suite.set(false, forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false))
    }

    func testKeysAreIndependentOneFlippedAtATime() {
        self.suite.set(false, forKey: self.shadowKey)
        self.suite.set(true, forKey: self.contactsKey)
        self.suite.set(true, forKey: self.callsKey)
        self.suite.set(true, forKey: self.shadowKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: true))
        self.suite.set(false, forKey: self.contactsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: true))
        self.suite.set(false, forKey: self.callsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false))
    }

    func testLoadIsRepeatableAndPure() {
        self.suite.set(true, forKey: self.shadowKey)
        let first = self.load()
        let second = self.load()
        XCTAssertEqual(first, second)
    }

    func testRemovingKeyReturnsFieldToDefault() {
        self.suite.set(true, forKey: self.shadowKey)
        self.suite.set(false, forKey: self.contactsKey)
        self.suite.set(false, forKey: self.callsKey)
        self.suite.removeObject(forKey: self.contactsKey)
        XCTAssertEqual(self.load(), TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: false))
    }

    // MARK: Store

    func testStoreWritesAllThreeKeysAsBoolsForEveryCombination() {
        for value in self.allCombinations {
            self.suite.removePersistentDomain(forName: self.suiteName)
            SoftgramSettings.storeTabVisibility(value, to: self.suite)
            XCTAssertEqual(self.suite.object(forKey: self.shadowKey) as? Bool, value.hidesShadowStorage)
            XCTAssertEqual(self.suite.object(forKey: self.contactsKey) as? Bool, value.hidesContacts)
            XCTAssertEqual(self.suite.object(forKey: self.callsKey) as? Bool, value.hidesCalls)
        }
    }

    func testStoreDefaultsStillWritesAllThreeKeysExplicitly() {
        SoftgramSettings.storeTabVisibility(TV.defaults, to: self.suite)
        XCTAssertNotNil(self.suite.object(forKey: self.shadowKey))
        XCTAssertNotNil(self.suite.object(forKey: self.contactsKey))
        XCTAssertNotNil(self.suite.object(forKey: self.callsKey))
        XCTAssertEqual(self.suite.bool(forKey: self.shadowKey), false)
        XCTAssertEqual(self.suite.bool(forKey: self.contactsKey), true)
        XCTAssertEqual(self.suite.bool(forKey: self.callsKey), true)
    }

    func testStoreThenLoadRoundTripsAllEightCombinations() {
        for value in self.allCombinations {
            SoftgramSettings.storeTabVisibility(value, to: self.suite)
            XCTAssertEqual(self.load(), value)
        }
    }

    func testRoundTripOnFreshStorePerCombination() {
        for value in self.allCombinations {
            self.suite.removePersistentDomain(forName: self.suiteName)
            SoftgramSettings.storeTabVisibility(value, to: self.suite)
            XCTAssertEqual(self.load(), value)
        }
    }

    func testStoreOverwritesWrongTypedValues() {
        self.suite.set("yes", forKey: self.shadowKey)
        self.suite.set(["a"], forKey: self.contactsKey)
        self.suite.set(["k": "v"], forKey: self.callsKey)
        let value = TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false)
        SoftgramSettings.storeTabVisibility(value, to: self.suite)
        XCTAssertEqual(self.suite.object(forKey: self.shadowKey) as? Bool, true)
        XCTAssertEqual(self.suite.object(forKey: self.contactsKey) as? Bool, false)
        XCTAssertEqual(self.suite.object(forKey: self.callsKey) as? Bool, false)
        XCTAssertEqual(self.load(), value)
    }

    func testStoreDoesNotTouchUnrelatedKeys() {
        self.suite.set(true, forKey: "Softgram.HideAllChatsTab")
        self.suite.set("keep", forKey: "Other.Key")
        SoftgramSettings.storeTabVisibility(TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false), to: self.suite)
        XCTAssertEqual(self.suite.object(forKey: "Softgram.HideAllChatsTab") as? Bool, true)
        XCTAssertEqual(self.suite.string(forKey: "Other.Key"), "keep")
    }

    func testStoreTwiceKeepsLastValue() {
        SoftgramSettings.storeTabVisibility(TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: true), to: self.suite)
        let last = TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: false)
        SoftgramSettings.storeTabVisibility(last, to: self.suite)
        XCTAssertEqual(self.load(), last)
    }

    func testStoreInOneSuiteDoesNotLeakIntoAnother() {
        let otherName = self.suiteName + ".other"
        let other = UserDefaults(suiteName: otherName)!
        defer { other.removePersistentDomain(forName: otherName) }
        SoftgramSettings.storeTabVisibility(TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false), to: self.suite)
        XCTAssertEqual(SoftgramSettings.loadTabVisibility(from: other), TV.defaults)
    }

    // MARK: Real standard defaults: setters, currentTabVisibility, signal

    private struct SavedStandard {
        var values: [String: Any?]
        var visibility: TV
    }

    private func saveStandard() -> SavedStandard {
        var values: [String: Any?] = [:]
        for key in [self.shadowKey, self.contactsKey, self.callsKey] {
            values[key] = UserDefaults.standard.object(forKey: key)
        }
        return SavedStandard(values: values, visibility: SoftgramSettings.currentTabVisibility)
    }

    private func restoreStandard(_ saved: SavedStandard) {
        // Republish the original visibility on the signal, then put the raw keys back exactly as they were.
        SoftgramSettings.setHidesShadowStorageTab(saved.visibility.hidesShadowStorage)
        SoftgramSettings.setHidesContactsTab(saved.visibility.hidesContacts)
        SoftgramSettings.setHidesCallsTab(saved.visibility.hidesCalls)
        for (key, value) in saved.values {
            if let value = value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private func withStandardDefaults(_ body: () -> Void) {
        let saved = self.saveStandard()
        defer { self.restoreStandard(saved) }
        body()
    }

    private func clearStandardKeys() {
        for key in [self.shadowKey, self.contactsKey, self.callsKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func testCurrentTabVisibilityOnEmptyStandardDefaultsIsDefaults() {
        self.withStandardDefaults {
            self.clearStandardKeys()
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV.defaults)
        }
    }

    func testCurrentTabVisibilityRereadsStandardDefaultsEveryTime() {
        self.withStandardDefaults {
            self.clearStandardKeys()
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV.defaults)
            UserDefaults.standard.set(true, forKey: self.shadowKey)
            UserDefaults.standard.set(false, forKey: self.contactsKey)
            UserDefaults.standard.set(false, forKey: self.callsKey)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false))
            UserDefaults.standard.set("junk", forKey: self.shadowKey)
            XCTAssertFalse(SoftgramSettings.currentTabVisibility.hidesShadowStorage)
        }
    }

    func testSetHidesShadowStorageOnEmptyStorePersistsAllThreeKeys() {
        self.withStandardDefaults {
            self.clearStandardKeys()
            SoftgramSettings.setHidesShadowStorageTab(true)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.shadowKey) as? Bool, true)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.contactsKey) as? Bool, true)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.callsKey) as? Bool, true)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: true))
        }
    }

    func testSetHidesContactsOnEmptyStorePersistsAllThreeKeysAndKeepsOthers() {
        self.withStandardDefaults {
            self.clearStandardKeys()
            SoftgramSettings.setHidesContactsTab(false)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.shadowKey) as? Bool, false)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.contactsKey) as? Bool, false)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.callsKey) as? Bool, true)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: true))
        }
    }

    func testSetHidesCallsOnEmptyStorePersistsAllThreeKeysAndKeepsOthers() {
        self.withStandardDefaults {
            self.clearStandardKeys()
            SoftgramSettings.setHidesCallsTab(false)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.shadowKey) as? Bool, false)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.contactsKey) as? Bool, true)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.callsKey) as? Bool, false)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: false, hidesContacts: true, hidesCalls: false))
        }
    }

    func testSettingAFieldToItsDefaultStillPersistsAllThreeKeys() {
        self.withStandardDefaults {
            self.clearStandardKeys()
            SoftgramSettings.setHidesCallsTab(true)
            XCTAssertNotNil(UserDefaults.standard.object(forKey: self.shadowKey))
            XCTAssertNotNil(UserDefaults.standard.object(forKey: self.contactsKey))
            XCTAssertNotNil(UserDefaults.standard.object(forKey: self.callsKey))
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV.defaults)
        }
    }

    func testSettersChangeOnlyTheirOwnField() {
        self.withStandardDefaults {
            SoftgramSettings.setHidesShadowStorageTab(false)
            SoftgramSettings.setHidesContactsTab(false)
            SoftgramSettings.setHidesCallsTab(false)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: false))
            SoftgramSettings.setHidesShadowStorageTab(true)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false))
            SoftgramSettings.setHidesContactsTab(true)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: false))
            SoftgramSettings.setHidesCallsTab(true)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: true))
            SoftgramSettings.setHidesShadowStorageTab(false)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: false, hidesContacts: true, hidesCalls: true))
        }
    }

    func testSetterWithPartialStoreKeepsPresentValuesAndFreezesDefaults() {
        self.withStandardDefaults {
            self.clearStandardKeys()
            UserDefaults.standard.set(false, forKey: self.contactsKey)
            SoftgramSettings.setHidesShadowStorageTab(true)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.shadowKey) as? Bool, true)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.contactsKey) as? Bool, false)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.callsKey) as? Bool, true)
        }
    }

    func testSetterOverWrongTypedNeighbourWritesItsDefaultAsBool() {
        self.withStandardDefaults {
            self.clearStandardKeys()
            UserDefaults.standard.set("junk", forKey: self.callsKey)
            SoftgramSettings.setHidesContactsTab(false)
            XCTAssertEqual(UserDefaults.standard.object(forKey: self.callsKey) as? Bool, true)
            XCTAssertEqual(SoftgramSettings.currentTabVisibility, TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: true))
        }
    }

    func testSetterWritesAreVisibleToLoadFromStandard() {
        self.withStandardDefaults {
            SoftgramSettings.setHidesShadowStorageTab(true)
            SoftgramSettings.setHidesContactsTab(false)
            SoftgramSettings.setHidesCallsTab(false)
            XCTAssertEqual(SoftgramSettings.loadTabVisibility(from: UserDefaults.standard), SoftgramSettings.currentTabVisibility)
        }
    }

    func testSetterDoesNotWriteIntoUnrelatedSuite() {
        self.withStandardDefaults {
            SoftgramSettings.setHidesCallsTab(false)
            XCTAssertNil(self.suite.object(forKey: self.callsKey))
        }
    }

    // MARK: Signal

    private final class Box<T> {
        var values: [T] = []
        let lock = NSLock()
        func append(_ value: T) {
            self.lock.lock(); self.values.append(value); self.lock.unlock()
        }
        var snapshot: [T] {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.values
        }
    }

    private func normalise() {
        SoftgramSettings.setHidesShadowStorageTab(false)
        SoftgramSettings.setHidesContactsTab(true)
        SoftgramSettings.setHidesCallsTab(true)
    }

    func testSignalReplaysCurrentValueOnSubscription() {
        self.withStandardDefaults {
            self.normalise()
            let box = Box<TV>()
            let disposable = SoftgramSettings.tabVisibility.start(next: { box.append($0) })
            defer { disposable.dispose() }
            XCTAssertEqual(box.snapshot, [TV.defaults])
        }
    }

    func testSignalReplaysLatestValueToLateSubscriber() {
        self.withStandardDefaults {
            self.normalise()
            SoftgramSettings.setHidesCallsTab(false)
            let box = Box<TV>()
            let disposable = SoftgramSettings.tabVisibility.start(next: { box.append($0) })
            defer { disposable.dispose() }
            XCTAssertEqual(box.snapshot, [TV(hidesShadowStorage: false, hidesContacts: true, hidesCalls: false)])
        }
    }

    func testSignalEmitsAfterEachSetterWithOnlyThatFieldChanged() {
        self.withStandardDefaults {
            self.normalise()
            let box = Box<TV>()
            let disposable = SoftgramSettings.tabVisibility.start(next: { box.append($0) })
            defer { disposable.dispose() }
            SoftgramSettings.setHidesShadowStorageTab(true)
            SoftgramSettings.setHidesContactsTab(false)
            SoftgramSettings.setHidesCallsTab(false)
            XCTAssertEqual(box.snapshot, [
                TV(hidesShadowStorage: false, hidesContacts: true, hidesCalls: true),
                TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: true),
                TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: true),
                TV(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false)
            ])
        }
    }

    func testSignalSuppressesRepeatedSameValueWrites() {
        self.withStandardDefaults {
            self.normalise()
            let box = Box<TV>()
            let disposable = SoftgramSettings.tabVisibility.start(next: { box.append($0) })
            defer { disposable.dispose() }
            SoftgramSettings.setHidesContactsTab(false)
            SoftgramSettings.setHidesContactsTab(false)
            XCTAssertEqual(box.snapshot.count, 2)
            XCTAssertEqual(box.snapshot.last, TV(hidesShadowStorage: false, hidesContacts: false, hidesCalls: true))
        }
    }

    func testSignalDoesNotEmitWhenSettingCurrentValue() {
        self.withStandardDefaults {
            self.normalise()
            let box = Box<TV>()
            let disposable = SoftgramSettings.tabVisibility.start(next: { box.append($0) })
            defer { disposable.dispose() }
            SoftgramSettings.setHidesShadowStorageTab(false)
            SoftgramSettings.setHidesContactsTab(true)
            SoftgramSettings.setHidesCallsTab(true)
            XCTAssertEqual(box.snapshot, [TV.defaults])
        }
    }

    func testSignalEmitsAgainWhenValueReturnsToEarlierOne() {
        self.withStandardDefaults {
            self.normalise()
            let box = Box<TV>()
            let disposable = SoftgramSettings.tabVisibility.start(next: { box.append($0) })
            defer { disposable.dispose() }
            SoftgramSettings.setHidesCallsTab(false)
            SoftgramSettings.setHidesCallsTab(true)
            XCTAssertEqual(box.snapshot, [TV.defaults, TV(hidesShadowStorage: false, hidesContacts: true, hidesCalls: false), TV.defaults])
        }
    }

    func testSignalSecondSubscriberGetsReplayIndependently() {
        self.withStandardDefaults {
            self.normalise()
            let first = Box<TV>()
            let second = Box<TV>()
            let d1 = SoftgramSettings.tabVisibility.start(next: { first.append($0) })
            SoftgramSettings.setHidesShadowStorageTab(true)
            let d2 = SoftgramSettings.tabVisibility.start(next: { second.append($0) })
            defer { d1.dispose(); d2.dispose() }
            let expected = TV(hidesShadowStorage: true, hidesContacts: true, hidesCalls: true)
            XCTAssertEqual(second.snapshot, [expected])
            XCTAssertEqual(first.snapshot.last, expected)
        }
    }

    func testDisposedSubscriberReceivesNothingMore() {
        self.withStandardDefaults {
            self.normalise()
            let box = Box<TV>()
            let disposable = SoftgramSettings.tabVisibility.start(next: { box.append($0) })
            disposable.dispose()
            SoftgramSettings.setHidesContactsTab(false)
            XCTAssertEqual(box.snapshot.count, 1)
        }
    }

    func testSignalLastValueMatchesCurrentTabVisibilityAfterWrites() {
        self.withStandardDefaults {
            self.normalise()
            let box = Box<TV>()
            let disposable = SoftgramSettings.tabVisibility.start(next: { box.append($0) })
            defer { disposable.dispose() }
            SoftgramSettings.setHidesShadowStorageTab(true)
            SoftgramSettings.setHidesCallsTab(false)
            XCTAssertEqual(box.snapshot.last, SoftgramSettings.currentTabVisibility)
        }
    }
}
