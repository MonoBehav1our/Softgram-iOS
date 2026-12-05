import Foundation
import UIKit
import Display
import AccountContext
import SwiftSignalKit
import TelegramCore
import AvatarNode
import PresentationDataUtils
import TelegramPresentationData

public extension StoryContainerScreen {
    static func confirmGhostModeBeforeOpening(context: AccountContext, peerId: EnginePeer.Id, parentController: ViewController, open: @escaping () -> StoryContainerScreen?) {
        let openStory: (Bool) -> Void = { enablingProtection in
            let session = SoftgramSettings.beginStoryGhostModeSession(enablingProtection: enablingProtection)
            if enablingProtection && !SoftgramSettings.currentGhostMode.contains([.enabled, .storyViews]) {
                return
            }
            if let controller = open(), let session {
                controller.attachGhostModeSession(session)
            }
        }
        let options = SoftgramSettings.currentGhostMode
        let locks = SoftgramSettings.currentGhostModeLocks
        let protection: SoftgramSettings.GhostModeOptions = [.enabled, .storyViews]
        guard peerId != context.account.peerId, options.contains(.promptBeforeStories), !options.contains(protection), protection.subtracting(options).intersection(locks).isEmpty else {
            openStory(false)
            return
        }

        let alreadyEnabled = options.contains(.enabled)
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        parentController.present(textAlertController(
            context: context,
            updatedPresentationData: nil,
            title: "Open Story",
            text: alreadyEnabled ? "Hide story views before opening this story?" : "Enable Ghost Mode to hide your view of this story.",
            actions: [
                TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
                TextAlertAction(type: .genericAction, title: "Continue", action: { openStory(false) }),
                TextAlertAction(type: .defaultAction, title: alreadyEnabled ? "Hide Story Views" : "Enable Ghost Mode", action: {
                    openStory(true)
                })
            ],
            actionLayout: .vertical
        ), in: .window(.root))
    }

    static func openArchivedStories(context: AccountContext, parentController: ViewController, avatarNode: AvatarNode, sharedProgressDisposable: MetaDisposable?) {
        let storyContent = StoryContentContextImpl(context: context, isHidden: true, focusedPeerId: nil, singlePeer: false)
        let signal = storyContent.state
        |> take(1)
        |> mapToSignal { state -> Signal<EnginePeer.Id?, NoError> in
            if let slice = state.slice {
                return waitUntilStoryMediaPreloaded(context: context, peerId: slice.effectivePeer.id, storyItem: slice.item.storyItem)
                |> timeout(4.0, queue: .mainQueue(), alternate: .complete())
                |> map { _ -> EnginePeer.Id? in
                }
                |> then(.single(slice.effectivePeer.id))
            } else {
                return .single(nil)
            }
        }
        |> deliverOnMainQueue
        |> map { [weak parentController, weak avatarNode] peerId -> Void in
            guard let parentController, let peerId else {
                return
            }
            confirmGhostModeBeforeOpening(context: context, peerId: peerId, parentController: parentController) { [weak parentController, weak avatarNode] in
                guard let parentController else {
                    return nil
                }
                var transitionIn: StoryContainerScreen.TransitionIn?
                if let avatarNode {
                    transitionIn = StoryContainerScreen.TransitionIn(
                        sourceView: avatarNode.view,
                        sourceRect: avatarNode.view.bounds,
                        sourceCornerRadius: avatarNode.view.bounds.width * 0.5,
                        sourceIsAvatar: false
                    )
                    avatarNode.isHidden = true
                }
            
                let storyContainerScreen = StoryContainerScreen(
                    context: context,
                    content: storyContent,
                    transitionIn: transitionIn,
                    transitionOut: { [weak avatarNode] _, _ in
                        if let avatarNode {
                            let destinationView = avatarNode.view
                            return StoryContainerScreen.TransitionOut(
                                destinationView: destinationView,
                                transitionView: StoryContainerScreen.TransitionView(
                                    makeView: { [weak destinationView] in
                                        let parentView = UIView()
                                        if let copyView = destinationView?.snapshotContentTree(unhide: true) {
                                            parentView.addSubview(copyView)
                                        }
                                        return parentView
                                    },
                                    updateView: { copyView, state, transition in
                                        guard let view = copyView.subviews.first else {
                                            return
                                        }
                                        let size = state.sourceSize.interpolate(to: state.destinationSize, amount: state.progress)
                                        transition.setPosition(view: view, position: CGPoint(x: size.width * 0.5, y: size.height * 0.5))
                                        transition.setScale(view: view, scale: size.width / state.destinationSize.width)
                                    },
                                    insertCloneTransitionView: nil
                                ),
                                destinationRect: destinationView.bounds,
                                destinationCornerRadius: destinationView.bounds.width * 0.5,
                                destinationIsAvatar: false,
                                completed: { [weak avatarNode] in
                                    guard let avatarNode else {
                                        return
                                    }
                                    avatarNode.isHidden = false
                                }
                            )
                        } else {
                            return nil
                        }
                    }
                )
                parentController.push(storyContainerScreen)
                return storyContainerScreen
            }
        }
        |> ignoreValues
        
        let disposable = avatarNode.pushLoadingStatus(signal: signal)
        if let sharedProgressDisposable {
            sharedProgressDisposable.set(disposable)
        }
    }
    
