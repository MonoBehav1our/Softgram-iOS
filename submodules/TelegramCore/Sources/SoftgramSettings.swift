import Foundation
import SwiftSignalKit

public enum SoftgramSettings {
    private static let systemAdsKey = "Softgram.SystemAdsEnabled"
    private static let systemAds = ValuePromise<Bool>(
        !UserDefaults.standard.bool(forKey: systemAdsKey),
        ignoreRepeated: true
    )

    private static let hideAllChatsTabKey = "Softgram.HideAllChatsTab"
    private static let hideAllChats = ValuePromise<Bool>(
        UserDefaults.standard.bool(forKey: hideAllChatsTabKey),
        ignoreRepeated: true
    )

    public struct GhostModeOptions: OptionSet {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public static let enabled = Self(rawValue: 1 << 0)
        public static let messageReads = Self(rawValue: 1 << 1)
        public static let storyViews = Self(rawValue: 1 << 2)
        public static let onlineStatus = Self(rawValue: 1 << 3)
        public static let typing = Self(rawValue: 1 << 4)
        public static let automaticOffline = Self(rawValue: 1 << 5)
        public static let readOnActions = Self(rawValue: 1 << 6)
        public static let delayedSend = Self(rawValue: 1 << 7)
        public static let promptBeforeStories = Self(rawValue: 1 << 9)

        // Keep bit 8 reserved for older installations.
        fileprivate static let retiredOptions = Self(rawValue: 1 << 8)
        fileprivate static let newOptions: Self = [.automaticOffline, .readOnActions, .delayedSend, .promptBeforeStories]
        fileprivate static let defaults: Self = [.enabled, .messageReads, .storyViews, .onlineStatus, .typing, .newOptions]
    }

    private static let legacyGhostModeKey = "Softgram.GhostMode"
    private static let ghostModeKey = "Softgram.GhostModeOptions"
    private static let ghostModeLocksKey = "Softgram.GhostModeLocks"
    private static let storyProtection: GhostModeOptions = [.enabled, .storyViews]
    // Settings and story sessions change on the main queue. Read checks also run on engine queues.
    private static let storyGhostModeOptions = Atomic<[UUID: GhostModeOptions]>(value: [:])
    private static let ghostModeValue = ValuePromise<GhostModeOptions>(currentGhostMode, ignoreRepeated: true)
    private static let ghostModeLocksValue = ValuePromise<GhostModeOptions>(currentGhostModeLocks, ignoreRepeated: true)

    public static var currentGhostMode: GhostModeOptions {
        return storyGhostModeOptions.with { $0.values.reduce(storedGhostMode) { $0.union($1) } }
    }

    private static var storedGhostMode: GhostModeOptions {
        let defaults = UserDefaults.standard
        if let options = defaults.object(forKey: ghostModeKey) as? Int {
            return GhostModeOptions(rawValue: options).subtracting(.retiredOptions)
        }
        if let options = defaults.object(forKey: legacyGhostModeKey) as? Int {
            return GhostModeOptions(rawValue: options).subtracting(.retiredOptions).union(.newOptions)
        }
        return .defaults
    }

    public static var currentGhostModeLocks: GhostModeOptions {
        return GhostModeOptions(rawValue: UserDefaults.standard.integer(forKey: ghostModeLocksKey)).subtracting(.retiredOptions)
    }

    public static var ghostMode: Signal<GhostModeOptions, NoError> {
        return ghostModeValue.get()
    }

    public static var ghostModeLocks: Signal<GhostModeOptions, NoError> {
        return ghostModeLocksValue.get()
    }

    public static func ghostModeHides(_ option: GhostModeOptions) -> Signal<Bool, NoError> {
        return ghostMode
        |> map { $0.contains([.enabled, option]) }
        |> distinctUntilChanged
    }

    public static func setGhostModeOption(_ option: GhostModeOptions, enabled: Bool) {
        let unlockedOptions = option.subtracting(.retiredOptions).subtracting(currentGhostModeLocks)
        var options = storedGhostMode
        if enabled {
            options.formUnion(unlockedOptions)
        } else {
            options.subtract(unlockedOptions)
        }
        UserDefaults.standard.set(options.rawValue, forKey: ghostModeKey)
        let _ = storyGhostModeOptions.modify { sessions in
            return sessions.mapValues { $0.subtracting(unlockedOptions) }
        }
        ghostModeValue.set(currentGhostMode)
    }

