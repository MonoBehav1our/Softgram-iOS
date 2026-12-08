import Postbox

/// Known byte lengths for resources in the same graph as archive resource traversal.
/// A conflict (or an invalid negative length) is represented by -1 and must fail validation.
func softgramArchiveExpectedResourceSizes(_ media: [Media]) -> [MediaResourceId: Int64] {
    var pending = media
    var visited = Set<ObjectIdentifier>()
    var sizes: [MediaResourceId: Int64] = [:]

    func add(_ resource: TelegramMediaResource, fallback: Int64? = nil) {
        guard let size = resource.size ?? fallback else { return }
        let value = size < 0 ? Int64(-1) : size
        if let old = sizes[resource.id], old != value {
            sizes[resource.id] = -1
        } else {
            sizes[resource.id] = value
        }
    }

    while let item = pending.popLast() {
        if let webpage = item as? TelegramMediaWebpage {
            guard visited.insert(ObjectIdentifier(webpage)).inserted else { continue }
            pending.append(contentsOf: softgramArchiveWebpageMedia(webpage))
        } else if let image = item as? TelegramMediaImage {
            guard visited.insert(ObjectIdentifier(image)).inserted else { continue }
            for representation in image.representations { add(representation.resource) }
            for representation in image.videoRepresentations { add(representation.resource) }
            if let video = image.video { pending.append(video) }
        } else if let file = item as? TelegramMediaFile {
            guard visited.insert(ObjectIdentifier(file)).inserted else { continue }
            add(file.resource, fallback: file.size)
            if let resourceSize = file.resource.size, let fileSize = file.size, resourceSize != fileSize {
                sizes[file.resource.id] = -1
            }
            for representation in file.previewRepresentations { add(representation.resource) }
            for thumbnail in file.videoThumbnails { add(thumbnail.resource) }
            if let cover = file.videoCover { pending.append(cover) }
            pending.append(contentsOf: file.alternativeRepresentations)
        }
    }
    return sizes
}
