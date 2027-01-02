import CoreGraphics
import Foundation
import UIKit

enum TranscriptSection: Hashable, Sendable { case main }

enum TranscriptCellID: Hashable, Sendable {
    case loadEarlier(scope: String)
    case emptyState(scope: String)
    case row(scope: String, id: String)
}

struct TranscriptPrependAnchor: Sendable {
    let rowID: String
    let relativeMinY: CGFloat
    let interactionGeneration: Int
    let snapshotGeneration: Int
}

struct TranscriptPendingJump: Equatable, Sendable {
    let scopeKey: String
    let interactionGeneration: Int
}

struct TranscriptSendTarget: Sendable {
    let targetOffset: CGFloat
    let desiredBottomY: CGFloat
    let neededReserve: CGFloat
    let retainsSendAnchor: Bool
}

struct TranscriptQueuedSendIntent: Sendable {
    let intent: LocalSendIntent
    let scopeKey: String
    let interactionGeneration: Int
}

@MainActor
final class TranscriptReturnButton: UIButton {
    private var isShown = false
    private var fadeAnimator: UIViewPropertyAnimator?

    func configureGlass(onTap: @escaping @MainActor () -> Void) {
        var config = UIButton.Configuration.glass()
        config.cornerStyle = .capsule
        config.baseForegroundColor = .label
        config.title = "Scroll to bottom"
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            let base = UIFont.preferredFont(forTextStyle: .subheadline)
            outgoing.font = UIFont.systemFont(ofSize: base.pointSize, weight: .medium)
            return outgoing
        }
        config.image = UIImage(
            systemName: "chevron.down",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)
        )
        config.imagePlacement = .trailing
        config.imagePadding = 6
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
        configuration = config
        accessibilityLabel = "Scroll to bottom"
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        alpha = 0
        addAction(UIAction { _ in onTap() }, for: .primaryActionTriggered)
    }

    func setVisible(_ visible: Bool, animated: Bool, reduceMotion: Bool) {
        if !visible {
            fadeAnimator?.stopAnimation(true)
            fadeAnimator = nil
            layer.removeAllAnimations()
            isShown = false
            alpha = 0
            isHidden = true
            return
        }
        guard !isShown else { return }
        isShown = true
        fadeAnimator?.stopAnimation(true)
        fadeAnimator = nil
        layer.removeAllAnimations()
        isHidden = false
        guard animated, !reduceMotion, window != nil else {
            alpha = 1
            return
        }
        alpha = 0
        let animator = UIViewPropertyAnimator(duration: 0.12, curve: .easeOut) { [weak self] in
            self?.alpha = 1
        }
        fadeAnimator = animator
        animator.addCompletion { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.fadeAnimator === animator { self.fadeAnimator = nil }
                self.alpha = self.isShown ? 1 : 0
                self.isHidden = !self.isShown
            }
        }
        animator.startAnimation()
    }

    override func accessibilityActivate() -> Bool {
        guard !isHidden, isEnabled, alpha > 0.01 else { return false }
        sendActions(for: .primaryActionTriggered)
        return true
    }
}

struct UserBubbleRevealTarget: Sendable {
    let rowID: TranscriptCellID
    let scopeKey: String
    let interactionGeneration: Int
}

enum TranscriptBubbleRevealGeometry {
    static let verticalMargin: CGFloat = 12
    static let pillHeight: CGFloat = 44

    static func targetOffsetY(
        bubbleMinY: CGFloat,
        bubbleMaxY: CGFloat,
        viewport: TranscriptViewport,
        isReturnButtonVisible: Bool,
        returnButtonHeight: CGFloat = pillHeight
    ) -> CGFloat? {
        guard viewport.isLaidOut, bubbleMaxY > bubbleMinY else { return nil }
        let unobscuredMinY = viewport.offsetY + viewport.topInset
        let unobscuredMaxY = viewport.unobscuredBottomY
        let reservesPill = isReturnButtonVisible || viewport.realContentHeight > unobscuredMaxY + 0.5
        let effectivePill = max(pillHeight, returnButtonHeight)
        let bottomClearance = reservesPill ? (verticalMargin + effectivePill + verticalMargin) : verticalMargin
        let visibleTop = unobscuredMinY + verticalMargin
        let visibleBottom = unobscuredMaxY - bottomClearance
        let availableHeight = max(0, visibleBottom - visibleTop)
        let bubbleHeight = bubbleMaxY - bubbleMinY

        let delta: CGFloat
        if bubbleHeight > availableHeight || bubbleMinY < visibleTop {
            delta = bubbleMinY - visibleTop
        } else if bubbleMaxY > visibleBottom {
            delta = bubbleMaxY - visibleBottom
        } else {
            return nil
        }

        let target = min(viewport.maximumOffsetY, max(viewport.minimumOffsetY, viewport.offsetY + delta))
        return abs(target - viewport.offsetY) > 0.5 ? target : nil
    }
}

