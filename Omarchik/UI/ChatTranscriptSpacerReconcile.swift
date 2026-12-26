import CoreGraphics
import Observation
import UIKit

extension ChatTranscriptViewController {
    func clearSpacerTracking() {
        spacerReconcileTask?.cancel()
        spacerReconcileTask = nil
        clearPendingTerminalAnchorRows()
        needsSpacerAnchorReconcile = false
        spacerAnchor = nil
        setTemporaryBottomReserveInset(0, in: collectionView)
    }

    func clearPendingTerminalAnchorRows() {
        pendingTerminalAnchorRowIDs.removeAll()
        terminalAnchorSettleTask?.cancel()
        terminalAnchorSettleTask = nil
    }

    func laidOutSpacerHeight(in listView: UICollectionView) -> CGFloat {
        dataSource?.indexPath(for: .spacer(scope: lastScopeKey))
            .flatMap { listView.layoutAttributesForItem(at: $0)?.frame.height } ?? 0
    }

    func activeLiveSnapshots() -> [String: (live: LiveTurnState, expanded: Bool)] {
        var result: [String: (LiveTurnState, Bool)] = [:]
        for id in lastItemIDs {
            guard case .assistantTurn(let turn) = uiState.box(for: id)?.item,
                let live = turn.liveState, live.isActive
            else { continue }
            result[id] = (live, uiState.isLiveExpanded(turnID: id))
        }
        return result
    }

    func trackPendingTerminalRows(
        previousLive: [String: (live: LiveTurnState, expanded: Bool)], nextItemIDs: [String]
    ) {
        let nextSet = Set(nextItemIDs)
        pendingTerminalAnchorRowIDs = pendingTerminalAnchorRowIDs.filter { id in
            guard nextSet.contains(id), case .assistantTurn(let turn) = uiState.box(for: id)?.item else {
                return false
            }
            return turn.liveState?.isActive != true
        }
        guard spacerAnchor != nil || queuedSendIntent != nil else {
            clearPendingTerminalAnchorRows()
            return
        }
        for (id, previous) in previousLive where nextSet.contains(id) {
            guard case .assistantTurn(let turn) = uiState.box(for: id)?.item,
                turn.liveState?.isActive != true,
                terminalRowNeedsRemeasure(
                    rowID: id, previousLive: previous.live, nextTurn: turn, wasLiveExpanded: previous.expanded
                )
            else { continue }
            pendingTerminalAnchorRowIDs.insert(id)
        }
        if !pendingTerminalAnchorRowIDs.isEmpty {
            schedulePendingTerminalSettleCheck()
        } else {
            terminalAnchorSettleTask?.cancel()
            terminalAnchorSettleTask = nil
        }
    }

    private func terminalRowNeedsRemeasure(
        rowID: String, previousLive: LiveTurnState, nextTurn: AssistantTurn, wasLiveExpanded: Bool
    ) -> Bool {
        if wasLiveExpanded { return true }
        let prose = AssistantTurnPresentation.terminalProse(for: nextTurn)
        if prose.isEmpty { return !previousLive.text.isEmpty }
        for (index, text) in prose.enumerated() {
            let key = ChatTranscriptUIState.scopedKey(rowID: rowID, child: "prose-\(index)")
            if uiState.markdownPresentation(for: key).displayedSource?.text != text { return true }
        }
        return false
    }

    func hasPendingTerminalRows(after anchorRowID: String) -> Bool {
        guard !pendingTerminalAnchorRowIDs.isEmpty, let anchorIndex = lastItemIDs.firstIndex(of: anchorRowID)
        else { return false }
        return lastItemIDs.dropFirst(anchorIndex + 1).contains { pendingTerminalAnchorRowIDs.contains($0) }
    }

