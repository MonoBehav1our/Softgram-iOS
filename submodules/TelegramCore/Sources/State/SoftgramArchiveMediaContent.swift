import Foundation
import Postbox

/// A comparison-only resource: access hashes, references and transient size are excluded.
private final class SoftgramContentResource: TelegramMediaResource {
    let id: MediaResourceId
    let size: Int64? = nil

    init(_ id: MediaResourceId) { self.id = id }
    init(decoder: PostboxDecoder) { self.id = MediaResourceId(decoder.decodeStringForKey("id", orElse: "")) }
    func encode(_ encoder: PostboxEncoder) { encoder.encodeString(self.id.stringRepresentation, forKey: "id") }
    func isEqual(to other: MediaResource) -> Bool { return (other as? SoftgramContentResource)?.id == self.id }
}

private func softgramContentRepresentation(_ value: TelegramMediaImageRepresentation) -> TelegramMediaImageRepresentation {
    return TelegramMediaImageRepresentation(dimensions: value.dimensions, resource: SoftgramContentResource(value.resource.id), progressiveSizes: value.progressiveSizes, immediateThumbnailData: value.immediateThumbnailData, hasVideo: value.hasVideo, isPersonal: value.isPersonal, typeHint: value.typeHint)
}

private func softgramContentMedia(_ media: Media) -> Media {
    if let image = media as? TelegramMediaImage {
        return TelegramMediaImage(imageId: image.imageId, representations: image.representations.map(softgramContentRepresentation), videoRepresentations: image.videoRepresentations.map { TelegramMediaImage.VideoRepresentation(dimensions: $0.dimensions, resource: SoftgramContentResource($0.resource.id), startTimestamp: $0.startTimestamp) }, immediateThumbnailData: image.immediateThumbnailData, emojiMarkup: image.emojiMarkup, reference: nil, partialReference: nil, flags: image.flags, video: image.video.flatMap { softgramContentMedia($0) as? TelegramMediaFile })
    } else if let file = media as? TelegramMediaFile {
        return TelegramMediaFile(fileId: file.fileId, partialReference: nil, resource: SoftgramContentResource(file.resource.id), previewRepresentations: file.previewRepresentations.map(softgramContentRepresentation), videoThumbnails: file.videoThumbnails.map { TelegramMediaFile.VideoThumbnail(dimensions: $0.dimensions, resource: SoftgramContentResource($0.resource.id)) }, videoCover: file.videoCover.flatMap { softgramContentMedia($0) as? TelegramMediaImage }, immediateThumbnailData: file.immediateThumbnailData, mimeType: file.mimeType, size: file.size, attributes: file.attributes, alternativeRepresentations: file.alternativeRepresentations.compactMap { softgramContentMedia($0) as? TelegramMediaFile })
    } else if let webpage = media as? TelegramMediaWebpage {
        switch webpage.content {
        case let .Pending(_, url):
            return TelegramMediaWebpage(webpageId: webpage.webpageId, content: .Pending(0, url))
        case let .Loaded(value):
            let content = TelegramMediaWebpageLoadedContent(url: value.url, displayUrl: value.displayUrl, hash: 0, type: value.type, websiteName: value.websiteName, title: value.title, text: value.text, embedUrl: value.embedUrl, embedType: value.embedType, embedSize: value.embedSize, duration: value.duration, author: value.author, isMediaLargeByDefault: value.isMediaLargeByDefault, imageIsVideoCover: value.imageIsVideoCover, image: value.image.flatMap { softgramContentMedia($0) as? TelegramMediaImage }, file: value.file.flatMap { softgramContentMedia($0) as? TelegramMediaFile }, story: nil, attributes: [], instantPage: nil)
            return TelegramMediaWebpage(webpageId: webpage.webpageId, content: .Loaded(content))
        }
    }
    return media
}

/// Stable authored media content, independent of renewable Telegram resource credentials.
func softgramArchiveMediaContent(_ media: [Media]) -> [Data] {
    return media.map { item in
        let encoder = PostboxEncoder()
        encoder.encodeRootObject(softgramContentMedia(item))
        return encoder.makeData()
    }
}
