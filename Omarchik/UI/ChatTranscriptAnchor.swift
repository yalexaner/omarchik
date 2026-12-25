import UIKit

@MainActor
final class SpacerCell: UICollectionViewCell {
    private var heightConstraint: NSLayoutConstraint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        let constraint = contentView.heightAnchor.constraint(equalToConstant: 1)
        constraint.priority = UILayoutPriority(999)
        constraint.isActive = true
        heightConstraint = constraint
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(height: CGFloat) {
        let clamped = max(0, height)
        if heightConstraint?.constant != clamped {
            heightConstraint?.constant = clamped
            invalidateIntrinsicContentSize()
        }
    }
}

extension ChatTranscriptViewController {
    struct SendTarget {
        let targetOffset: CGFloat
        let desiredBottomY: CGFloat
        let spacerHeight: CGFloat
        let rowMaxY: CGFloat
    }

    struct QueuedSendIntent {
        let intent: LocalSendIntent
        let scopeKey: String
        let interactionGeneration: Int
    }

    static func makeSpacerSection(estimatedHeight: CGFloat) -> NSCollectionLayoutSection {
        let size = NSCollectionLayoutSize(
            widthDimension: .fractionalWidth(1.0),
            heightDimension: .estimated(max(1, estimatedHeight))
        )
        let item = NSCollectionLayoutItem(layoutSize: size)
        let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = 0
        section.contentInsets = .zero
        return section
    }

    func makeSpacerRegistration() -> UICollectionView.CellRegistration<SpacerCell, CGFloat> {
        UICollectionView.CellRegistration { cell, _, height in
            cell.backgroundConfiguration = .clear()
            cell.configure(height: height)
        }
    }

    func updateMaterializedSpacerCell(scopeKey: String, height: CGFloat) {
        guard let listView = collectionView,
            let path = dataSource?.indexPath(for: .spacer(scope: scopeKey)),
            let cell = listView.cellForItem(at: path) as? SpacerCell
        else { return }
        cell.configure(height: height)
    }

