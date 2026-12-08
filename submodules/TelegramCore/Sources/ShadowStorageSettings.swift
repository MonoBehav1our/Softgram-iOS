import Foundation
import SwiftSignalKit

/// Local preferences. Media retention and the storage limit require the Shadow Storage backend.
public enum ShadowStorageSettings {
    public enum Option: String, CaseIterable {
        case deletedMessages
        case editHistory
        case deletedChats
        case secretChats
    }

    private static let limitKey = "Softgram.ShadowStorage.LimitGB"
    private static let revision = Atomic<Int>(value: 0)
    private static let promise = ValuePromise<Int>(0, ignoreRepeated: true)
    private static let storage = Atomic<UserDefaults>(value: .standard)

    /// Call in the main app and notification extension before accessing archive settings.
    public static func configure(appGroupIdentifier: String) {
        guard let sharedDefaults = UserDefaults(suiteName: appGroupIdentifier) else { return }
        let _ = storage.swap(sharedDefaults)
    }

    private static var defaults: UserDefaults {
        return storage.with { $0 }
    }

    public static var changes: Signal<Int, NoError> {
        return promise.get()
    }

    public static func isEnabled(_ option: Option) -> Bool {
        let key = "Softgram.ShadowStorage." + option.rawValue
        return defaults.object(forKey: key) as? Bool ?? defaultEnabled(option)
    }

    // The secret-chat switch was previously disabled in the UI, so a missing preference is
    // not consent to retain its contents. Existing explicit choices remain unchanged.
    static func defaultEnabled(_ option: Option) -> Bool {
        return option != .secretChats
    }

    public static func setEnabled(_ option: Option, enabled: Bool) {
        defaults.set(enabled, forKey: "Softgram.ShadowStorage." + option.rawValue)
        publish()
    }

    /// LEGACY (step F1): the old global Shadow Storage limit. It is no longer shown in the UI and nothing reads it for
    /// eviction or for the deletion preparation any more (no global limit; copies are removed only by the user). The
    /// stored preference is kept untouched so a downgrade still finds it. Nil represents unlimited storage.
    public static var limitGigabytes: Int? {
        guard let value = defaults.object(forKey: limitKey) as? Int else {
            return 5
        }
        return value == 0 ? nil : max(1, value)
    }

    public static func setLimitGigabytes(_ value: Int?) {
        defaults.set(value.map { max(1, $0) } ?? 0, forKey: limitKey)
        publish()
    }

    private static func publish() {
        let value = revision.modify { $0 + 1 }
        promise.set(value)
    }
}