    func clearSettledSpacerIfSafe() {
        guard !hasActiveRunOrSend, let anchor = spacerAnchor, !hasPendingTerminalRows(after: anchor.rowID),
            scrollState.operation == .idle, !scrollState.isUserDragging, !scrollState.isDecelerating,
            !isApplyingSnapshot, nextPendingConfig == nil, queuedSendIntent == nil,
            let listView = collectionView, !listView.isDragging, !listView.isDecelerating
        else { return }
        updateWindowKeyboardTracking()
        guard keyboardState.canRetireSpacer, isComposerAtRestingHeight else { return }
        listView.layoutIfNeeded()
        let viewport = currentViewport(listView)
        guard let measured = measuredSendTarget(rowID: anchor.rowID, in: listView) else {
            if !lastItemIDs.contains(anchor.rowID) {
                spacerAnchor = nil
                clearPendingTerminalAnchorRows()
                applySpacerSnapshot(height: 0)
            }
            return
        }
        if footerSpacerHeight > 0 {
            guard
                TranscriptFooterGeometry.shouldClearSpacerOnSettle(
                    anchorBottomY: measured.desiredBottomY, viewport: viewport
                )
            else { return }
            spacerAnchor = nil
            clearPendingTerminalAnchorRows()
            applySpacerSnapshot(height: 0)
        } else if viewport.isLaidOut, viewport.realContentEndY >= measured.desiredBottomY {
            spacerAnchor = nil
            clearPendingTerminalAnchorRows()
        }
    }

    func releaseTemporaryBottomReserveIfCovered(in listView: UICollectionView) {
        guard keyboardState.temporaryBottomReserveInset > 0 else { return }
        guard let anchor = spacerAnchor else {
            setTemporaryBottomReserveInset(0, in: listView)
            return
        }
        let viewport = currentViewport(listView)
        let boundsOverride = spacerReconcileBoundsHeight(for: viewport)
        let measured = measuredSendTarget(rowID: anchor.rowID, in: listView, boundsHeightOverride: boundsOverride)
        let required: CGFloat =
            if let measured {
                targetReconciledSpacerHeight(measured: measured, viewport: viewport, anchor: anchor)
            } else {
                max(0, viewport.unobscuredBottomY - viewport.realContentEndY)
            }
        if laidOutSpacerHeight(in: listView) + 0.5 >= required {
            setTemporaryBottomReserveInset(0, in: listView)
        } else {
            needsSpacerAnchorReconcile = true
        }
    }

    func scheduleSpacerAnchorReconcile() {
        guard !isTornDown, spacerAnchor != nil else { return }
        needsSpacerAnchorReconcile = true
        guard !isApplyingSnapshot, nextPendingConfig == nil, spacerReconcileTask == nil else { return }
        spacerReconcileTask = Task { @MainActor [weak self] in
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            self.spacerReconcileTask = nil
            self.reconcileSpacerAnchorIfNeeded()
        }
    }

    func reconcileOrClearSettledSpacer() {
        if needsSpacerAnchorReconcile { reconcileSpacerAnchorIfNeeded() } else { clearSettledSpacerIfSafe() }
    }

    func reconcileSpacerAnchorIfNeeded() {
        guard !isTornDown, let anchor = spacerAnchor, let listView = collectionView else {
            needsSpacerAnchorReconcile = false
            return
        }
        guard !isApplyingSnapshot, nextPendingConfig == nil else {
            needsSpacerAnchorReconcile = true
            return
        }
        guard queuedSendIntent == nil, scrollState.operation == .idle else { return }
        needsSpacerAnchorReconcile = false
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        let boundsOverride = spacerReconcileBoundsHeight(for: viewport)
        guard let measured = measuredSendTarget(rowID: anchor.rowID, in: listView, boundsHeightOverride: boundsOverride)
        else {
            if !lastItemIDs.contains(anchor.rowID) {
                spacerAnchor = nil
                clearPendingTerminalAnchorRows()
                applySpacerSnapshot(height: 0)
            }
            return
        }
        let desiredSpacer = targetReconciledSpacerHeight(measured: measured, viewport: viewport, anchor: anchor)
        if abs(desiredSpacer - footerSpacerHeight) >= 0.5 {
            applySpacerSnapshot(height: desiredSpacer) { [weak self] in self?.finishSpacerAnchorReconcile(for: anchor) }
        } else {
            listView.layoutIfNeeded()
            releaseTemporaryBottomReserveIfCovered(in: listView)
            finishSpacerAnchorReconcile(for: anchor)
        }
    }

