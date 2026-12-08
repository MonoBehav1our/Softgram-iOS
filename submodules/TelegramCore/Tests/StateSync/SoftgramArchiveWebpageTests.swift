import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveWebpageTests: XCTestCase {
    private func page(image: TelegramMediaImage? = nil, file: TelegramMediaFile? = nil, story: TelegramMediaStory? = nil, attributes: [TelegramMediaWebpageAttribute] = [], instantPage: InstantPage? = nil, embedUrl: String? = nil) -> TelegramMediaWebpage {
        let content = TelegramMediaWebpageLoadedContent(url: "https://example.com/a", displayUrl: "example.com/a", hash: 123, type: "article", websiteName: "Example", title: "Title", text: "Text", embedUrl: embedUrl, embedType: "video", embedSize: PixelDimensions(width: 640, height: 480), duration: 12, author: "Author", isMediaLargeByDefault: true, imageIsVideoCover: true, image: image, file: file, story: story, attributes: attributes, instantPage: instantPage)
        return TelegramMediaWebpage(webpageId: MediaId(namespace: Namespaces.Media.CloudWebpage, id: 8), content: .Loaded(content))
    }

    func testIsolatedWebpageRetainsScalarsAndIsolatesNestedMedia() throws {
        let small = LocalFileMediaResource(fileId: 1, size: 10)
        let large = LocalFileMediaResource(fileId: 2, size: 10)
        let video = LocalFileMediaResource(fileId: 3, size: 10)
        let representations = [(small, Int32(10)), (large, Int32(20))].map { resource, size in
            TelegramMediaImageRepresentation(dimensions: PixelDimensions(width: size, height: size), resource: resource, progressiveSizes: [], immediateThumbnailData: nil)
        }
        let image = TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: 1), representations: representations, immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 3), partialReference: nil, resource: video, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "video/mp4", size: 10, attributes: [], alternativeRepresentations: [])
        let original = self.page(image: image, file: file, attributes: [.unsupported], embedUrl: "https://example.com/embed")
        XCTAssertEqual(softgramArchiveWebpageMedia(original).count, 2)
        XCTAssertEqual(softgramArchivePrimaryResource(original)?.id, video.id)
        XCTAssertEqual(softgramArchivePrimaryResource(image)?.id, large.id)
        let messageId = MessageId(peerId: PeerId(1), namespace: Namespaces.Message.Cloud, id: 9)
        let isolated = softgramIsolatedArchiveWebpage(original, messageId: messageId, generation: UUID().uuidString)
        guard case let .Loaded(before) = original.content, case let .Loaded(after) = isolated.content else { XCTFail("expected loaded pages"); return }
        XCTAssertEqual(isolated.webpageId, original.webpageId)
        XCTAssertEqual(after.url, before.url)
        XCTAssertEqual(after.displayUrl, before.displayUrl)
        XCTAssertEqual(after.hash, before.hash)
        XCTAssertEqual(after.type, before.type)
        XCTAssertEqual(after.websiteName, before.websiteName)
        XCTAssertEqual(after.title, before.title)
        XCTAssertEqual(after.text, before.text)
        XCTAssertEqual(after.embedUrl, before.embedUrl)
        XCTAssertEqual(after.embedType, before.embedType)
        XCTAssertEqual(after.embedSize, before.embedSize)
        XCTAssertEqual(after.duration, before.duration)
        XCTAssertEqual(after.author, before.author)
        XCTAssertEqual(after.isMediaLargeByDefault, before.isMediaLargeByDefault)
        XCTAssertEqual(after.imageIsVideoCover, before.imageIsVideoCover)
        XCTAssertNotEqual(try XCTUnwrap(after.image?.representations.last?.resource.id), large.id)
        XCTAssertNotEqual(try XCTUnwrap(after.file?.resource.id), video.id)
        XCTAssertTrue(after.attributes.isEmpty)
        XCTAssertNil(after.story)
        XCTAssertNil(after.instantPage)
        XCTAssertTrue(softgramArchiveWebpageIsIncomplete(original))
    }

    func testIncompleteConditionsAndPendingPage() {
        let pending = TelegramMediaWebpage(webpageId: MediaId(namespace: Namespaces.Media.CloudWebpage, id: 9), content: .Pending(1, "https://example.com"))
        XCTAssertTrue(softgramArchiveWebpageIsIncomplete(pending))
        XCTAssertTrue(softgramArchiveWebpageMedia(pending).isEmpty)
        XCTAssertNil(softgramArchivePrimaryResource(pending))
        XCTAssertTrue(softgramIsolatedArchiveWebpage(pending, messageId: MessageId(peerId: PeerId(1), namespace: Namespaces.Message.Cloud, id: 1), generation: nil) === pending)
        XCTAssertFalse(softgramArchiveWebpageIsIncomplete(self.page()))
        XCTAssertTrue(softgramArchiveWebpageIsIncomplete(self.page(embedUrl: "https://example.com/embed")))
        XCTAssertTrue(softgramArchiveWebpageIsIncomplete(self.page(attributes: [.unsupported])))
        let story = TelegramMediaStory(storyId: StoryId(peerId: PeerId(1), id: 2), isMention: false)
        XCTAssertTrue(softgramArchiveWebpageIsIncomplete(self.page(story: story)))
        let resource = LocalFileMediaResource(fileId: 5, size: 10)
        let file = TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: 5), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "video/mp4", size: 10, attributes: [], alternativeRepresentations: [])
        XCTAssertFalse(softgramArchiveWebpageIsIncomplete(self.page(file: file, embedUrl: "https://example.com/embed")))
        let instantPage = InstantPage(blocks: [], media: [:], isComplete: true, rtl: false, url: "https://example.com", views: nil)
        XCTAssertTrue(softgramArchiveWebpageIsIncomplete(self.page(instantPage: instantPage)))
    }
}
