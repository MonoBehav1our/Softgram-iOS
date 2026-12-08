import Postbox

func softgramArchivePrimaryResource(_ media: Media) -> TelegramMediaResource? {
    if let file = media as? TelegramMediaFile {
        return file.resource
    } else if let image = media as? TelegramMediaImage {
        if let representation = image.representations.max(by: { Int64($0.dimensions.width) * Int64($0.dimensions.height) < Int64($1.dimensions.width) * Int64($1.dimensions.height) }) {
            return representation.resource
        }
        if let video = image.videoRepresentations.max(by: { Int64($0.dimensions.width) * Int64($0.dimensions.height) < Int64($1.dimensions.width) * Int64($1.dimensions.height) }) {
            return video.resource
        }
        return image.video?.resource
    } else if let webpage = media as? TelegramMediaWebpage, case let .Loaded(content) = webpage.content {
        return content.file?.resource ?? content.image.flatMap { softgramArchivePrimaryResource($0) }
    }
    return nil
}

func softgramArchiveWebpageMedia(_ webpage: TelegramMediaWebpage) -> [Media] {
    guard case let .Loaded(content) = webpage.content else { return [] }
    var result: [Media] = []
    if let image = content.image { result.append(image) }
    if let file = content.file { result.append(file) }
    return result
}

func softgramIsolatedArchiveWebpage(_ webpage: TelegramMediaWebpage, messageId: MessageId, generation: String?) -> TelegramMediaWebpage {
    guard case let .Loaded(content) = webpage.content else { return webpage }
    let copy = TelegramMediaWebpageLoadedContent(
        url: content.url, displayUrl: content.displayUrl, hash: content.hash, type: content.type,
        websiteName: content.websiteName, title: content.title, text: content.text,
        embedUrl: content.embedUrl, embedType: content.embedType, embedSize: content.embedSize,
        duration: content.duration, author: content.author, isMediaLargeByDefault: content.isMediaLargeByDefault,
        imageIsVideoCover: content.imageIsVideoCover,
        image: content.image.flatMap { SoftgramShadowMedia.isolatedMedia($0, messageId: messageId, generation: generation) as? TelegramMediaImage },
        file: content.file.flatMap { SoftgramShadowMedia.isolatedMedia($0, messageId: messageId, generation: generation) as? TelegramMediaFile },
        story: nil, attributes: [], instantPage: nil
    )
    return TelegramMediaWebpage(webpageId: webpage.webpageId, content: .Loaded(copy))
}

func softgramArchiveWebpageIsIncomplete(_ webpage: TelegramMediaWebpage) -> Bool {
    guard case let .Loaded(content) = webpage.content else { return true }
    return content.story != nil || content.instantPage != nil || !content.attributes.isEmpty || (content.embedUrl != nil && content.file == nil)
}
