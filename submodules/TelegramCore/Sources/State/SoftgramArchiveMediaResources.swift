import Postbox

/// Resources whose identifiers are isolated when an archived image or file is reconstructed.
/// Walk iteratively so deeply nested alternative representations do not exhaust the stack.
func softgramArchiveMediaResources(_ media: [Media]) -> [TelegramMediaResource] {
    enum Item {
        case media(Media)
        case resource(TelegramMediaResource)
    }

    var pending = media.reversed().map { Item.media($0) }
    var visitedMedia = Set<ObjectIdentifier>()
    var seenResources = Set<MediaResourceId>()
    var result: [TelegramMediaResource] = []
    while let item = pending.popLast() {
        switch item {
        case let .resource(resource):
            if seenResources.insert(resource.id).inserted {
                result.append(resource)
            }
        case let .media(media):
            var children: [Item] = []
            if let webpage = media as? TelegramMediaWebpage {
                guard visitedMedia.insert(ObjectIdentifier(webpage)).inserted else { continue }
                children += softgramArchiveWebpageMedia(webpage).map { .media($0) }
            } else if let image = media as? TelegramMediaImage {
                guard visitedMedia.insert(ObjectIdentifier(image)).inserted else { continue }
                children += image.representations.map { .resource($0.resource) }
                children += image.videoRepresentations.map { .resource($0.resource) }
                if let video = image.video { children.append(.media(video)) }
            } else if let file = media as? TelegramMediaFile {
                guard visitedMedia.insert(ObjectIdentifier(file)).inserted else { continue }
                children.append(.resource(file.resource))
                children += file.previewRepresentations.map { .resource($0.resource) }
                children += file.videoThumbnails.map { .resource($0.resource) }
                if let cover = file.videoCover { children.append(.media(cover)) }
                children += file.alternativeRepresentations.map { .media($0) }
            }
            pending.append(contentsOf: children.reversed())
        }
    }
    return result
}
