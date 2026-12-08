import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveResourceSizesTests: XCTestCase {
    private func file(_ id: Int64, resourceSize: Int64?, size: Int64?) -> TelegramMediaFile {
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: id), partialReference: nil, resource: LocalFileMediaResource(fileId: id, size: resourceSize), previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "application/octet-stream", size: size, attributes: [], alternativeRepresentations: [])
    }

    func testNestedWebpageFileUsesFileSizeWhenResourceSizeIsAbsent() {
        let nested = self.file(901, resourceSize: nil, size: 125)
        let content = TelegramMediaWebpageLoadedContent(url: "https://example.com", displayUrl: "example.com", hash: 0, type: nil, websiteName: nil, title: nil, text: nil, embedUrl: nil, embedType: nil, embedSize: nil, duration: nil, author: nil, isMediaLargeByDefault: nil, imageIsVideoCover: false, image: nil, file: nested, story: nil, attributes: [], instantPage: nil)
        let page = TelegramMediaWebpage(webpageId: MediaId(namespace: Namespaces.Media.CloudWebpage, id: 1), content: .Loaded(content))
        XCTAssertEqual(softgramArchiveExpectedResourceSizes([page])[nested.resource.id], 125)
    }

    func testConflictingKnownSizesRejectRegardlessOfTraversalOrder() {
        let first = self.file(902, resourceSize: 10, size: nil)
        let second = self.file(902, resourceSize: nil, size: 20)
        let third = self.file(902, resourceSize: 10, size: nil)
        XCTAssertEqual(softgramArchiveExpectedResourceSizes([first, second, third])[first.resource.id], -1)
        XCTAssertEqual(softgramArchiveExpectedResourceSizes([third, second, first])[first.resource.id], -1)
    }
}
