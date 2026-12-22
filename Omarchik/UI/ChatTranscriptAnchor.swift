import UIKit

extension ChatTranscriptViewController {
    struct SendTarget {
        let targetOffset: CGFloat
        let desiredBottomY: CGFloat
        let spacerHeight: CGFloat
        let rowMaxY: CGFloat
    }

    struct HeldSendAnchor {
        let rowID: String
        var desiredBottomY: CGFloat
    }

    struct QueuedSendIntent {
        let intent: LocalSendIntent
        let scopeKey: String
        let interactionGeneration: Int
    }

    func recordIncomingSendIntent(_ intent: LocalSendIntent?, scopeKey: String) {
        guard let intent else {
            queuedSendIntent = nil
            return
        }
        guard intent.attemptID != lastConsumedSendAttemptID else { return }
        if queuedSendIntent?.intent.attemptID != intent.attemptID {
            pendingJump = nil
            queuedSendIntent = QueuedSendIntent(
                intent: intent, scopeKey: scopeKey,
                interactionGeneration: scrollState.userInteractionGeneration
            )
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

    func startLocalSendEntrance(rowID: String, travel: CGFloat, in listView: UICollectionView) {
        cancelActiveEntranceAnimation()
        guard !reduceMotion,
            let path = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: rowID)),
            let cell = listView.cellForItem(at: path)
        else { return }
        cell.transform = CGAffineTransform(translationX: 0, y: max(48, travel))
        cell.alpha = 0.01
        let animator = UIViewPropertyAnimator(duration: 0.34, dampingRatio: 0.88) {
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
        let activeRowID: String? =
            if case .localSend(_, let rowID) = scrollState.operation {
                rowID
            } else {
                heldSendAnchor?.rowID
            }
        guard let rowID = activeRowID, !nextItemIDs.contains(rowID) else { return }
        cancelActiveEntranceAnimation()
        if case .localSend = scrollState.operation {
            scrollState.cancelOperation()
            activeCorrectionPasses = 0
            recoveryTask?.cancel()
            recoveryTask = nil
            if let listView = collectionView {
                listView.setContentOffset(listView.contentOffset, animated: false)
            }
        }
        heldSendAnchor = nil
        if let listView = collectionView, footerSpacerHeight > 0 {
            let retired = TranscriptFooterGeometry.retiredSpacerOnScroll(viewport: currentViewport(listView))
            setFooterSpacerHeight(retired, in: listView)
        }
    }

    func processQueuedSendIntentIfReady() {
        guard let queued = queuedSendIntent, !isApplyingSnapshot, pendingConfig == nil,
            let listView = collectionView
        else { return }
        if queued.scopeKey != lastScopeKey || queued.interactionGeneration != scrollState.userInteractionGeneration {
            cancelQueuedSendIntent()
            return
        }
        if listView.isDragging { return }
        if scrollState.isUserDragging || listView.isDecelerating {
            listView.setContentOffset(listView.contentOffset, animated: false)
            scrollState.endManualScroll()
        }
        let intent = queued.intent
        guard lastItemIDs.contains(intent.userPresentationID) else {
            cancelQueuedSendIntent()
            return
        }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut,
            let measured = measuredSendTarget(rowID: intent.userPresentationID, in: listView)
        else { return }

        cancelQueuedSendIntent()
        prependAnchor = nil
        preservedReadingOffsetY = nil
        activeCorrectionPasses = 0
        recoveryTask?.cancel()
        recoveryTask = nil

        heldSendAnchor = HeldSendAnchor(rowID: intent.userPresentationID, desiredBottomY: measured.desiredBottomY)
        setFooterSpacerHeight(measured.spacerHeight, in: listView)
        let finalTarget = measuredSendTarget(rowID: intent.userPresentationID, in: listView) ?? measured
        heldSendAnchor?.desiredBottomY = finalTarget.desiredBottomY
        setFooterSpacerHeight(finalTarget.spacerHeight, in: listView)

        let composerTravel = max(48, finalTarget.desiredBottomY - finalTarget.rowMaxY)

        scrollState.beginLocalSend(attemptID: intent.attemptID, anchorRowID: intent.userPresentationID)
        listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: finalTarget.targetOffset), animated: false)
        listView.layoutIfNeeded()
        startLocalSendEntrance(rowID: intent.userPresentationID, travel: composerTravel, in: listView)
        activeCorrectionPasses = 2
        scheduleBoundedSendAlignment(attemptID: intent.attemptID, anchorRowID: intent.userPresentationID)
        updateReturnButtonVisibility()
    }

    func measuredSendTarget(rowID: String, in listView: UICollectionView) -> SendTarget? {
        guard let path = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: rowID)),
            let attrs = listView.layoutAttributesForItem(at: path)
        else { return nil }
        let viewport = currentViewport(listView)
        let targetOffset = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: attrs.frame.minY, topInset: viewport.topInset
        )
        let desiredBottomY = targetOffset + viewport.boundsHeight - viewport.bottomInset
        let spacerHeight = TranscriptFooterGeometry.spacerHeight(
            desiredUnobscuredBottomY: desiredBottomY, realContentEndY: viewport.realContentEndY
        )
        return SendTarget(
            targetOffset: targetOffset, desiredBottomY: desiredBottomY,
            spacerHeight: spacerHeight, rowMaxY: attrs.frame.maxY
        )
    }

    func alignActiveLocalSendIfNeeded(in listView: UICollectionView) {
        guard case .localSend(_, let rowID) = scrollState.operation,
            let measured = measuredSendTarget(rowID: rowID, in: listView)
        else { return }
        heldSendAnchor = HeldSendAnchor(rowID: rowID, desiredBottomY: measured.desiredBottomY)
        setFooterSpacerHeight(measured.spacerHeight, in: listView)
        let refreshed = measuredSendTarget(rowID: rowID, in: listView) ?? measured
        heldSendAnchor?.desiredBottomY = refreshed.desiredBottomY
        setFooterSpacerHeight(refreshed.spacerHeight, in: listView)
        if abs(listView.contentOffset.y - refreshed.targetOffset) > 0.5 {
            listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: refreshed.targetOffset), animated: false)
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
                    let listView = self.collectionView,
                    !self.isApplyingSnapshot, self.pendingConfig == nil
                else { return }
                listView.layoutIfNeeded()
                self.alignActiveLocalSendIfNeeded(in: listView)
            }
            guard let self, !self.isTornDown, !Task.isCancelled,
                self.lastScopeKey == expectedScope,
                self.scrollState.operation == operation
            else { return }
            self.activeCorrectionPasses = 0
            self.scrollState.completeLocalSend(attemptID: attemptID)
            if let listView = self.collectionView { self.recordPreservedReadingOffset(in: listView) }
            self.updateReturnButtonVisibility()
        }
    }

    func reconcileFooterSpacerOnLayout(in listView: UICollectionView) {
        guard !isUpdatingFooterLayout, !isApplyingSnapshot, pendingConfig == nil else { return }
        if lastItemIDs.isEmpty {
            heldSendAnchor = nil
            preservedReadingOffsetY = nil
            setFooterSpacerHeight(0, in: listView)
            return
        }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut, !scrollState.isUserDragging, !listView.isDecelerating else { return }

        if let anchor = heldSendAnchor, reconcileHeldAnchor(anchor, in: listView) { return }

        guard scrollState.operation == .idle else { return }
        let adjustment = TranscriptFooterGeometry.shrinkSafeAdjustment(
            preservedOffsetY: preservedReadingOffsetY, viewport: viewport
        )
        setFooterSpacerHeight(adjustment.spacerHeight, in: listView)
        if let restored = adjustment.restoredOffsetY {
            restoreOffsetIfNeeded(restored, in: listView)
        }
        collapseBlankSpacerViewportIfNeeded(in: listView)
        if preservedReadingOffsetY == nil { recordPreservedReadingOffset(in: listView) }
    }

    private func reconcileHeldAnchor(_ anchor: HeldSendAnchor, in listView: UICollectionView) -> Bool {
        guard let measured = measuredSendTarget(rowID: anchor.rowID, in: listView) else {
            heldSendAnchor = nil
            if case .localSend = scrollState.operation { scrollState.cancelOperation() }
            return false
        }
        heldSendAnchor?.desiredBottomY = measured.desiredBottomY
        setFooterSpacerHeight(measured.spacerHeight, in: listView)
        if scrollState.operation == .idle, let preserved = preservedReadingOffsetY {
            if listView.contentOffset.y < preserved - 0.5 {
                restoreOffsetIfNeeded(preserved, in: listView)
            }
        }
        return true
    }

    private func restoreOffsetIfNeeded(_ targetOffsetY: CGFloat, in listView: UICollectionView) {
        let updated = currentViewport(listView)
        let clamped = min(updated.maximumOffsetY, max(updated.minimumOffsetY, targetOffsetY))
        if abs(listView.contentOffset.y - clamped) > 0.5 {
            listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: clamped), animated: false)
        }
    }

    func handleScrollProgress(in listView: UICollectionView) {
        let isUserMoving = scrollState.isUserDragging || listView.isDragging || listView.isDecelerating
        guard isUserMoving else { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        let inBounds =
            viewport.offsetY >= viewport.minimumOffsetY - 0.5
            && viewport.offsetY <= viewport.maximumOffsetY + 0.5
        if inBounds { recordPreservedReadingOffset(in: listView) }
        guard !isUpdatingFooterLayout, !isApplyingSnapshot, pendingConfig == nil,
            footerSpacerHeight > 0, scrollState.operation == .idle, inBounds
        else { return }
        let retired = TranscriptFooterGeometry.retiredSpacerOnScroll(viewport: viewport)
        if retired < footerSpacerHeight - 0.5 { setFooterSpacerHeight(retired, in: listView) }
    }

    func recordPreservedReadingOffset(in listView: UICollectionView) {
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        preservedReadingOffsetY = min(viewport.maximumOffsetY, max(viewport.minimumOffsetY, viewport.offsetY))
    }

    func setFooterSpacerHeight(_ height: CGFloat, in listView: UICollectionView) {
        let rounded = max(0, (height * 2).rounded() / 2)
        guard abs(rounded - footerSpacerHeight) >= 0.5 else { return }
        isUpdatingFooterLayout = true
        footerSpacerHeight = rounded
        UIView.performWithoutAnimation {
            listView.collectionViewLayout.invalidateLayout()
            listView.layoutIfNeeded()
        }
        isUpdatingFooterLayout = false
    }

    func lastRealRowMaxY(in listView: UICollectionView) -> CGFloat? {
        guard let lastID = lastItemIDs.last,
            let lastPath = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: lastID))
        else { return nil }
        return listView.layoutAttributesForItem(at: lastPath)?.frame.maxY
    }

    func hasVisibleRealRow(in listView: UICollectionView) -> Bool {
        let unobscured = unobscuredRect(in: listView)
        return listView.indexPathsForVisibleItems.contains { indexPath in
            guard case .row = dataSource?.itemIdentifier(for: indexPath) else { return false }
            return listView.layoutAttributesForItem(at: indexPath)?.frame.intersects(unobscured) ?? false
        }
    }

    func collapseBlankSpacerViewportIfNeeded(in listView: UICollectionView) {
        guard footerSpacerHeight > 0, !isApplyingSnapshot, pendingConfig == nil, !lastItemIDs.isEmpty else { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        let lastMaxY = lastRealRowMaxY(in: listView)
        let hasVisible = hasVisibleRealRow(in: listView)
        guard viewport.isPastLastRow(lastRowMaxY: lastMaxY, hasVisibleRealRow: hasVisible) else { return }
        setFooterSpacerHeight(0, in: listView)
        let updated = currentViewport(listView)
        listView.setContentOffset(
            CGPoint(x: listView.contentOffset.x, y: updated.targetOffsetForRealBottom), animated: false
        )
        recordPreservedReadingOffset(in: listView)
    }
}
