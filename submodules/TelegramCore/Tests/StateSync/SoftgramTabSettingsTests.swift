import Foundation
import XCTest
@testable import TelegramCore

/// Tab visibility lives in UserDefaults like the other Softgram switches. Contacts and Calls default to hidden and
/// Shadow Storage to shown, so "no stored value" must not be read as `false` for all three.
final class SoftgramTabSettingsTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        self.suiteName = "SoftgramTabSettingsTests." + UUID().uuidString
        self.defaults = UserDefaults(suiteName: self.suiteName)
        self.defaults.removePersistentDomain(forName: self.suiteName)
    }

    override func tearDown() {
        self.defaults.removePersistentDomain(forName: self.suiteName)
        self.defaults = nil
        super.tearDown()
    }

    func testDefaultsHideContactsAndCallsAndShowShadowStorage() {
        let defaults = SoftgramSettings.TabVisibility.defaults
        XCTAssertFalse(defaults.hidesShadowStorage)
        XCTAssertTrue(defaults.hidesContacts)
        XCTAssertTrue(defaults.hidesCalls)
    }

    func testEmptyStoreOfExistingInstallUsesDefaults() {
        XCTAssertEqual(SoftgramSettings.loadTabVisibility(from: self.defaults), .defaults)
    }

    func testLegacyStoreWithOnlyOtherSoftgramKeysUsesDefaults() {
        self.defaults.set(true, forKey: "Softgram.HideAllChatsTab")
        self.defaults.set(true, forKey: "Softgram.Feature.showProfileId")
        self.defaults.set(true, forKey: "Softgram.SystemAdsEnabled")
        self.defaults.set(255, forKey: "Softgram.GhostModeOptions")
        XCTAssertEqual(SoftgramSettings.loadTabVisibility(from: self.defaults), .defaults)
    }

    func testExplicitValuesWinOverDefaults() {
        let custom = SoftgramSettings.TabVisibility(hidesShadowStorage: true, hidesContacts: false, hidesCalls: false)
        SoftgramSettings.storeTabVisibility(custom, to: self.defaults)
        XCTAssertEqual(SoftgramSettings.loadTabVisibility(from: self.defaults), custom)
    }

    func testExplicitlyStoredDefaultsRoundTrip() {
        SoftgramSettings.storeTabVisibility(.defaults, to: self.defaults)
        XCTAssertEqual(SoftgramSettings.loadTabVisibility(from: self.defaults), .defaults)
        XCTAssertEqual(self.defaults.object(forKey: "Softgram.HideContactsTab") as? Bool, true)
        XCTAssertEqual(self.defaults.object(forKey: "Softgram.HideCallsTab") as? Bool, true)
        XCTAssertEqual(self.defaults.object(forKey: "Softgram.HideShadowStorageTab") as? Bool, false)
    }

    func testPartialStoreKeepsDefaultForMissingKeys() {
        self.defaults.set(false, forKey: "Softgram.HideContactsTab")
        let visibility = SoftgramSettings.loadTabVisibility(from: self.defaults)
        XCTAssertFalse(visibility.hidesContacts)
        XCTAssertTrue(visibility.hidesCalls)
        XCTAssertFalse(visibility.hidesShadowStorage)
    }

    func testValueOfWrongTypeFallsBackToDefault() {
        self.defaults.set("yes", forKey: "Softgram.HideCallsTab")
        self.defaults.set(["x"], forKey: "Softgram.HideContactsTab")
        let visibility = SoftgramSettings.loadTabVisibility(from: self.defaults)
        XCTAssertTrue(visibility.hidesCalls)
        XCTAssertTrue(visibility.hidesContacts)
    }
}
