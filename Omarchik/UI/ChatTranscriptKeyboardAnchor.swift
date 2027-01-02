import CoreGraphics
import UIKit

struct TranscriptSendAnchor: Equatable, Sendable {
    let rowID: String
    let sendGeneration: Int
}

struct TranscriptKeyboardState: Equatable, Sendable {
    var currentOverlap: CGFloat = 0
    var targetOverlap: CGFloat = 0
    var layoutBottomGap: CGFloat = 0
    var isTransitioning = false
    var restingBoundsHeight: CGFloat?
    var lastObservedBoundsSize: CGSize = .zero
    var lastObservedAdjustedInset: UIEdgeInsets = .zero

    var isLayoutShortened: Bool { layoutBottomGap > 0.5 }
    var isVisibleOrTransitioning: Bool {
        currentOverlap > 0.5 || targetOverlap > 0.5 || isTransitioning || isLayoutShortened
    }

    func restingBoundsHeightForReservation(currentBoundsHeight: CGFloat, windowHeight: CGFloat) -> CGFloat {
        max(currentBoundsHeight, restingBoundsHeight ?? windowHeight)
    }

    @MainActor
    static func windowOverlap(for screenFrame: CGRect, in window: UIWindow) -> CGFloat {
        guard !screenFrame.isNull, !screenFrame.isEmpty else { return 0 }
        let endInWindow = window.convert(screenFrame, from: window.screen.coordinateSpace)
        let intersection = window.bounds.intersection(endInWindow)
        guard !intersection.isNull, !intersection.isEmpty, intersection.width > 0 else { return 0 }
        return max(0, window.bounds.maxY - intersection.minY)
    }
}

extension ChatTranscriptViewController {
    func clearSendAnchorTracking() {
        sendAnchor = nil
        setBottomReserveInset(0, in: collectionView)
    }

    func isActivelyScrolling(
        in listView: UICollectionView,
        ignoreScrollViewDragging: Bool = false
    ) -> Bool {
        scrollState.isUserDragging || scrollState.isDecelerating
            || (!ignoreScrollViewDragging && (listView.isDragging || listView.isTracking))
            || listView.isDecelerating
    }

    func syncScrollIndicatorInsets(in listView: UICollectionView) {
        let top = listView.adjustedContentInset.top
        let bottom = max(0, listView.adjustedContentInset.bottom - bottomReserveInset)
        let desired = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        let topDiff = abs(listView.verticalScrollIndicatorInsets.top - desired.top)
        let bottomDiff = abs(listView.verticalScrollIndicatorInsets.bottom - desired.bottom)
        if topDiff >= 0.5 || bottomDiff >= 0.5 {
            listView.verticalScrollIndicatorInsets = desired
        }
    }

    func setBottomReserveInset(_ amount: CGFloat, in listView: UICollectionView?) {
        let rounded = lastItemIDs.isEmpty ? 0 : max(0, (amount * 2).rounded() / 2)
        bottomReserveInset = rounded
        guard let listView else { return }
        if abs(listView.contentInset.bottom - rounded) >= 0.5 {
            performProgrammaticScroll { listView.contentInset.bottom = rounded }
        }
        syncScrollIndicatorInsets(in: listView)
    }