    func applySpacerSnapshot(height: CGFloat, completion: (@MainActor () -> Void)? = nil) {
        let rounded = max(0, (height * 2).rounded() / 2)
        let nextHeight = lastItemIDs.isEmpty ? 0 : rounded
        guard let dataSource, let listView = collectionView else {
            footerSpacerHeight = nextHeight
            completion?()
            return
        }
        let spacerID = CellID.spacer(scope: lastScopeKey)
        let wantsSpacer = nextHeight > 0
        if abs(nextHeight - footerSpacerHeight) < 0.5, (dataSource.indexPath(for: spacerID) != nil) == wantsSpacer {
            completion?()
            return
        }
        footerSpacerHeight = nextHeight
        guard !isApplyingSnapshot else { return }
        let snapshot = spacerUpdatedSnapshot(
            from: dataSource.snapshot(), spacerID: spacerID, nextHeight: nextHeight
        )
        isApplyingSnapshot = true
        UIView.performWithoutAnimation {
            dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.isApplyingSnapshot = false
                    if let next = self.nextPendingConfig, next.scopeKey != self.lastScopeKey {
                        self.pendingConfig = nil
                        self.apply(next)
                        return
                    }
                    if completion != nil || self.nextPendingConfig == nil {
                        listView.layoutIfNeeded()
                    }
                    completion?()
                    if !self.isApplyingSnapshot, let next = self.nextPendingConfig {
                        self.pendingConfig = nil
                        self.apply(next)
                    }
                }
            }
        }
    }

    private func spacerUpdatedSnapshot(
        from base: NSDiffableDataSourceSnapshot<Section, CellID>, spacerID: CellID, nextHeight: CGFloat
    ) -> NSDiffableDataSourceSnapshot<Section, CellID> {
        var snapshot = base
        guard nextHeight > 0 else {
            if snapshot.sectionIdentifiers.contains(.spacer) { snapshot.deleteSections([.spacer]) }
            return snapshot
        }
        if !snapshot.sectionIdentifiers.contains(.spacer) { snapshot.appendSections([.spacer]) }
        if snapshot.indexOfItem(spacerID) == nil {
            let stale = snapshot.itemIdentifiers(inSection: .spacer)
            if !stale.isEmpty { snapshot.deleteItems(stale) }
            snapshot.appendItems([spacerID], toSection: .spacer)
        } else {
            updateMaterializedSpacerCell(scopeKey: lastScopeKey, height: nextHeight)
            snapshot.reconfigureItems([spacerID])
        }
        return snapshot
    }

    func clearSettledSpacerIfSafe() {
        guard !hasActiveRunOrSend, footerSpacerHeight > 0, let anchorBottomY = spacerAnchor?.bottomY,
            scrollState.operation == .idle, !scrollState.isUserDragging,
            !isApplyingSnapshot, nextPendingConfig == nil,
            let listView = collectionView, !listView.isDragging, !listView.isDecelerating
        else { return }
        listView.layoutIfNeeded()
        let viewport = currentViewport(listView)
        guard TranscriptFooterGeometry.shouldClearSpacerOnSettle(anchorBottomY: anchorBottomY, viewport: viewport)
        else { return }
        spacerAnchor = nil
        applySpacerSnapshot(height: 0)
    }

    func performJumpToBottom() {
        guard let listView = collectionView, !lastItemIDs.isEmpty else { return }
        prependAnchor = nil
        spacerAnchor = nil
        let scope = lastScopeKey
        let interactionGen = scrollState.userInteractionGeneration
        let generation = scrollState.beginJumpToBottom()
        reportReturnButton(false)
        applySpacerSnapshot(height: 0) { [weak self] in
            guard let self, !self.isTornDown,
                self.lastScopeKey == scope,
                self.scrollState.operation == .jumpToBottom(generation: generation),
                self.scrollState.userInteractionGeneration == interactionGen,
                !self.lastItemIDs.isEmpty
            else { return }
            let targetOffset = self.currentViewport(listView).targetOffsetForRealBottom
            listView.setContentOffset(
                CGPoint(x: listView.contentOffset.x, y: targetOffset), animated: !self.reduceMotion
            )
            if self.reduceMotion || abs(listView.contentOffset.y - targetOffset) <= 0.5 {
                self.activeCorrectionPasses = 2
                self.scheduleBoundedBottomCorrection(operation: .jumpToBottom(generation: generation))
            }
        }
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
        let activeRemoved =
            if case .localSend(_, let rowID) = scrollState.operation { !nextItemIDs.contains(rowID) } else { false }
        let spacerRemoved = spacerAnchor.map { !nextItemIDs.contains($0.rowID) } ?? false
        guard activeRemoved || spacerRemoved else { return }
        cancelActiveEntranceAnimation()
        if activeRemoved {
            scrollState.cancelOperation()
            activeCorrectionPasses = 0
            recoveryTask?.cancel()
            recoveryTask = nil
            if let listView = collectionView { listView.setContentOffset(listView.contentOffset, animated: false) }
        }
        spacerAnchor = nil
        footerSpacerHeight = 0
    }

    func processQueuedSendIntentIfReady() {
        guard let queued = queuedSendIntent, !isApplyingSnapshot, nextPendingConfig == nil,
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
        guard currentViewport(listView).isLaidOut,
            let measured = measuredSendTarget(rowID: intent.userPresentationID, in: listView)
        else { return }

        cancelQueuedSendIntent()
        prependAnchor = nil
        activeCorrectionPasses = 0
        recoveryTask?.cancel()
        recoveryTask = nil
        beginLocalSendAnchor(intent: intent, measured: measured)
    }

    private func beginLocalSendAnchor(intent: LocalSendIntent, measured: SendTarget) {
        let expectedScope = lastScopeKey
        let rowID = intent.userPresentationID
        let interactionGen = scrollState.userInteractionGeneration
        let operation: TranscriptScrollOperation = .localSend(attemptID: intent.attemptID, anchorRowID: rowID)
        spacerAnchor = measured.spacerHeight > 0 ? (rowID, measured.desiredBottomY) : nil
        scrollState.beginLocalSend(attemptID: intent.attemptID, anchorRowID: rowID)
        applySpacerSnapshot(height: measured.spacerHeight) { [weak self] in
            guard let self, !self.isTornDown,
                self.lastScopeKey == expectedScope,
                self.scrollState.operation == operation,
                self.scrollState.userInteractionGeneration == interactionGen,
                let listView = self.collectionView
            else { return }
            let finalTarget = self.measuredSendTarget(rowID: rowID, in: listView) ?? measured
            self.spacerAnchor = finalTarget.spacerHeight > 0 ? (rowID, finalTarget.desiredBottomY) : nil
            let composerTravel = max(48, finalTarget.desiredBottomY - finalTarget.rowMaxY)
            if abs(listView.contentOffset.y - finalTarget.targetOffset) > 0.5 {
                listView.setContentOffset(
                    CGPoint(x: listView.contentOffset.x, y: finalTarget.targetOffset), animated: false
                )
            }
            listView.layoutIfNeeded()
            self.startLocalSendEntrance(rowID: rowID, travel: composerTravel, in: listView)
            self.activeCorrectionPasses = 2
            self.scheduleBoundedSendAlignment(attemptID: intent.attemptID, anchorRowID: rowID)
            self.updateReturnButtonVisibility()
        }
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
        let spacerHeight: CGFloat =
            if targetOffset > viewport.minimumOffsetY + 0.5 {
                TranscriptFooterGeometry.spacerHeight(
                    desiredUnobscuredBottomY: desiredBottomY, realContentEndY: viewport.realContentEndY
                )
            } else {
                0
            }
        return SendTarget(
            targetOffset: targetOffset, desiredBottomY: desiredBottomY,
            spacerHeight: spacerHeight, rowMaxY: attrs.frame.maxY
        )
    }

    func alignActiveLocalSendIfNeeded(in listView: UICollectionView) {
        guard case .localSend(let attemptID, let rowID) = scrollState.operation,
            !isApplyingSnapshot, nextPendingConfig == nil,
            let measured = measuredSendTarget(rowID: rowID, in: listView)
        else { return }
        let expectedScope = lastScopeKey
        let interactionGen = scrollState.userInteractionGeneration
        let operation: TranscriptScrollOperation = .localSend(attemptID: attemptID, anchorRowID: rowID)
        spacerAnchor = measured.spacerHeight > 0 ? (rowID, measured.desiredBottomY) : nil
        applySpacerSnapshot(height: measured.spacerHeight) { [weak self] in
            guard let self, !self.isTornDown,
                self.lastScopeKey == expectedScope,
                self.scrollState.operation == operation,
                self.scrollState.userInteractionGeneration == interactionGen,
                let listView = self.collectionView
            else { return }
            let refreshed = self.measuredSendTarget(rowID: rowID, in: listView) ?? measured
            self.spacerAnchor = refreshed.spacerHeight > 0 ? (rowID, refreshed.desiredBottomY) : nil
            if abs(listView.contentOffset.y - refreshed.targetOffset) > 0.5 {
                listView.setContentOffset(
                    CGPoint(x: listView.contentOffset.x, y: refreshed.targetOffset), animated: false
                )
            }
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
                self.scrollState.operation == operation
            else { return }
            self.activeCorrectionPasses = 0
            self.scrollState.completeLocalSend(attemptID: attemptID)
            self.updateReturnButtonVisibility()
        }
    }
}
