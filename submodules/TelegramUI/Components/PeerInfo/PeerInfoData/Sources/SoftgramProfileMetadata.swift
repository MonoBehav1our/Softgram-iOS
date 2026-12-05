import Foundation
import AccountContext
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramStringFormatting

public struct SoftgramProfileMetadata: Equatable {
    private static let profileFeatures: Set<SoftgramSettings.Feature> = [
        .showProfileId, .showDataCenter, .showRegistrationDate, .showChatCreationDate
    ]

    private var features: Set<SoftgramSettings.Feature>
    private var channelCreationDate: Int32?

    public static var current: SoftgramProfileMetadata {
        return SoftgramProfileMetadata(features: Set(profileFeatures.filter { SoftgramSettings.isFeatureEnabled($0) }))
    }

    public static func updates(context: AccountContext, peerId: EnginePeer.Id) -> Signal<SoftgramProfileMetadata, NoError> {
        let features = SoftgramSettings.enabledFeatures
        |> map { $0.intersection(profileFeatures) }
        |> distinctUntilChanged

        let channelDate: Signal<Int32?, NoError>
        if peerId.namespace == Namespaces.Peer.CloudChannel {
            channelDate = SoftgramSettings.featureEnabled(.showChatCreationDate)
            |> mapToSignal { enabled -> Signal<Int32?, NoError> in
                guard enabled else {
                    return .single(nil)
                }
                return Signal<Int32?, NoError>.single(nil)
                |> then(channelCreationDate(context: context, peerId: peerId))
            }
        } else {
            channelDate = .single(nil)
        }

        return combineLatest(features, channelDate)
        |> map { features, date in
            SoftgramProfileMetadata(features: features, channelCreationDate: features.contains(.showChatCreationDate) ? date : nil)
        }
        |> distinctUntilChanged
    }

    private static func channelCreationDate(context: AccountContext, peerId: EnginePeer.Id) -> Signal<Int32?, NoError> {
        // Telegram's channel date can be the viewer's join date, and cached
        // channel metadata may retain membership separately from that date.
        let messageId = EngineMessage.Id(peerId: peerId, namespace: Namespaces.Message.Cloud, id: 1)
        return context.engine.messages.getMessagesLoadIfNecessary([messageId])
        |> mapToSignal { result -> Signal<Int32?, GetMessagesError> in
            switch result {
            case .progress:
                return .complete()
            case let .result(messages):
                guard let message = messages.first, message.media.contains(where: {
                    guard let action = $0 as? TelegramMediaAction, case .groupCreated = action.action else {
                        return false
                    }
                    return true
                }), message.timestamp > 0 else {
                    return .single(nil)
                }
                return .single(message.timestamp)
            }
        }
        |> `catch` { _ -> Signal<Int32?, NoError> in
            return .single(nil)
        }
    }

    public struct Row {
        public let id: String
        public let label: String
        public let value: String
    }

    public func rows(data: PeerInfoScreenData?, context: AccountContext, strings: PresentationStrings) -> [Row] {
        guard !self.features.isEmpty, let data, let peer = data.peer else {
            return []
        }

        let unavailable = "Unavailable"
        var rows: [Row] = []
        if self.features.contains(.showProfileId) {
            rows.append(Row(id: "softgramProfileId", label: "Profile ID", value: String(peer.id.id._internalGetInt64Value())))
        }
        if self.features.contains(.showDataCenter) {
            let isOwnProfile = peer.id == context.account.peerId
            let photoResource = peer.smallProfileImage?.resource as? CloudPeerPhotoSizeMediaResource
            let dataCenter = isOwnProfile ? context.account.network.datacenterId : photoResource?.datacenterId
            let value = dataCenter.flatMap { $0 > 0 ? "DC \($0)" : nil } ?? unavailable
            let label = isOwnProfile ? "Account data center" : "Profile photo data center"
            rows.append(Row(id: "softgramDataCenter", label: label, value: value))
        }
        if self.features.contains(.showRegistrationDate), case .user = peer {
            let registrationDate = (data.cachedData as? CachedUserData)?.peerStatusSettings?.registrationDate
            let components = registrationDate?.split(separator: ".", omittingEmptySubsequences: false)
            var value = unavailable
            if let components, components.count == 2, let month = Int32(components[0]), (1 ... 12).contains(month), let year = Int32(components[1]), year > 0 {
                value = stringForMonth(strings: strings, month: month - 1, ofYear: year - 1900)
            }
            rows.append(Row(id: "softgramRegistrationDate", label: strings.Chat_NonContactUser_Registration, value: value))
        }
        if self.features.contains(.showChatCreationDate) {
            let date: Int32?
            switch data.chatPeer ?? peer {
            case let .legacyGroup(group):
                date = group.creationDate
            case .channel:
                date = self.channelCreationDate
            case let .secretChat(chat):
                date = chat.creationDate
            case .user, .community:
                date = nil
            }

            let value = date.flatMap { $0 > 0 ? stringForDate(timestamp: $0, strings: strings) : nil } ?? unavailable
            rows.append(Row(id: "softgramChatCreationDate", label: "Chat creation date", value: value))
        }
        return rows
    }
}