    func clampOffsetToLegalMaximumIfNeeded(
        in listView: UICollectionView,
        ignoreScrollViewDragging: Bool = false
    ) {
        guard !isActivelyScrolling(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging) else { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        if listView.contentOffset.y > viewport.maximumOffsetY + 0.5 {
            performProgrammaticScroll {
                listView.setContentOffset(
                    CGPoint(x: listView.contentOffset.x, y: viewport.maximumOffsetY), animated: false
                )
            }
        }
    }

    func reconcileBoundsHeightOverride(for viewport: TranscriptViewport) -> CGFloat? {
        guard let window = view.window else { return nil }
        let hiding = keyboardState.isTransitioning && keyboardState.targetOverlap < keyboardState.currentOverlap - 0.5
        let awaitingExpand = keyboardState.targetOverlap <= 0.5 && keyboardState.isLayoutShortened
        guard hiding || awaitingExpand else { return nil }
        return keyboardState.restingBoundsHeightForReservation(
            currentBoundsHeight: viewport.boundsHeight, windowHeight: window.bounds.height
        )
    }

    func startKeyboardObservation() {
        stopKeyboardObservation()
        let center = keyboardNotificationCenter
        let willChange = center.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: nil
        ) { [weak self] notification in
            let begin = notification.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? CGRect
            let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            MainActor.assumeIsolated { self?.handleKeyboardWillChangeFrame(beginFrame: begin, endFrame: end) }
        }
        let didChange = center.addObserver(
            forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: nil
        ) { [weak self] notification in
            let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            MainActor.assumeIsolated { self?.handleKeyboardDidChangeFrame(endFrame: end) }
        }
        keyboardObserverTokens = [willChange, didChange]
    }

    func stopKeyboardObservation() {
        let center = keyboardNotificationCenter
        for token in keyboardObserverTokens { center.removeObserver(token) }
        keyboardObserverTokens = []
    }

    func windowLayoutBottomGap() -> CGFloat {
        guard let window = view.window, view.bounds.height > 1 else { return 0 }
        let viewBottomInWindow = view.convert(CGPoint(x: 0, y: view.bounds.maxY), to: window).y
        return max(0, window.bounds.maxY - viewBottomInWindow)
    }

