import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class SoftgramArchiveMediaContentTests: XCTestCase {
    private func file(id: Int64 = 10, hash: Int64, reference: Data, name: String = "a.txt") -> TelegramMediaFile {
        let resource = CloudDocumentMediaResource(datacenterId: 1, fileId: id, accessHash: hash, size: 12, fileReference: reference, fileName: name)
        return TelegramMediaFile(fileId: MediaId(namespace: Namespaces.Media.CloudFile, id: id), partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [], immediateThumbnailData: nil, mimeType: "text/plain", size: 12, attributes: [.FileName(fileName: name)], alternativeRepresentations: [])
    }

    func testRenewedDocumentCredentialsKeepSignatureButAuthoredChangesDoNot() {
        let first = self.file(hash: 1, reference: Data([1]))
        let renewed = self.file(hash: 2, reference: Data([2]))
        XCTAssertEqual(first.resource.id, renewed.resource.id)
        XCTAssertEqual(softgramArchiveMediaContent([first]), softgramArchiveMediaContent([renewed]))
        XCTAssertNotEqual(softgramArchiveMediaContent([first]), softgramArchiveMediaContent([self.file(id: 11, hash: 1, reference: Data([1]))]))
        XCTAssertNotEqual(softgramArchiveMediaContent([first]), softgramArchiveMediaContent([self.file(hash: 1, reference: Data([1]), name: "b.txt")]))
    }

    func testNestedWebpagePhotoAndFileCredentialRenewalIsStable() {
        func page(hash: Int64, version: UInt8) -> TelegramMediaWebpage {
            let resource = CloudPhotoSizeMediaResource(datacenterId: 1, photoId: 100, accessHash: hash, sizeSpec: "x", size: 10, fileReference: Data([version]))
            let rep = TelegramMediaImageRepresentation(dimensions: PixelDimensions(width: 20, height: 20), resource: resource, progressiveSizes: [], immediateThumbnailData: nil)
            let image = TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: 100), representations: [rep], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
            let content = TelegramMediaWebpageLoadedContent(url: "https://example.com", displayUrl: "example.com", hash: Int32(version), type: nil, websiteName: nil, title: "Title", text: nil, embedUrl: nil, embedType: nil, embedSize: nil, duration: nil, author: nil, isMediaLargeByDefault: nil, imageIsVideoCover: false, image: image, file: self.file(hash: hash, reference: Data([version])), story: nil, attributes: [], instantPage: nil)
            return TelegramMediaWebpage(webpageId: MediaId(namespace: Namespaces.Media.CloudWebpage, id: 8), content: .Loaded(content))
        }
        XCTAssertEqual(softgramArchiveMediaContent([page(hash: 1, version: 1)]), softgramArchiveMediaContent([page(hash: 2, version: 2)]))
    }
}
