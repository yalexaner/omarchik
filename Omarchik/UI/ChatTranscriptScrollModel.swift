import CoreGraphics
import Foundation

struct TranscriptViewport: Equatable, Sendable {
    let offsetY: CGFloat
    let boundsHeight: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat
    let contentHeight: CGFloat
    let footerSpacerHeight: CGFloat

    init(
        offsetY: CGFloat,
        boundsHeight: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        contentHeight: CGFloat,
        footerSpacerHeight: CGFloat = 0
    ) {
        self.offsetY = offsetY
        self.boundsHeight = boundsHeight
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.contentHeight = contentHeight
        self.footerSpacerHeight = max(0, footerSpacerHeight)
    }

    var realContentEndY: CGFloat { max(0, contentHeight - footerSpacerHeight) }
    var unobscuredBottomY: CGFloat { offsetY + boundsHeight - bottomInset }
    var usableHeight: CGFloat { max(0, boundsHeight - topInset - bottomInset) }
    var distanceFromRealBottom: CGFloat { max(0, realContentEndY - unobscuredBottomY) }
    var minimumOffsetY: CGFloat { -topInset }
    var maximumOffsetY: CGFloat { max(minimumOffsetY, contentHeight - (boundsHeight - bottomInset)) }
    var targetOffsetForRealBottom: CGFloat { max(minimumOffsetY, realContentEndY - (boundsHeight - bottomInset)) }
    var isLaidOut: Bool { boundsHeight > 1 && contentHeight > 0 }

    func isPastLastRow(lastRowMaxY: CGFloat?, hasVisibleRealRow: Bool) -> Bool {
        guard isLaidOut else { return false }
        let viewportTopY = offsetY + topInset
        if let lastRowMaxY {
            return viewportTopY >= lastRowMaxY - 1 || !hasVisibleRealRow
        }
        return !hasVisibleRealRow || viewportTopY >= realContentEndY - 1
    }
}

enum TranscriptFooterGeometry {
    static let topAnchorPadding: CGFloat = 12

    static func sendToTopTargetOffset(anchorMinY: CGFloat, topInset: CGFloat) -> CGFloat {
        max(-topInset, anchorMinY - topInset - topAnchorPadding)
    }

    static func spacerHeight(desiredUnobscuredBottomY: CGFloat, realContentEndY: CGFloat) -> CGFloat {
        guard realContentEndY > 0 else { return 0 }
        return max(0, desiredUnobscuredBottomY - realContentEndY)
    }

    static func shrinkSafeAdjustment(
        preservedOffsetY: CGFloat?,
        viewport: TranscriptViewport
    ) -> (spacerHeight: CGFloat, restoredOffsetY: CGFloat?) {
        guard viewport.realContentEndY > 0, let preservedOffsetY else {
            return (viewport.footerSpacerHeight, nil)
        }
        let clampedPreserved = max(viewport.minimumOffsetY, preservedOffsetY)
        let desiredBottomY = clampedPreserved + viewport.boundsHeight - viewport.bottomInset
        let requiredSpacer = max(0, desiredBottomY - viewport.realContentEndY)
        let nextSpacer =
            requiredSpacer > viewport.footerSpacerHeight
            ? requiredSpacer
            : min(viewport.footerSpacerHeight, requiredSpacer)
        let restore = abs(viewport.offsetY - clampedPreserved) > 0.5 && nextSpacer > 0 ? clampedPreserved : nil
        return (nextSpacer, restore)
    }

    static func retiredSpacerOnScroll(viewport: TranscriptViewport) -> CGFloat {
        guard viewport.footerSpacerHeight > 0, viewport.realContentEndY > 0 else { return 0 }
        let clampedOffset = min(viewport.maximumOffsetY, max(viewport.minimumOffsetY, viewport.offsetY))
        let unobscuredBottomY = clampedOffset + viewport.boundsHeight - viewport.bottomInset
        return min(viewport.footerSpacerHeight, max(0, unobscuredBottomY - viewport.realContentEndY))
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

    private(set) var operation: TranscriptScrollOperation = .idle
    private(set) var isUserDragging = false
    private(set) var showReturnButton = false
    private(set) var userInteractionGeneration = 0
    private(set) var operationGeneration = 0
    private(set) var hasCompletedInitialPositioning = false

    mutating func updateVisibility(viewport: TranscriptViewport, hasMessages: Bool) {
        guard hasMessages, viewport.isLaidOut else {
            showReturnButton = false
            return
        }
        let distance = viewport.distanceFromRealBottom
        if distance > Self.showThreshold {
            showReturnButton = true
        } else if distance <= Self.hideThreshold {
            showReturnButton = false
        }
    }

    mutating func beginManualScroll() {
        isUserDragging = true
        userInteractionGeneration += 1
        operation = .idle
        hasCompletedInitialPositioning = true
    }

    mutating func endManualScroll() {
        isUserDragging = false
    }

    mutating func beginInitialOpen() -> Int? {
        guard operation == .idle, !hasCompletedInitialPositioning, !isUserDragging, userInteractionGeneration == 0
        else { return nil }
        operationGeneration += 1
        operation = .initialOpen(generation: operationGeneration)
        return operationGeneration
    }

    mutating func completeInitialOpen(generation: Int) {
        guard operation == .initialOpen(generation: generation) else { return }
        hasCompletedInitialPositioning = true
        operation = .idle
    }

    mutating func beginJumpToBottom() -> Int {
        operationGeneration += 1
        operation = .jumpToBottom(generation: operationGeneration)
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
        showReturnButton = false
        userInteractionGeneration = 0
        operationGeneration = 0
        hasCompletedInitialPositioning = false
    }
}