    func preflightExplicitResizeShrinkIfNeeded(rowID: CellID, in listView: UICollectionView) {
        guard let path = dataSource?.indexPath(for: rowID),
            let attrs = listView.layoutAttributesForItem(at: path),
            let cell = materializedCell(for: rowID, at: path, in: listView)
        else { return }
        let targetHeight = cell.systemLayoutSizeFitting(
            CGSize(width: attrs.frame.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ).height
        UIView.performWithoutAnimation {
            preflightUntouchedRowShrinkIfNeeded(
                dirtyRows: [rowID], measuredHeights: [rowID: targetHeight],
                includeExplicitlyResizing: true, in: listView
            )
        }
    }

    func reconcileExplicitResizeReserve(in listView: UICollectionView, alignUntouchedAnchor: Bool = false) {
        UIView.performWithoutAnimation {
            reconcileBottomReserveIfNeeded(in: listView, alignUntouchedAnchor: alignUntouchedAnchor)
            clampOffsetToLegalMaximumIfNeeded(in: listView)
        }
    }

    func updateWindowKeyboardTracking() {
        guard let window = view.window, let listView = collectionView, listView.bounds.height > 1 else {
            keyboardState.layoutBottomGap = 0
            return
        }
        let gap = windowLayoutBottomGap()
        keyboardState.layoutBottomGap = gap
        if gap > 0.5 {
            let estimated = min(window.bounds.height, listView.bounds.height + gap)
            keyboardState.restingBoundsHeight = max(keyboardState.restingBoundsHeight ?? 0, estimated)
        } else if !keyboardState.isVisibleOrTransitioning {
            keyboardState.restingBoundsHeight = listView.bounds.height
        }
    }

    func applyComposerInset(_ inset: CGFloat) {
        let rounded = (inset * 2).rounded() / 2
        guard abs(rounded - lastComposerInset) >= 0.5 else { return }
        isApplyingComposerInset = true
        defer { isApplyingComposerInset = false }
        if lastComposerInset >= 0, rounded < lastComposerInset - 0.5 {
            preflightComposerShrinkReserveIfNeeded(from: lastComposerInset, to: rounded)
        }
        lastComposerInset = rounded
        additionalSafeAreaInsets.bottom = rounded
        if isViewLoaded {
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
        if let listView = collectionView { syncScrollIndicatorInsets(in: listView) }
    }

    func handleKeyboardWillChangeFrame(beginFrame: CGRect?, endFrame: CGRect?) {
        guard !isTornDown, let window = view.window, let endFrame else { return }
        let beginOverlap = beginFrame.map { TranscriptKeyboardState.windowOverlap(for: $0, in: window) } ?? 0
        let endOverlap = TranscriptKeyboardState.windowOverlap(for: endFrame, in: window)
        let previousOverlap = max(keyboardState.currentOverlap, beginOverlap)
        let currentHeight = collectionView?.bounds.height ?? view.bounds.height
        updateRestingHeightBeforeKeyboardChange(
            currentHeight: currentHeight, windowHeight: window.bounds.height,
            previousOverlap: previousOverlap, endOverlap: endOverlap
        )
        (keyboardState.currentOverlap, keyboardState.targetOverlap, keyboardState.isTransitioning) =
            (previousOverlap, endOverlap, true)
        if endOverlap < previousOverlap - 0.5 {
            preReserveForKeyboardHideIfNeeded()
        } else if let listView = collectionView, sendAnchor != nil {
            reconcileBottomReserveIfNeeded(in: listView)
        }
    }

    func handleKeyboardDidChangeFrame(endFrame: CGRect?) {
        guard !isTornDown, let window = view.window, let endFrame else { return }
        let endOverlap = TranscriptKeyboardState.windowOverlap(for: endFrame, in: window)
        let gap = windowLayoutBottomGap()
        (keyboardState.currentOverlap, keyboardState.targetOverlap) = (endOverlap, endOverlap)
        (keyboardState.layoutBottomGap, keyboardState.isTransitioning) = (gap, false)
        if let height = collectionView?.bounds.height, height > 1 {
            if endOverlap <= 0.5, gap <= 0.5 {
                keyboardState.restingBoundsHeight = height
            } else if gap > 0.5 {
                let estimated = min(window.bounds.height, height + gap)
                keyboardState.restingBoundsHeight = max(keyboardState.restingBoundsHeight ?? 0, estimated)
            }
        }
        guard let listView = collectionView else { return }
        reconcileBottomReserveIfNeeded(in: listView, alignUntouchedAnchor: true)
        clampOffsetToLegalMaximumIfNeeded(in: listView)
        followBottomIfNeeded(in: listView)
        updateReturnButtonVisibility()
    }

    private func updateRestingHeightBeforeKeyboardChange(
        currentHeight: CGFloat, windowHeight: CGFloat, previousOverlap: CGFloat, endOverlap: CGFloat
    ) {
        guard currentHeight > 1 else { return }
        if previousOverlap <= 0.5 {
            keyboardState.restingBoundsHeight = max(keyboardState.restingBoundsHeight ?? 0, currentHeight)
        }
        if endOverlap > 0.5 {
            let estimatedResting = min(windowHeight, currentHeight + endOverlap)
            keyboardState.restingBoundsHeight = max(keyboardState.restingBoundsHeight ?? 0, estimatedResting)
        }
    }

    private func preflightComposerShrinkReserveIfNeeded(from previousInset: CGFloat, to nextInset: CGFloat) {
        guard let listView = collectionView else { return }
        let viewport = currentViewport(listView)
        let nextOcclusion = max(0, viewport.composerOcclusion - (previousInset - nextInset))
        let boundsOverride = reconcileBoundsHeightOverride(for: viewport)
        preflightReserveIncreaseIfNeeded(
            in: listView, viewport: viewport,
            boundsHeightOverride: boundsOverride, composerOcclusionOverride: nextOcclusion
        )
    }

    func preReserveForKeyboardHideIfNeeded() {
        guard let listView = collectionView, let window = view.window else { return }
        let viewport = currentViewport(listView)
        let restingHeight = keyboardState.restingBoundsHeightForReservation(
            currentBoundsHeight: viewport.boundsHeight, windowHeight: window.bounds.height
        )
        preflightReserveIncreaseIfNeeded(
            in: listView, viewport: viewport,
            boundsHeightOverride: restingHeight, composerOcclusionOverride: nil
        )
    }

    private func preflightReserveIncreaseIfNeeded(
        in listView: UICollectionView,
        viewport: TranscriptViewport,
        boundsHeightOverride: CGFloat?,
        composerOcclusionOverride: CGFloat?
    ) {
        guard !isTornDown, queuedSendIntent == nil, let anchor = sendAnchor, viewport.isLaidOut else { return }
        if case .jumpToBottom = scrollState.operation { return }
        if case .initialOpen = scrollState.operation { return }
        guard
            let measured = measuredSendTarget(
                rowID: anchor.rowID, in: listView,
                boundsHeightOverride: boundsHeightOverride,
                composerOcclusionOverride: composerOcclusionOverride
            )
        else { return }
        let effectiveBounds = boundsHeightOverride ?? viewport.boundsHeight
        let effectiveOcclusion = composerOcclusionOverride ?? viewport.composerOcclusion
        let target: CGFloat
        if anchor.sendGeneration == scrollState.userInteractionGeneration {
            target = measured.neededReserve
        } else if bottomReserveInset > 0.5 {
            let offsetNeeded = max(
                0, viewport.offsetY + effectiveBounds - effectiveOcclusion - viewport.realContentHeight
            )
            target = min(measured.neededReserve, offsetNeeded)
        } else {
            return
        }
        if target > bottomReserveInset + 0.5 { setBottomReserveInset(target, in: listView) }
    }

    func observeViewportGeometryChangeIfNeeded(in listView: UICollectionView) {
        updateWindowKeyboardTracking()
        let oldSize = keyboardState.lastObservedBoundsSize
        let oldInset = keyboardState.lastObservedAdjustedInset
        let size = listView.bounds.size
        let rawInset = listView.adjustedContentInset
        let inset = UIEdgeInsets(
            top: rawInset.top, left: rawInset.left,
            bottom: max(0, rawInset.bottom - bottomReserveInset), right: rawInset.right
        )
        let widthChanged = abs(size.width - oldSize.width) >= 0.5
        let sizeChanged = widthChanged || abs(size.height - oldSize.height) >= 0.5
        let insetChanged =
            abs(inset.top - oldInset.top) >= 0.5 || abs(inset.bottom - oldInset.bottom) >= 0.5
        guard sizeChanged || insetChanged else { return }

        let unobscuredShrankAtConstantWidth =
            !widthChanged && oldSize.height > 1
            && (size.height - inset.bottom) < (oldSize.height - oldInset.bottom) - 0.5
        let priorViewport = TranscriptViewport(
            offsetY: listView.contentOffset.y, boundsHeight: oldSize.height,
            topInset: oldInset.top, composerOcclusion: oldInset.bottom,
            contentHeight: listView.contentSize.height, bottomReserveInset: bottomReserveInset
        )
        if widthChanged, view.window != nil, !keyboardState.isVisibleOrTransitioning, size.height > 1 {
            keyboardState.restingBoundsHeight = size.height
        }
        keyboardState.lastObservedBoundsSize = size
        keyboardState.lastObservedAdjustedInset = inset

        let canPinRealBottom =
            unobscuredShrankAtConstantWidth && !isApplyingSnapshot && nextPendingConfig == nil
            && queuedSendIntent == nil && pendingJump == nil && prependAnchor == nil
            && scrollState.operation == .idle && !lastItemIDs.isEmpty && bottomReserveInset <= 0.5
            && !isActivelyScrolling(in: listView) && priorViewport.isLaidOut
            && (scrollState.isFollowingBottom
                || abs(priorViewport.offsetY - priorViewport.targetOffsetForRealBottom) <= 2.0)
        if canPinRealBottom, pinRealBottomOffsetIfNeeded(in: listView) { return }
        if sendAnchor != nil { reconcileBottomReserveIfNeeded(in: listView, alignUntouchedAnchor: true) }
    }

    private func pinRealBottomOffsetIfNeeded(in listView: UICollectionView) -> Bool {
        let nextViewport = currentViewport(listView)
        guard abs(nextViewport.targetOffsetForRealBottom - listView.contentOffset.y) > 0.5 else { return false }
        sendAnchor = nil
        performProgrammaticScroll {
            listView.setContentOffset(
                CGPoint(x: listView.contentOffset.x, y: nextViewport.targetOffsetForRealBottom),
                animated: false
            )
        }
        return true
    }
}