    func retractableLiveContentHeight(after anchorRowID: String, in listView: UICollectionView) -> CGFloat {
        guard hasActiveRunOrSend || !pendingTerminalAnchorRowIDs.isEmpty,
            let anchorIndex = lastItemIDs.firstIndex(of: anchorRowID)
        else { return 0 }
        var total: CGFloat = 0
        for id in lastItemIDs.dropFirst(anchorIndex + 1) {
            guard case .assistantTurn(let turn) = uiState.box(for: id)?.item,
                (hasActiveRunOrSend && turn.liveState?.isActive == true) || pendingTerminalAnchorRowIDs.contains(id),
                let path = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: id)),
                let attrs = listView.layoutAttributesForItem(at: path)
            else { continue }
            total += attrs.frame.height
        }
        return total
    }

    func pruneSettledTerminalRows(flushedRowIDs: Set<CellID>, in listView: UICollectionView) {
        guard !pendingTerminalAnchorRowIDs.isEmpty else { return }
        for cellID in flushedRowIDs {
            guard case .row(let scope, let rowID) = cellID, scope == lastScopeKey,
                pendingTerminalAnchorRowIDs.contains(rowID),
                isTerminalRowMarkdownSettled(rowID: rowID, in: listView, observe: false)
            else { continue }
            pendingTerminalAnchorRowIDs.remove(rowID)
        }
    }

    func reconcileOrClearAfterPassiveFlush(in listView: UICollectionView) {
        let boundsOverride = spacerReconcileBoundsHeight(for: currentViewport(listView))
        let measured = spacerAnchor.flatMap {
            measuredSendTarget(rowID: $0.rowID, in: listView, boundsHeightOverride: boundsOverride)
        }
        if let measured, measured.spacerHeight > footerSpacerHeight + 0.5 {
            scheduleSpacerAnchorReconcile()
        } else {
            clearSettledSpacerIfSafe()
        }
    }

    func spacerReconcileBoundsHeight(for viewport: TranscriptViewport) -> CGFloat? {
        guard let window = view.window else { return nil }
        let hiding = keyboardState.isTransitioning && keyboardState.targetOverlap < keyboardState.currentOverlap - 0.5
        let awaitingExpand = keyboardState.targetOverlap <= 0.5 && keyboardState.isLayoutShortened
        guard hiding || awaitingExpand else { return nil }
        return keyboardState.restingBoundsHeightForReservation(
            currentBoundsHeight: viewport.boundsHeight, windowHeight: window.bounds.height
        )
    }

    private func schedulePendingTerminalSettleCheck() {
        guard !isTornDown, !pendingTerminalAnchorRowIDs.isEmpty, terminalAnchorSettleTask == nil else { return }
        terminalAnchorSettleTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            self.terminalAnchorSettleTask = nil
            self.completePendingTerminalRowsIfReady()
        }
    }

    private func completePendingTerminalRowsIfReady() {
        guard !isTornDown, !pendingTerminalAnchorRowIDs.isEmpty, let listView = collectionView else { return }
        guard !isApplyingSnapshot, nextPendingConfig == nil else {
            schedulePendingTerminalSettleCheck()
            return
        }
        var settledIDs: [String] = []
        for rowID in pendingTerminalAnchorRowIDs
        where isTerminalRowMarkdownSettled(rowID: rowID, in: listView, observe: true) {
            settledIDs.append(rowID)
        }
        guard !settledIDs.isEmpty else { return }
        var flushedAny = false
        UIView.performWithoutAnimation {
            for rowID in settledIDs {
                let cellID = CellID.row(scope: lastScopeKey, id: rowID)
                passiveFlush.pendingRows.remove(cellID)
                guard !isAnimatingExplicitResize(rowID: cellID),
                    let path = dataSource?.indexPath(for: cellID),
                    let cell = listView.cellForItem(at: path)
                else { continue }
                cell.contentView.setNeedsLayout()
                cell.contentView.layoutIfNeeded()
                cell.invalidateIntrinsicContentSize()
                flushedAny = true
            }
            if flushedAny { listView.layoutIfNeeded() }
        }
        for rowID in settledIDs { pendingTerminalAnchorRowIDs.remove(rowID) }
        reconcileOrClearAfterPassiveFlush(in: listView)
        updateReturnButtonVisibility()
    }

    private func isTerminalRowMarkdownSettled(
        rowID: String, in listView: UICollectionView, observe: Bool
    ) -> Bool {
        guard let path = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: rowID)),
            listView.cellForItem(at: path) != nil,
            case .assistantTurn(let turn) = uiState.box(for: rowID)?.item
        else { return true }
        let prose = AssistantTurnPresentation.terminalProse(for: turn)
        for (index, text) in prose.enumerated() {
            let key = ChatTranscriptUIState.scopedKey(rowID: rowID, child: "prose-\(index)")
            let presentation = uiState.markdownPresentation(for: key)
            let settled = presentation.displayedSource?.text == text && presentation.displayedIsSettled
            if !settled {
                if observe {
                    withObservationTracking {
                        _ = presentation.displayedSource
                        _ = presentation.displayedIsSettled
                    } onChange: { [weak self] in
                        Task { @MainActor [weak self] in self?.schedulePendingTerminalSettleCheck() }
                    }
                }
                return false
            }
        }
        return true
    }

    private func finishSpacerAnchorReconcile(for anchor: SpacerAnchor) {
        guard !isTornDown, spacerAnchor == anchor, scrollState.operation == .idle, let listView = collectionView else {
            return
        }
        let canAlign =
            anchor.sendGeneration == scrollState.userInteractionGeneration
            && !scrollState.isUserDragging && !scrollState.isDecelerating
            && !listView.isDragging && !listView.isDecelerating
        let targetY = canAlign ? measuredSendTarget(rowID: anchor.rowID, in: listView)?.targetOffset : nil
        if let targetY, abs(listView.contentOffset.y - targetY) > 0.5 {
            listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: targetY), animated: false)
        }
        clearSettledSpacerIfSafe()
        updateReturnButtonVisibility()
    }

    private func targetReconciledSpacerHeight(
        measured: SendTarget, viewport: TranscriptViewport, anchor: SpacerAnchor
    ) -> CGFloat {
        let isAnchoredToSend = anchor.sendGeneration == scrollState.userInteractionGeneration
        let isScrolling =
            scrollState.isUserDragging || scrollState.isDecelerating
            || collectionView?.isDragging == true || collectionView?.isDecelerating == true
        let candidate: CGFloat
        if isAnchoredToSend {
            candidate = measured.spacerHeight
        } else if measured.spacerHeight <= 0.5, viewport.unobscuredBottomY > viewport.realContentEndY + 0.5 {
            candidate =
                keyboardState.temporaryBottomReserveInset > 0
                ? max(footerSpacerHeight, viewport.unobscuredBottomY - viewport.realContentEndY)
                : footerSpacerHeight
        } else {
            candidate = max(measured.spacerHeight, max(0, viewport.unobscuredBottomY - viewport.realContentEndY))
        }
        if isScrolling, candidate < footerSpacerHeight - 0.5 {
            needsSpacerAnchorReconcile = true
            return footerSpacerHeight
        }
        return candidate
    }
}