@MainActor
struct PassiveRowFlushState {
    var pendingRows: Set<TranscriptCellID> = []
    var pendingMeasuredHeights: [TranscriptCellID: CGFloat] = [:]
    var deferredDuringExplicitResize: [TranscriptCellID: CGFloat] = [:]
    var flushTask: Task<Void, Never>?
    var explicitResizeCounts: [TranscriptCellID: Int] = [:]

    mutating func reset() {
        flushTask?.cancel()
        flushTask = nil
        pendingRows.removeAll()
        pendingMeasuredHeights.removeAll()
        deferredDuringExplicitResize.removeAll()
        explicitResizeCounts.removeAll()
    }
}

struct TranscriptViewport: Equatable, Sendable {
    let offsetY: CGFloat
    let boundsHeight: CGFloat
    let topInset: CGFloat
    let composerOcclusion: CGFloat
    let contentHeight: CGFloat
    let bottomReserveInset: CGFloat

    init(
        offsetY: CGFloat,
        boundsHeight: CGFloat,
        topInset: CGFloat = 0,
        composerOcclusion: CGFloat = 0,
        contentHeight: CGFloat,
        bottomReserveInset: CGFloat = 0
    ) {
        self.offsetY = offsetY
        self.boundsHeight = boundsHeight
        self.topInset = topInset
        self.composerOcclusion = max(0, composerOcclusion)
        self.contentHeight = contentHeight
        self.bottomReserveInset = max(0, bottomReserveInset)
    }

    var realContentHeight: CGFloat { max(0, contentHeight) }
    var unobscuredBottomY: CGFloat { offsetY + boundsHeight - composerOcclusion }
    var distanceFromRealBottom: CGFloat { max(0, realContentHeight - unobscuredBottomY) }
    var minimumOffsetY: CGFloat { -topInset }
    var maximumOffsetY: CGFloat {
        max(minimumOffsetY, realContentHeight + bottomReserveInset - (boundsHeight - composerOcclusion))
    }
    var targetOffsetForRealBottom: CGFloat {
        max(minimumOffsetY, realContentHeight - (boundsHeight - composerOcclusion))
    }
    var isLaidOut: Bool { boundsHeight > 1 && contentHeight > 0 }
}

enum TranscriptFooterGeometry {
    static let topAnchorPadding: CGFloat = 12

    static func sendToTopTargetOffset(anchorMinY: CGFloat, topInset: CGFloat) -> CGFloat {
        max(-topInset, anchorMinY - topInset - topAnchorPadding)
    }

    static func reserveInset(desiredUnobscuredBottomY: CGFloat, realContentHeight: CGFloat) -> CGFloat {
        guard realContentHeight > 0 else { return 0 }
        return max(0, desiredUnobscuredBottomY - realContentHeight)
    }
}

enum TranscriptScrollOperation: Equatable, Sendable {
    case idle
    case initialOpen(generation: Int)
    case localSend(attemptID: UUID, anchorRowID: String)
    case jumpToBottom(generation: Int)
}

struct TranscriptScrollState: Equatable, Sendable {
    static let showThreshold: CGFloat = 48
    static let hideThreshold: CGFloat = 20
    static let followArmTolerance: CGFloat = 2

    private(set) var operation: TranscriptScrollOperation = .idle
    private(set) var isUserDragging = false
    private(set) var isDecelerating = false
    private(set) var isFollowingBottom = false
    private(set) var showReturnButton = false
    private(set) var userInteractionGeneration = 0
    private(set) var operationGeneration = 0
    private(set) var hasCompletedInitialPositioning = false

