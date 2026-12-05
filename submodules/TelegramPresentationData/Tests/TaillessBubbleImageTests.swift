import Foundation
import UIKit
import XCTest
import TelegramCore
import TelegramPresentationData

// Without bubble mode outgoing bubbles keep their shape and corners but lose the tail (spec 5.2).
final class TaillessBubbleImageTests: XCTestCase {
    private func bubble(neighbors: MessageBubbleImageNeighbors, tail: Bool) -> Data {
        let chat = makeDefaultPresentationTheme(reference: .dayClassic, serviceBackgroundColor: nil).chat
        let image = messageBubbleImage(maxCornerRadius: 16.0, minCornerRadius: 8.0, incoming: false, fillColor: .red, strokeColor: .clear, neighbors: neighbors, theme: chat, wallpaper: .color(0xffffff), knockout: false, tail: tail)
        return image.pngData()!
    }

    func testTaillessOutgoingBubbleKeepsItsShapeAndLosesTheTail() {
        let tailless = self.bubble(neighbors: .none, tail: false)
        // A lone bubble without its tail is the bubble a context menu lifts: every corner round, no tail.
        XCTAssertEqual(tailless, self.bubble(neighbors: .extracted, tail: true))
        XCTAssertNotEqual(tailless, self.bubble(neighbors: .none, tail: true))
        // Merged corners stay as they are.
        XCTAssertNotEqual(self.bubble(neighbors: .bottom, tail: false), self.bubble(neighbors: .extracted, tail: true))
    }

    func testHideTailsRebuildsCachedIncomingAndOutgoingBubbleGraphics() {
        let theme = makeDefaultPresentationTheme(reference: .dayClassic, serviceBackgroundColor: nil)
        let wallpaper = TelegramWallpaper.color(0xffffff)
        var corners = PresentationChatBubbleCorners(mainRadius: 16.0, auxiliaryRadius: 8.0, mergeBubbleCorners: true)
        let original = PresentationResourcesChat.principalGraphics(theme: theme, wallpaper: wallpaper, bubbleCorners: corners)

        corners.hideTails = true
        let tailless = PresentationResourcesChat.principalGraphics(theme: theme, wallpaper: wallpaper, bubbleCorners: corners)

        XCTAssertNotEqual(original.chatMessageBackgroundIncomingMaskImage.pngData(), tailless.chatMessageBackgroundIncomingMaskImage.pngData())
        XCTAssertNotEqual(original.chatMessageBackgroundOutgoingMaskImage.pngData(), tailless.chatMessageBackgroundOutgoingMaskImage.pngData())
        XCTAssertNotEqual(original.chatMessageBackgroundIncomingMergedBottomMaskImage.pngData(), tailless.chatMessageBackgroundIncomingMergedBottomMaskImage.pngData())
        XCTAssertNotEqual(original.chatMessageBackgroundOutgoingMergedBottomMaskImage.pngData(), tailless.chatMessageBackgroundOutgoingMergedBottomMaskImage.pngData())
        XCTAssertEqual(original.chatMessageBackgroundIncomingMergedBothMaskImage.pngData(), tailless.chatMessageBackgroundIncomingMergedBothMaskImage.pngData())
        XCTAssertEqual(original.chatMessageBackgroundOutgoingMergedBothMaskImage.pngData(), tailless.chatMessageBackgroundOutgoingMergedBothMaskImage.pngData())
    }
}
