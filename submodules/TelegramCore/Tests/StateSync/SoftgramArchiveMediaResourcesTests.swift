import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveMediaResourcesTests: XCTestCase {
    private let dimensions = PixelDimensions(width: 10, height: 10)

    private func resource(_ id: Int64) -> LocalFileMediaResource {
        return LocalFileMediaResource(fileId: id, size: 10)
    }

    private func representation(_ id: Int64) -> TelegramMediaImageRepresentation {
        return TelegramMediaImageRepresentation(dimensions: self.dimensions, resource: self.resource(id), progressiveSizes: [], immediateThumbnailData: nil)
    }

    private func image(_ id: Int64, representations: [TelegramMediaImageRepresentation] = [], videoRepresentations: [TelegramMediaImage.VideoRepresentation] = [], video: TelegramMediaFile? = nil) -> TelegramMediaImage {
        return TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: id), representations: representations, videoRepresentations: videoRepresentations, immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [], video: video)
    }

    private func file(_ id: Int64, previews: [TelegramMediaImageRepresentation] = [], thumbnails: [TelegramMediaFile.VideoThumbnail] = [], cover: TelegramMediaImage? = nil, alternatives: [TelegramMediaFile] = []) -> TelegramMediaFile {
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: id), partialReference: nil, resource: self.resource(id), previewRepresentations: previews, videoThumbnails: thumbnails, videoCover: cover, immediateThumbnailData: nil, mimeType: "application/octet-stream", size: 10, attributes: [], alternativeRepresentations: alternatives)
    }

    func testNestedResourcesAreEnumeratedOnceInTraversalOrder() {
        let nested = self.file(7, previews: [self.representation(2)])
        let cover = self.image(100, representations: [self.representation(5)], video: self.file(6))
        let main = self.file(1, previews: [self.representation(2)], thumbnails: [.init(dimensions: self.dimensions, resource: self.resource(3))], cover: cover, alternatives: [nested])
        let image = self.image(101, representations: [self.representation(8)], videoRepresentations: [.init(dimensions: self.dimensions, resource: self.resource(9), startTimestamp: nil)], video: main)

        let ids = softgramArchiveMediaResources([main, image, main]).map(\.id)
        XCTAssertEqual(ids, [1, 2, 3, 5, 6, 7, 8, 9].map { self.resource(Int64($0)).id })
    }

    func testOptionalAndEmptyBranchesDoNotAddResources() {
        XCTAssertTrue(softgramArchiveMediaResources([]).isEmpty)
        XCTAssertTrue(softgramArchiveMediaResources([self.image(1)]).isEmpty)
        XCTAssertEqual(softgramArchiveMediaResources([self.file(4)]).map(\.id), [self.resource(4).id])
    }
}