    mutating func updateVisibility(
        viewport: TranscriptViewport, hasMessages: Bool, hasPendingJump: Bool = false, hasQueuedSend: Bool = false
    ) {
        guard hasMessages, viewport.isLaidOut, !hasPendingJump, !hasQueuedSend else {
            showReturnButton = false
            return
        }
        if isFollowingBottom {
            showReturnButton = false
            return
        }
        switch operation {
        case .jumpToBottom, .localSend:
            showReturnButton = false
            return
        case .idle, .initialOpen:
            break
        }
        let distance = viewport.distanceFromRealBottom
        if distance > Self.showThreshold {
            showReturnButton = true
        } else if distance <= Self.hideThreshold {
            showReturnButton = false
        }
    }

    mutating func beginManualScroll() {
        if operation != .idle { isFollowingBottom = false }
        isUserDragging = true
        isDecelerating = false
        userInteractionGeneration += 1
        operation = .idle
        hasCompletedInitialPositioning = true
    }

    mutating func observeScroll(
        previousOffsetY: CGFloat,
        viewport: TranscriptViewport,
        hasSendAnchor: Bool,
        isUserScroll: Bool
    ) {
        guard isUserScroll, viewport.isLaidOut, operation == .idle else { return }
        let offsetY = viewport.offsetY
        if offsetY < previousOffsetY - 0.5 {
            let awayFromBottomThreshold: CGFloat = isUserDragging ? 0.5 : Self.followArmTolerance
            if offsetY >= viewport.minimumOffsetY - 0.5, viewport.distanceFromRealBottom > awayFromBottomThreshold {
                isFollowingBottom = false
            }
            return
        }
        guard offsetY > previousOffsetY + 0.5,
            previousOffsetY >= viewport.minimumOffsetY - 0.5,
            viewport.bottomReserveInset <= 0.5, !hasSendAnchor,
            offsetY >= viewport.targetOffsetForRealBottom - Self.followArmTolerance
        else { return }
        isFollowingBottom = true
        showReturnButton = false
    }

    mutating func disarmBottomFollow() {
        isFollowingBottom = false
    }

    mutating func endDragging(willDecelerate: Bool) {
        isUserDragging = false
        isDecelerating = willDecelerate
    }

    mutating func endDecelerating() {
        isDecelerating = false
    }

    mutating func endManualScroll() {
        isUserDragging = false
        isDecelerating = false
    }

    mutating func beginInitialOpen() -> Int? {
        guard operation == .idle, !hasCompletedInitialPositioning, !isUserDragging, !isDecelerating,
            userInteractionGeneration == 0
        else { return nil }
        operationGeneration += 1
        operation = .initialOpen(generation: operationGeneration)
        isFollowingBottom = true
        showReturnButton = false
        return operationGeneration
    }

    mutating func restoreInitialPositioning(isFollowingBottom: Bool) -> Bool {
        guard operation == .idle, !hasCompletedInitialPositioning, !isUserDragging, !isDecelerating,
            userInteractionGeneration == 0
        else { return false }
        hasCompletedInitialPositioning = true
        self.isFollowingBottom = isFollowingBottom
        showReturnButton = false
        return true
    }

    mutating func completeInitialOpen(generation: Int) {
        guard operation == .initialOpen(generation: generation) else { return }
        hasCompletedInitialPositioning = true
        operation = .idle
    }

    mutating func beginJumpToBottom() -> Int {
        operationGeneration += 1
        operation = .jumpToBottom(generation: operationGeneration)
        isFollowingBottom = true
        showReturnButton = false
        return operationGeneration
    }

    mutating func completeJumpToBottom(generation: Int) {
        guard operation == .jumpToBottom(generation: generation) else { return }
        operation = .idle
    }

    mutating func beginLocalSend(attemptID: UUID, anchorRowID: String) {
        operationGeneration += 1
        operation = .localSend(attemptID: attemptID, anchorRowID: anchorRowID)
        isFollowingBottom = false
        showReturnButton = false
        hasCompletedInitialPositioning = true
    }

    mutating func completeLocalSend(attemptID: UUID) {
        if case .localSend(let current, _) = operation, current == attemptID {
            operation = .idle
        }
    }

    mutating func cancelOperation() {
        operation = .idle
    }

    mutating func resetForSession() {
        operation = .idle
        isUserDragging = false
        isDecelerating = false
        isFollowingBottom = false
        showReturnButton = false
        userInteractionGeneration = 0
        operationGeneration = 0
        hasCompletedInitialPositioning = false
    }
}