    static func openPeerStories(context: AccountContext, peerId: EnginePeer.Id, parentController: ViewController, avatarNode: AvatarNode?, sharedProgressDisposable: MetaDisposable? = nil) {
        return openPeerStoriesCustom(
            context: context,
            peerId: peerId,
            isHidden: false,
            singlePeer: true,
            parentController: parentController,
            transitionIn: { [weak avatarNode] in
                if let avatarNode {
                    let transitionIn = StoryContainerScreen.TransitionIn(
                        sourceView: avatarNode.view,
                        sourceRect: avatarNode.view.bounds,
                        sourceCornerRadius: avatarNode.view.bounds.width * 0.5,
                        sourceIsAvatar: false
                    )
                    avatarNode.isHidden = true
                    return transitionIn
                } else {
                    return nil
                }
            },
            transitionOut: { [weak avatarNode] _ in
                if let avatarNode {
                    let destinationView = avatarNode.view
                    return StoryContainerScreen.TransitionOut(
                        destinationView: destinationView,
                        transitionView: StoryContainerScreen.TransitionView(
                            makeView: { [weak destinationView] in
                                let parentView = UIView()
                                if let copyView = destinationView?.snapshotContentTree(unhide: true) {
                                    parentView.addSubview(copyView)
                                }
                                return parentView
                            },
                            updateView: { copyView, state, transition in
                                guard let view = copyView.subviews.first else {
                                    return
                                }
                                let size = state.sourceSize.interpolate(to: state.destinationSize, amount: state.progress)
                                transition.setPosition(view: view, position: CGPoint(x: size.width * 0.5, y: size.height * 0.5))
                                transition.setScale(view: view, scale: size.width / state.destinationSize.width)
                            },
                            insertCloneTransitionView: nil
                        ),
                        destinationRect: destinationView.bounds,
                        destinationCornerRadius: destinationView.bounds.width * 0.5,
                        destinationIsAvatar: false,
                        completed: { [weak avatarNode] in
                            guard let avatarNode else {
                                return
                            }
                            avatarNode.isHidden = false
                        }
                    )
                } else {
                    return nil
                }
            },
            setFocusedItem: { _ in
            },
            setProgress: { [weak avatarNode] signal in
                guard let avatarNode else {
                    return
                }
                let disposable = avatarNode.pushLoadingStatus(signal: signal)
                if let sharedProgressDisposable {
                    sharedProgressDisposable.set(disposable)
                }
            }
        )
    }
    
    static func openPeerStoriesCustom(
        context: AccountContext,
        peerId: EnginePeer.Id,
        focusOnId: Int32? = nil,
        isHidden: Bool,
        initialOrder: [EnginePeer.Id] = [],
        singlePeer: Bool,
        parentController: ViewController,
        transitionIn: @escaping () -> StoryContainerScreen.TransitionIn?,
        transitionOut: @escaping (EnginePeer.Id) -> StoryContainerScreen.TransitionOut?,
        setFocusedItem: @escaping (Signal<EngineStoryId?, NoError>) -> Void,
        setProgress: @escaping (Signal<Never, NoError>) -> Void,
        completion: @escaping (StoryContainerScreen) -> Void = { _ in }
    ) {
        let storyContent = StoryContentContextImpl(context: context, isHidden: isHidden, focusedPeerId: peerId, focusedStoryId: focusOnId, singlePeer: singlePeer, fixedOrder: initialOrder)
        let signal = storyContent.state
        |> take(1)
        |> mapToSignal { state -> Signal<StoryContentContextState, NoError> in
            if let slice = state.slice {
                #if DEBUG && false
                if "".isEmpty {
                    return .single(state)
                    |> delay(4.0, queue: .mainQueue())
                }
                #endif
                
                return waitUntilStoryMediaPreloaded(context: context, peerId: slice.effectivePeer.id, storyItem: slice.item.storyItem)
                |> timeout(4.0, queue: .mainQueue(), alternate: .complete())
                |> map { _ -> StoryContentContextState in
                }
                |> then(.single(state))
            } else {
                return .single(state)
            }
        }
        |> deliverOnMainQueue
        |> map { [weak parentController] state -> Void in
            guard let slice = state.slice, let parentController else {
                return
            }
            
            confirmGhostModeBeforeOpening(context: context, peerId: slice.effectivePeer.id, parentController: parentController) { [weak parentController] in
                guard let parentController else {
                    return nil
                }
                let transitionIn: StoryContainerScreen.TransitionIn? = transitionIn()

                let storyContainerScreen = StoryContainerScreen(
                    context: context,
                    content: storyContent,
                    transitionIn: transitionIn,
                    transitionOut: { peerId, _ in
                        return transitionOut(peerId)
                    }
                )
                setFocusedItem(storyContainerScreen.focusedItem)
                parentController.push(storyContainerScreen)
                completion(storyContainerScreen)
                return storyContainerScreen
            }
        }
        |> ignoreValues
        
        setProgress(signal)
    }
}
