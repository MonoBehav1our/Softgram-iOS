import Foundation
internal import TelegramApi
import Postbox
import SwiftSignalKit
import MtProtoKit

private typealias SignalKitTimer = SwiftSignalKit.Timer

enum AutomaticOfflineRefreshSource: String {
    case presencePolicy
    case outgoingMessage
    case scheduledMessageAccepted
    case scheduledMessageSent
    case readHistory

    static func sendResult(_ result: Api.Updates) -> Self {
        return result.allUpdates.contains { update in
            if case .updateNewScheduledMessage = update {
                return true
            }
            return false
        } ? .scheduledMessageAccepted : .outgoingMessage
    }
}

private final class AccountPresenceManagerImpl {
    private let queue: Queue
    private let network: Network
    let isPerformingUpdate = ValuePromise<Bool>(false, ignoreRepeated: true)
    
    private var shouldKeepOnlinePresenceDisposable: Disposable?
    private let currentRequestDisposable = MetaDisposable()
    private var onlineTimer: SignalKitTimer?
    
    private var wasOnline = false
    private var wasForcedOffline = false
    private var offlineRequestInFlight = false
    private var needsOfflineRefresh = false
    
    init(queue: Queue, shouldKeepOnlinePresence: Signal<(online: Bool, forceOffline: Bool), NoError>, network: Network) {
        self.queue = queue
        self.network = network
        
        self.shouldKeepOnlinePresenceDisposable = (shouldKeepOnlinePresence
        |> deliverOn(self.queue)).start(next: { [weak self] value in
            guard let `self` = self else {
                return
            }
            let onlineChanged = self.wasOnline != value.online
            let forcedOfflineChanged = self.wasForcedOffline != value.forceOffline
            self.wasOnline = value.online
            self.wasForcedOffline = value.forceOffline
            if onlineChanged {
                self.updatePresence(value.online)
            } else if forcedOfflineChanged {
                // Refresh on both edges while Ghost Mode still requires offline. The
                // foreground edge alone cannot clear presence when the app is leaving.
                self.refreshAutomaticOffline(source: .presencePolicy)
            }
        })
    }
    
    deinit {
        assert(self.queue.isCurrent())
        self.shouldKeepOnlinePresenceDisposable?.dispose()
        self.currentRequestDisposable.dispose()
        self.onlineTimer?.invalidate()
    }
    
    func refreshAutomaticOffline(source: AutomaticOfflineRefreshSource) {
        let ghostMode = SoftgramSettings.currentGhostMode
        guard ghostMode.contains([.enabled, .automaticOffline]) else {
            return
        }
        if source == .readHistory && !ghostMode.contains([.messageReads, .readOnActions]) {
            return
        }
        Logger.shared.log("AccountPresence", "Automatic offline refresh: \(source.rawValue)")
        if self.offlineRequestInFlight {
            // The action may have reached the server after the in-flight status update.
            self.needsOfflineRefresh = true
        } else {
            self.updatePresence(false)
        }
    }

    private func updatePresence(_ isOnline: Bool) {
        let request: Signal<Api.Bool, MTRpcError>
        self.offlineRequestInFlight = !isOnline
        self.needsOfflineRefresh = false
        if isOnline {
            let timer = SignalKitTimer(timeout: 30.0, repeat: false, completion: { [weak self] in
                guard let strongSelf = self else {
                    return
                }
                strongSelf.updatePresence(true)
            }, queue: self.queue)
            self.onlineTimer = timer
            timer.start()
            request = self.network.request(Api.functions.account.updateStatus(offline: .boolFalse))
        } else {
            self.onlineTimer?.invalidate()
            self.onlineTimer = nil
            Logger.shared.log("AccountPresence", "Requesting offline status")
            request = self.network.request(Api.functions.account.updateStatus(offline: .boolTrue))
            |> afterNext { result in
                if case .boolTrue = result {
                    Logger.shared.log("AccountPresence", "Offline status acknowledged")
                } else {
                    Logger.shared.log("AccountPresence", "Offline status returned false")
                }
            }
        }
        self.isPerformingUpdate.set(true)
        self.currentRequestDisposable.set((request
        |> `catch` { error -> Signal<Api.Bool, NoError> in
            if !isOnline {
                Logger.shared.log("AccountPresence", "Offline status request failed (code \(error.errorCode))")
            }
            return .single(.boolFalse)
        }
        |> deliverOn(self.queue)).start(completed: { [weak self] in
            guard let strongSelf = self else {
                return
            }
            strongSelf.offlineRequestInFlight = false
            if strongSelf.needsOfflineRefresh && SoftgramSettings.currentGhostMode.contains([.enabled, .automaticOffline]) {
                strongSelf.updatePresence(false)
                return
            }
            strongSelf.needsOfflineRefresh = false
            strongSelf.isPerformingUpdate.set(false)
        }))
    }
}

final class AccountPresenceManager {
    private let queue = Queue()
    private let impl: QueueLocalObject<AccountPresenceManagerImpl>
    
    init(shouldKeepOnlinePresence: Signal<(online: Bool, forceOffline: Bool), NoError>, network: Network) {
        let queue = self.queue
        self.impl = QueueLocalObject(queue: self.queue, generate: {
            return AccountPresenceManagerImpl(queue: queue, shouldKeepOnlinePresence: shouldKeepOnlinePresence, network: network)
        })
    }

    func refreshAutomaticOffline(source: AutomaticOfflineRefreshSource) {
        self.impl.with { impl in
            impl.refreshAutomaticOffline(source: source)
        }
    }
    
    func isPerformingUpdate() -> Signal<Bool, NoError> {
        return Signal { subscriber in
            let disposable = MetaDisposable()
            self.impl.with { impl in
                disposable.set(impl.isPerformingUpdate.get().start(next: { value in
                    subscriber.putNext(value)
                }))
            }
            return disposable
        }
    }
}
