import Foundation
import SwiftSignalKit

public enum SoftgramSettings {
    private static let systemAdsKey = "Softgram.SystemAdsEnabled"
    private static let systemAds = ValuePromise<Bool>(
        UserDefaults.standard.bool(forKey: systemAdsKey),
        ignoreRepeated: true
    )

    private static let hideAllChatsTabKey = "Softgram.HideAllChatsTab"
    private static let hideAllChats = ValuePromise<Bool>(
        UserDefaults.standard.bool(forKey: hideAllChatsTabKey),
        ignoreRepeated: true
    )

    public static var systemAdsEnabled: Signal<Bool, NoError> {
        return systemAds.get()
    }

    public static func setSystemAdsEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: systemAdsKey)
        systemAds.set(enabled)
    }

    public static var hideAllChatsTab: Signal<Bool, NoError> {
        return hideAllChats.get()
    }

    public static func setHideAllChatsTab(_ hidden: Bool) {
        UserDefaults.standard.set(hidden, forKey: hideAllChatsTabKey)
        hideAllChats.set(hidden)
    }
}
