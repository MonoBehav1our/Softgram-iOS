import Foundation
import UIKit
import Display
import AsyncDisplayKit
import ChatPresentationInterfaceState
import LegacyChatHeaderPanelComponent
import SettingsUI

/// Softgram step D: the notice directly under the chat title while the chat's local copy cannot proceed (size limit
/// reached or low device space). The text comes from `ChatTitlePanelContext.softgramLocalCopyNotice`; tapping opens the
/// chat's local copy settings so the user can raise the limit. Nothing is ever erased.
final class ChatSoftgramLocalCopyNoticeTitlePanelNode: ChatTitleAccessoryPanelNode {
    private let separatorNode: ASDisplayNode
    private let titleNode: ImmediateTextNode
    private let hintNode: ImmediateTextNode
    private let activateAreaNode: AccessibilityAreaNode

    private var textColor: UIColor = .black
    private var hintColor: UIColor = .gray

    var text: String = "" {
        didSet {
            if self.text != oldValue {
                self.updateText()
                self.setNeedsLayout()
            }
        }
    }

    override init() {
        self.separatorNode = ASDisplayNode()
        self.separatorNode.isLayerBacked = true

        self.titleNode = ImmediateTextNode()
        self.titleNode.maximumNumberOfLines = 2
        self.titleNode.textAlignment = .center

        self.hintNode = ImmediateTextNode()
        self.hintNode.maximumNumberOfLines = 1
        self.hintNode.textAlignment = .center

        self.activateAreaNode = AccessibilityAreaNode()
        self.activateAreaNode.accessibilityTraits = [.button]

        super.init()

        self.addSubnode(self.titleNode)
        self.addSubnode(self.hintNode)
        self.addSubnode(self.separatorNode)
        self.addSubnode(self.activateAreaNode)

        self.activateAreaNode.activate = { [weak self] in
            self?.openSettings()
            return true
        }
    }

    override func didLoad() {
        super.didLoad()
        self.view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.tapGesture(_:))))
    }

    @objc private func tapGesture(_ recognizer: UITapGestureRecognizer) {
        if case .ended = recognizer.state {
            self.openSettings()
        }
    }

    private func openSettings() {
        (self.interfaceInteraction?.chatController() as? ChatControllerImpl)?.openSoftgramLocalCopySettings()
    }

    private func updateText() {
        self.titleNode.attributedText = NSAttributedString(string: self.text, font: Font.medium(14.0), textColor: self.textColor)
        self.hintNode.attributedText = NSAttributedString(string: SoftgramChatLocalCopyStrings.noticeTapHint, font: Font.regular(13.0), textColor: self.hintColor)
    }

    override func updateLayout(width: CGFloat, leftInset: CGFloat, rightInset: CGFloat, transition: ContainedViewLayoutTransition, interfaceState: ChatPresentationInterfaceState) -> LayoutResult {
        let textColor = interfaceState.theme.list.itemDestructiveColor
        let hintColor = interfaceState.theme.rootController.navigationBar.secondaryTextColor
        if !textColor.isEqual(self.textColor) || !hintColor.isEqual(self.hintColor) || self.titleNode.attributedText == nil {
            self.textColor = textColor
            self.hintColor = hintColor
            self.updateText()
        }
        self.separatorNode.backgroundColor = interfaceState.theme.rootController.navigationBar.separatorColor

        let sideInset: CGFloat = 16.0
        let constrainedWidth = max(1.0, width - leftInset - rightInset - sideInset * 2.0)
        let titleSize = self.titleNode.updateLayout(CGSize(width: constrainedWidth, height: 100.0))
        let hintSize = self.hintNode.updateLayout(CGSize(width: constrainedWidth, height: 100.0))
        let verticalInset: CGFloat = 7.0
        let spacing: CGFloat = 1.0
        let panelHeight = max(44.0, ceil(verticalInset * 2.0 + titleSize.height + spacing + hintSize.height))

        let contentHeight = titleSize.height + spacing + hintSize.height
        let titleY = floor((panelHeight - contentHeight) / 2.0)
        transition.updateFrame(node: self.titleNode, frame: CGRect(origin: CGPoint(x: floor((width - titleSize.width) / 2.0), y: titleY), size: titleSize))
        transition.updateFrame(node: self.hintNode, frame: CGRect(origin: CGPoint(x: floor((width - hintSize.width) / 2.0), y: titleY + titleSize.height + spacing), size: hintSize))
        transition.updateFrame(node: self.separatorNode, frame: CGRect(origin: CGPoint(x: 0.0, y: 0.0), size: CGSize(width: width, height: UIScreenPixel)))

        self.activateAreaNode.frame = CGRect(origin: .zero, size: CGSize(width: width, height: panelHeight))
        self.activateAreaNode.accessibilityLabel = self.text
        self.activateAreaNode.accessibilityHint = SoftgramChatLocalCopyStrings.noticeTapHint

        return LayoutResult(backgroundHeight: panelHeight, insetHeight: panelHeight, hitTestSlop: 0.0)
    }
}