    public final class StoryGhostModeSession {
        private let id = UUID()

        fileprivate init(options: GhostModeOptions) {
            let _ = SoftgramSettings.storyGhostModeOptions.modify { sessions in
                var sessions = sessions
                sessions[self.id] = options
                return sessions
            }
            SoftgramSettings.ghostModeValue.set(SoftgramSettings.currentGhostMode)
        }

        deinit {
            let id = self.id
            let removeSession = {
                let _ = SoftgramSettings.storyGhostModeOptions.modify { sessions in
                    var sessions = sessions
                    sessions.removeValue(forKey: id)
                    return sessions
                }
                SoftgramSettings.ghostModeValue.set(SoftgramSettings.currentGhostMode)
            }
            if Thread.isMainThread {
                removeSession()
            } else {
                DispatchQueue.main.async(execute: removeSession)
            }
        }
    }

    public static func beginStoryGhostModeSession(enablingProtection: Bool) -> StoryGhostModeSession? {
        let effectiveOptions = currentGhostMode
        if enablingProtection {
            guard storyProtection.subtracting(effectiveOptions).intersection(currentGhostModeLocks).isEmpty else {
                return nil
            }
        } else {
            guard effectiveOptions.contains(storyProtection) else {
                return nil
            }
        }
        let temporaryOptions = storyProtection.subtracting(storedGhostMode)
        guard !temporaryOptions.isEmpty else {
            return nil
        }
        return StoryGhostModeSession(options: temporaryOptions)
    }

    public static func toggleGhostModeLock(_ option: GhostModeOptions) {
        let locks = currentGhostModeLocks.symmetricDifference(option.subtracting(.retiredOptions))
        UserDefaults.standard.set(locks.rawValue, forKey: ghostModeLocksKey)
        ghostModeLocksValue.set(locks)
    }

    public static let ghostModeSendDelaySeconds: Int32 = 30

    static var usesGhostModeScheduling: Bool {
        return currentGhostMode.contains([.enabled, .delayedSend])
    }

    static func ghostModeScheduleTime(serverTime: TimeInterval) -> Int32 {
        return Int32(clamping: Int64(serverTime.rounded(.up)) + Int64(ghostModeSendDelaySeconds))
    }

    public enum Feature: String, CaseIterable {
        case showProfileId
        case showDataCenter
        case showRegistrationDate
        case showChatCreationDate
        case callConfirmation
        case startWithRearCamera
        case secondsInMessages
        case hideMessageBubbleTails
        case doubleTapToEdit
        case disableChatListSwipeOptions

        fileprivate var key: String {
            return "Softgram.Feature." + self.rawValue
        }
    }

    private static let featureValues = ValuePromise<Set<Feature>>(
        Set(Feature.allCases.filter { UserDefaults.standard.bool(forKey: $0.key) }),
        ignoreRepeated: true
    )

    public static var enabledFeatures: Signal<Set<Feature>, NoError> {
        return featureValues.get()
    }

    public static func isFeatureEnabled(_ feature: Feature) -> Bool {
        return UserDefaults.standard.bool(forKey: feature.key)
    }

    public static func featureEnabled(_ feature: Feature) -> Signal<Bool, NoError> {
        return enabledFeatures |> map { $0.contains(feature) } |> distinctUntilChanged
    }

    public static func setFeatureEnabled(_ feature: Feature, enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: feature.key)
        featureValues.set(Set(Feature.allCases.filter { isFeatureEnabled($0) }))
    }

    public static var hideAllAds: Signal<Bool, NoError> {
        return systemAds.get()
    }

    public static func setHideAllAds(_ hidden: Bool) {
        UserDefaults.standard.set(!hidden, forKey: systemAdsKey)
        systemAds.set(hidden)
    }

    public static var hideAllChatsTab: Signal<Bool, NoError> {
        return hideAllChats.get()
    }

    public static func setHideAllChatsTab(_ hidden: Bool) {
        UserDefaults.standard.set(hidden, forKey: hideAllChatsTabKey)
        hideAllChats.set(hidden)
    }
}
