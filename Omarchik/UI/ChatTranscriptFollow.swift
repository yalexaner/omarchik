import UIKit

@MainActor
final class TranscriptCollectionView: UICollectionView {
    var onLayoutSubviews: (() -> Void)?
    private(set) var isInLayoutSubviews = false

    override func layoutSubviews() {
        isInLayoutSubviews = true
        defer { isInLayoutSubviews = false }
        super.layoutSubviews()
        onLayoutSubviews?()
    }
}

extension ChatTranscriptViewController {
    func performProgrammaticScroll(_ updates: () -> Void) {
        programmaticScrollDepth += 1
        defer { programmaticScrollDepth -= 1 }
        updates()
    }

    func setProgrammaticOffsetY(_ targetY: CGFloat, animated: Bool = false, in listView: UICollectionView) {
        performProgrammaticScroll {
            listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: targetY), animated: animated)
        }
    }

    func followBottomIfNeeded(in listView: UICollectionView, ignoreScrollViewDragging: Bool = false) {
        guard !isTornDown, programmaticScrollDepth == 0, !isApplyingSnapshot, !isApplyingComposerInset,
            nextPendingConfig == nil, queuedSendIntent == nil, pendingJump == nil,
            prependAnchor == nil, sendAnchor == nil, passiveFlush.explicitResizeCounts.isEmpty,
            scrollState.isFollowingBottom, scrollState.operation == .idle,
            !lastItemIDs.isEmpty, bottomReserveInset <= 0.5,
            !isActivelyScrolling(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging)
        else { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut, viewport.distanceFromRealBottom > 0.5 else { return }
        setProgrammaticOffsetY(viewport.targetOffsetForRealBottom, in: listView)
    }

    func handleScrollDidScroll(in listView: UICollectionView) {
        let offsetY = listView.contentOffset.y
        let isKnownProgrammaticOrLayout =
            programmaticScrollDepth > 0 || isApplyingSnapshot || isApplyingComposerInset
            || (collectionView?.isInLayoutSubviews == true) || scrollState.operation != .idle
        let isUserDraggingNow = scrollState.isUserDragging || listView.isDragging
        let isActiveUserScroll = isUserDraggingNow || scrollState.isDecelerating || listView.isDecelerating
        guard !isKnownProgrammaticOrLayout, isActiveUserScroll, let previousOffsetY = lastObservedOffsetY else {
            lastObservedOffsetY = offsetY
            updateReturnButtonVisibility()
            return
        }
        let delta = offsetY - previousOffsetY
        guard abs(delta) > 0.5 else {
            updateReturnButtonVisibility()
            return
        }
        lastObservedOffsetY = offsetY
        let viewport = currentViewport(listView)
        if isUserDraggingNow, delta < -0.5 {
            ratchetBottomReserveDuringUpwardDrag(viewport: viewport, in: listView)
        }
        scrollState.observeScroll(
            previousOffsetY: previousOffsetY,
            viewport: currentViewport(listView),
            hasSendAnchor: sendAnchor != nil,
            isUserScroll: true
        )
        updateReturnButtonVisibility()
    }

    func ratchetBottomReserveDuringUpwardDrag(viewport: TranscriptViewport, in listView: UICollectionView) {
        guard !isTornDown, !isApplyingSnapshot, !isApplyingComposerInset,
            scrollState.operation == .idle,
            let anchor = sendAnchor,
            anchor.sendGeneration != scrollState.userInteractionGeneration,
            bottomReserveInset > 0.5,
            viewport.isLaidOut
        else { return }

        if !keyboardState.isVisibleOrTransitioning, viewport.offsetY <= viewport.targetOffsetForRealBottom + 0.5 {
            clearSendAnchorTracking()
            return
        }

        let boundsOverride = reconcileBoundsHeightOverride(for: viewport)
        let effectiveBounds = boundsOverride ?? viewport.boundsHeight
        let offsetNeeded = max(
            0, viewport.offsetY + effectiveBounds - viewport.composerOcclusion - viewport.realContentHeight
        )
        let measuredNeeded =
            measuredSendTarget(
                rowID: anchor.rowID, in: listView, boundsHeightOverride: boundsOverride
            )?.neededReserve ?? bottomReserveInset
        let capped = min(bottomReserveInset, measuredNeeded, offsetNeeded)
        if capped < bottomReserveInset - 0.5 {
            setBottomReserveInset(capped, in: listView)
        }
        if !keyboardState.isVisibleOrTransitioning, capped <= 0.5 {
            clearSendAnchorTracking()
        }
    }

    func initialSendBoundsOverride(for viewport: TranscriptViewport) -> CGFloat? {
        if let hidingOverride = reconcileBoundsHeightOverride(for: viewport) { return hidingOverride }
        guard keyboardState.isVisibleOrTransitioning else { return nil }
        return keyboardState.restingBoundsHeightForReservation(
            currentBoundsHeight: viewport.boundsHeight,
            windowHeight: view.window?.bounds.height ?? viewport.boundsHeight
        )
    }

    func scheduleSendAnimationWatchdog(attemptID: UUID, anchorRowID: String) {
        let operation: TranscriptScrollOperation = .localSend(attemptID: attemptID, anchorRowID: anchorRowID)
        let interactionGen = scrollState.userInteractionGeneration
        let expectedScope = lastScopeKey
        recoveryTask?.cancel()
        recoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !self.isTornDown, !Task.isCancelled,
                self.lastScopeKey == expectedScope,
                self.scrollState.operation == operation,
                self.scrollState.userInteractionGeneration == interactionGen
            else { return }
            self.activeCorrectionPasses = 2
            self.scheduleBoundedSendAlignment(attemptID: attemptID, anchorRowID: anchorRowID)
        }
    }
}
