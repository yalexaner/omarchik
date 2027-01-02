import UIKit

extension ChatTranscriptViewController {
    func preflightUntouchedRowShrinkIfNeeded(
        dirtyRows: Set<CellID>,
        measuredHeights: [CellID: CGFloat],
        includeExplicitlyResizing: Bool = false,
        in listView: UICollectionView
    ) {
        guard let anchor = sendAnchor,
            anchor.sendGeneration == scrollState.userInteractionGeneration,
            !isActivelyScrolling(in: listView),
            scrollState.operation == .idle,
            let anchorIndex = lastItemIDs.firstIndex(of: anchor.rowID)
        else { return }
        var projectedShrink: CGFloat = 0
        for cellID in dirtyRows where includeExplicitlyResizing || !isAnimatingExplicitResize(rowID: cellID) {
            guard case .row(let scope, let rowID) = cellID, scope == lastScopeKey,
                let idx = lastItemIDs.firstIndex(of: rowID), idx >= anchorIndex,
                let path = dataSource?.indexPath(for: cellID),
                let currentHeight = listView.layoutAttributesForItem(at: path)?.frame.height,
                let targetHeight = measuredHeights[cellID],
                targetHeight < currentHeight - 0.5
            else { continue }
            projectedShrink += currentHeight - targetHeight
        }
        guard projectedShrink > 0.5 else { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        let projectedContentHeight = max(0, viewport.realContentHeight - projectedShrink)
        let boundsOverride = reconcileBoundsHeightOverride(for: viewport)
        guard
            let projected = measuredSendTarget(
                rowID: anchor.rowID, in: listView,
                boundsHeightOverride: boundsOverride,
                contentHeightOverride: projectedContentHeight
            ), projected.neededReserve > bottomReserveInset + 0.5
        else { return }
        setBottomReserveInset(projected.neededReserve, in: listView)
    }

    func reconcileBottomReserveIfNeeded(
        in listView: UICollectionView,
        alignUntouchedAnchor: Bool = false,
        ignoreScrollViewDragging: Bool = false
    ) {
        guard !isTornDown, !isApplyingSnapshot, !isApplyingComposerInset, nextPendingConfig == nil,
            queuedSendIntent == nil, scrollState.operation == .idle
        else { return }
        guard !lastItemIDs.isEmpty else {
            clearSendAnchorTracking()
            return
        }
        guard let anchor = sendAnchor else {
            if bottomReserveInset > 0 { setBottomReserveInset(0, in: listView) }
            return
        }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        let boundsOverride = reconcileBoundsHeightOverride(for: viewport)
        guard
            let measured = measuredSendTarget(
                rowID: anchor.rowID, in: listView, boundsHeightOverride: boundsOverride
            )
        else {
            if !lastItemIDs.contains(anchor.rowID) {
                clearSendAnchorTracking()
                clampOffsetToLegalMaximumIfNeeded(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging)
            }
            return
        }

        let activelyScrolling = isActivelyScrolling(
            in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging
        )
        guard measured.retainsSendAnchor else {
            if !activelyScrolling {
                clearSendAnchorTracking()
                clampOffsetToLegalMaximumIfNeeded(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging)
            }
            return
        }

        if anchor.sendGeneration == scrollState.userInteractionGeneration {
            reconcileUntouchedSendAnchor(
                anchor, measured: measured, alignUntouchedAnchor: alignUntouchedAnchor,
                ignoreScrollViewDragging: ignoreScrollViewDragging, in: listView
            )
            return
        }
        reconcileManuallyScrolledAnchor(
            measured: measured, viewport: viewport, boundsOverride: boundsOverride,
            ignoreScrollViewDragging: ignoreScrollViewDragging, in: listView
        )
    }

    private func reconcileUntouchedSendAnchor(
        _ anchor: SendAnchor, measured: SendTarget, alignUntouchedAnchor: Bool,
        ignoreScrollViewDragging: Bool, in listView: UICollectionView
    ) {
        let activelyScrolling = isActivelyScrolling(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging)
        let nextReserve = measured.neededReserve
        if activelyScrolling, nextReserve < bottomReserveInset - 0.5 { return }
        setBottomReserveInset(nextReserve, in: listView)
        if alignUntouchedAnchor, !activelyScrolling, nextReserve > 0.5 {
            if let targetY = measuredSendTarget(rowID: anchor.rowID, in: listView)?.targetOffset {
                if abs(listView.contentOffset.y - targetY) > 0.5 { setProgrammaticOffsetY(targetY, in: listView) }
            }
        }
        clampOffsetToLegalMaximumIfNeeded(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging)
    }

    private func reconcileManuallyScrolledAnchor(
        measured: SendTarget, viewport: TranscriptViewport, boundsOverride: CGFloat?,
        ignoreScrollViewDragging: Bool, in listView: UICollectionView
    ) {
        let activelyScrolling = isActivelyScrolling(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging)
        if activelyScrolling {
            if let boundsOverride, bottomReserveInset > 0.5 {
                let offsetNeeded = max(
                    0, viewport.offsetY + boundsOverride - viewport.composerOcclusion - viewport.realContentHeight
                )
                let target = min(measured.neededReserve, offsetNeeded)
                if target > bottomReserveInset + 0.5 { setBottomReserveInset(target, in: listView) }
            }
            return
        }
        let effectiveBounds = boundsOverride ?? viewport.boundsHeight
        let effectiveBottomTarget = max(
            viewport.minimumOffsetY, viewport.realContentHeight - (effectiveBounds - viewport.composerOcclusion)
        )
        if bottomReserveInset <= 0.5 || viewport.offsetY <= effectiveBottomTarget + 0.5 {
            clearSendAnchorTracking()
            clampOffsetToLegalMaximumIfNeeded(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging)
            return
        }
        let offsetNeeded = max(
            0, viewport.offsetY + effectiveBounds - viewport.composerOcclusion - viewport.realContentHeight
        )
        let capped = min(bottomReserveInset, measured.neededReserve, offsetNeeded)
        setBottomReserveInset(capped, in: listView)
        if capped <= 0.5 { sendAnchor = nil }
        clampOffsetToLegalMaximumIfNeeded(in: listView, ignoreScrollViewDragging: ignoreScrollViewDragging)
    }

    func performJumpToBottom() {
        guard let listView = collectionView, !lastItemIDs.isEmpty else { return }
        prependAnchor = nil
        clearSendAnchorTracking()
        let generation = scrollState.beginJumpToBottom()
        setReturnButtonVisible(false, animated: false)
        listView.layoutIfNeeded()
        let targetOffset = currentViewport(listView).targetOffsetForRealBottom
        let animated = !reduceMotion && listView.window != nil
        setProgrammaticOffsetY(targetOffset, animated: animated, in: listView)
        if !animated || abs(listView.contentOffset.y - targetOffset) <= 0.5 {
            activeCorrectionPasses = 2
            scheduleBoundedBottomCorrection(operation: .jumpToBottom(generation: generation))
        }
    }

    func recordIncomingSendIntent(_ intent: LocalSendIntent?, scopeKey: String) {
        guard let intent else {
            if queuedSendIntent != nil {
                queuedSendIntent = nil
                updateReturnButtonVisibility()
            }
            return
        }
        guard intent.attemptID != lastConsumedSendAttemptID else { return }
        if queuedSendIntent?.intent.attemptID != intent.attemptID {
            pendingJump = nil
            scrollState.disarmBottomFollow()
            queuedSendIntent = QueuedSendIntent(
                intent: intent, scopeKey: scopeKey,
                interactionGeneration: scrollState.userInteractionGeneration
            )
            setReturnButtonVisible(false, animated: false)
            updateReturnButtonVisibility()
        }
    }

    func cancelQueuedSendIntent() {
        guard let queued = queuedSendIntent else { return }
        queuedSendIntent = nil
        lastConsumedSendAttemptID = queued.intent.attemptID
        let attemptID = queued.intent.attemptID
        Task { @MainActor [weak self] in
            guard let self, !self.isTornDown else { return }
            self.onConsumeLocalSendIntent?(attemptID)
        }
    }

    func cancelActiveEntranceAnimation() {
        activeEntranceAnimator?.stopAnimation(true)
        activeEntranceAnimator = nil
        if let cell = activeEntranceCell {
            cell.transform = .identity
            cell.alpha = 1
        }
        activeEntranceCell = nil
    }

    func startLocalSendEntrance(rowID: String, in listView: UICollectionView) {
        cancelActiveEntranceAnimation()
        guard !reduceMotion,
            let path = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: rowID)),
            let cell = listView.cellForItem(at: path)
        else { return }
        cell.transform = CGAffineTransform(translationX: 0, y: 28)
        cell.alpha = 0.25
        let animator = UIViewPropertyAnimator(duration: 0.26, dampingRatio: 0.90) {
            cell.transform = .identity
            cell.alpha = 1
        }
        activeEntranceCell = cell
        activeEntranceAnimator = animator
        animator.addCompletion { [weak self, weak cell] _ in
            Task { @MainActor [weak self, weak cell] in
                cell?.transform = .identity
                cell?.alpha = 1
                if self?.activeEntranceCell === cell {
                    self?.activeEntranceCell = nil
                    self?.activeEntranceAnimator = nil
                }
            }
        }
        animator.startAnimation()
    }

    func handleAnchorRowRemovalIfNeeded(nextItemIDs: [String]) {
        let activeRemoved =
            if case .localSend(_, let rowID) = scrollState.operation { !nextItemIDs.contains(rowID) } else { false }
        let anchorRemoved = sendAnchor.map { !nextItemIDs.contains($0.rowID) } ?? false
        guard activeRemoved || anchorRemoved else { return }
        cancelActiveEntranceAnimation()
        if activeRemoved {
            scrollState.cancelOperation()
            activeCorrectionPasses = 0
            recoveryTask?.cancel()
            recoveryTask = nil
            if let listView = collectionView {
                performProgrammaticScroll { listView.setContentOffset(listView.contentOffset, animated: false) }
            }
        }
        clearSendAnchorTracking()
    }

    func processQueuedSendIntentIfReady() {
        guard let queued = queuedSendIntent, !isApplyingSnapshot, nextPendingConfig == nil,
            let listView = collectionView
        else { return }
        if queued.scopeKey != lastScopeKey || queued.interactionGeneration != scrollState.userInteractionGeneration {
            cancelQueuedSendIntent()
            updateReturnButtonVisibility()
            return
        }
        if listView.isDragging { return }
        if scrollState.isUserDragging || scrollState.isDecelerating || listView.isDecelerating {
            listView.stopScrollingAndZooming()
            scrollState.endManualScroll()
        }
        let intent = queued.intent
        guard lastItemIDs.contains(intent.userPresentationID) else {
            cancelQueuedSendIntent()
            updateReturnButtonVisibility()
            return
        }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut,
            let measured = measuredSendTarget(
                rowID: intent.userPresentationID, in: listView,
                boundsHeightOverride: initialSendBoundsOverride(for: viewport)
            )
        else { return }

        cancelQueuedSendIntent()
        prependAnchor = nil
        activeCorrectionPasses = 0
        recoveryTask?.cancel()
        recoveryTask = nil
        beginLocalSendAnchor(intent: intent, measured: measured, in: listView)
    }

    private func beginLocalSendAnchor(
        intent: LocalSendIntent, measured: SendTarget, in listView: UICollectionView
    ) {
        let rowID = intent.userPresentationID
        scrollState.beginLocalSend(attemptID: intent.attemptID, anchorRowID: rowID)
        setReturnButtonVisible(false, animated: false)
        let animated =
            !reduceMotion && listView.window != nil && abs(listView.contentOffset.y - measured.targetOffset) > 0.5
        listView.layoutIfNeeded()
        applySendAlignment(rowID: rowID, measured: measured, animated: animated, in: listView)
        if !animated { listView.layoutIfNeeded() }
        startLocalSendEntrance(rowID: rowID, in: listView)
        if animated {
            activeCorrectionPasses = 0
            scheduleSendAnimationWatchdog(attemptID: intent.attemptID, anchorRowID: rowID)
        } else {
            activeCorrectionPasses = 2
            scheduleBoundedSendAlignment(attemptID: intent.attemptID, anchorRowID: rowID)
        }
        updateReturnButtonVisibility()
    }

    func measuredSendTarget(
        rowID: String,
        in listView: UICollectionView,
        boundsHeightOverride: CGFloat? = nil,
        composerOcclusionOverride: CGFloat? = nil,
        contentHeightOverride: CGFloat? = nil
    ) -> SendTarget? {
        guard let path = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: rowID)),
            let attrs = listView.layoutAttributesForItem(at: path)
        else { return nil }
        let viewport = currentViewport(listView)
        let targetOffset = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: attrs.frame.minY, topInset: viewport.topInset
        )
        let effectiveBoundsHeight = boundsHeightOverride ?? viewport.boundsHeight
        let effectiveComposerOcclusion = composerOcclusionOverride ?? viewport.composerOcclusion
        let effectiveContentHeight = max(0, contentHeightOverride ?? viewport.realContentHeight)
        let desiredBottomY = targetOffset + effectiveBoundsHeight - effectiveComposerOcclusion
        let retainsSendAnchor = targetOffset > viewport.minimumOffsetY + 0.5
        let neededReserve: CGFloat =
            if retainsSendAnchor {
                TranscriptFooterGeometry.reserveInset(
                    desiredUnobscuredBottomY: desiredBottomY, realContentHeight: effectiveContentHeight
                )
            } else {
                0
            }
        return SendTarget(
            targetOffset: targetOffset, desiredBottomY: desiredBottomY,
            neededReserve: neededReserve, retainsSendAnchor: retainsSendAnchor
        )
    }

    func alignActiveLocalSendIfNeeded(in listView: UICollectionView) {
        let viewport = currentViewport(listView)
        let boundsOverride = reconcileBoundsHeightOverride(for: viewport)
        guard case .localSend(_, let rowID) = scrollState.operation,
            !isApplyingSnapshot, nextPendingConfig == nil,
            let measured = measuredSendTarget(rowID: rowID, in: listView, boundsHeightOverride: boundsOverride)
        else { return }
        applySendAlignment(rowID: rowID, measured: measured, in: listView)
    }

    private func applySendAlignment(
        rowID: String, measured: SendTarget, animated: Bool = false, in listView: UICollectionView
    ) {
        let interactionGen = scrollState.userInteractionGeneration
        sendAnchor = measured.retainsSendAnchor ? SendAnchor(rowID: rowID, sendGeneration: interactionGen) : nil
        setBottomReserveInset(measured.neededReserve, in: listView)
        if abs(listView.contentOffset.y - measured.targetOffset) > 0.5 {
            setProgrammaticOffsetY(measured.targetOffset, animated: animated, in: listView)
        }
    }

    func scheduleBoundedSendAlignment(attemptID: UUID, anchorRowID: String) {
        let operation: TranscriptScrollOperation = .localSend(attemptID: attemptID, anchorRowID: anchorRowID)
        let interactionGen = scrollState.userInteractionGeneration
        let expectedScope = lastScopeKey
        recoveryTask?.cancel()
        recoveryTask = Task { @MainActor [weak self] in
            for _ in 0..<2 {
                await Task.yield()
                guard let self, !self.isTornDown, !Task.isCancelled,
                    self.lastScopeKey == expectedScope,
                    self.scrollState.operation == operation,
                    self.scrollState.userInteractionGeneration == interactionGen,
                    let listView = self.collectionView
                else { return }
                if !self.isApplyingSnapshot, self.nextPendingConfig == nil {
                    listView.layoutIfNeeded()
                    self.alignActiveLocalSendIfNeeded(in: listView)
                }
            }
            while !Task.isCancelled, let self, !self.isTornDown, self.isApplyingSnapshot {
                await Task.yield()
            }
            guard let self, !self.isTornDown, !Task.isCancelled,
                self.lastScopeKey == expectedScope,
                self.scrollState.operation == operation,
                let listView = self.collectionView
            else { return }
            self.activeCorrectionPasses = 0
            self.scrollState.completeLocalSend(attemptID: attemptID)
            self.reconcileBottomReserveIfNeeded(in: listView, alignUntouchedAnchor: true)
            self.clampOffsetToLegalMaximumIfNeeded(in: listView)
            self.updateReturnButtonVisibility()
        }
    }
}
