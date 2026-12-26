import SwiftUI
import UIKit

struct ChatTranscriptScrollView: View {
    let scopeKey: String
    let chat: Chat
    let isConnected: Bool
    let hasMeasuredComposerInset: Bool
    let composerInset: CGFloat
    var restingComposerInset: CGFloat?
    let pendingLocalSendIntent: LocalSendIntent?
    let uiState: ChatTranscriptUIState
    let loadImage: ChatImageFetch
    let onOpenImage: (PresentedChatImage) -> Void
    var onSelectText: (String) -> Void = { _ in }
    let onLoadEarlier: () -> Void
    let refresh: @Sendable () async -> Void
    let onConsumeLocalSendIntent: (UUID) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ChatTranscriptCollectionView(
            scopeKey: scopeKey,
            chat: chat,
            isConnected: isConnected,
            hasMeasuredComposerInset: hasMeasuredComposerInset,
            composerInset: composerInset,
            restingComposerInset: restingComposerInset,
            pendingLocalSendIntent: pendingLocalSendIntent,
            reduceMotion: reduceMotion,
            uiState: uiState,
            loadImage: loadImage,
            onOpenImage: onOpenImage,
            onSelectText: onSelectText,
            onLoadEarlier: onLoadEarlier,
            onRefresh: refresh,
            onConsumeLocalSendIntent: onConsumeLocalSendIntent
        )
        .ignoresSafeArea(.container, edges: .vertical)
    }
}

@MainActor
final class TranscriptCollectionView: UICollectionView {
    var onLayoutSubviews: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayoutSubviews?()
    }
}

@MainActor
final class TranscriptCompositionalLayout: UICollectionViewCompositionalLayout {
    var shouldSuppressStraddlingOffsetAdjustment: (([IndexPath], CGFloat) -> Bool)?
    private var lastBoundsWidth: CGFloat?

    override func prepare() {
        super.prepare()
        if let width = collectionView?.bounds.width, width > 0 { lastBoundsWidth = width }
    }

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
        if shouldZeroVerticalOffsetAdjustment(for: context) {
            context.contentOffsetAdjustment.y = 0
        }
        if let width = collectionView?.bounds.width, width > 0 { lastBoundsWidth = width }
        super.invalidateLayout(with: context)
    }

    private func shouldZeroVerticalOffsetAdjustment(for context: UICollectionViewLayoutInvalidationContext) -> Bool {
        guard abs(context.contentOffsetAdjustment.y) > 0.001,
            !context.invalidateEverything, !context.invalidateDataSourceCounts,
            let listView = collectionView, let previousWidth = lastBoundsWidth,
            abs(listView.bounds.width - previousWidth) < 0.5,
            let paths = context.invalidatedItemIndexPaths, !paths.isEmpty
        else { return false }
        let unobscuredTopY = listView.contentOffset.y + listView.adjustedContentInset.top
        return shouldSuppressStraddlingOffsetAdjustment?(paths, unobscuredTopY) == true
    }
}

extension ChatTranscriptViewController {
    typealias Section = TranscriptSection
    typealias CellID = TranscriptCellID
    typealias PrependAnchor = TranscriptPrependAnchor
    typealias PendingJump = TranscriptPendingJump
    typealias SendTarget = TranscriptSendTarget
    typealias QueuedSendIntent = TranscriptQueuedSendIntent
    typealias SpacerAnchor = TranscriptSpacerAnchor

    func makeLayout() -> UICollectionViewLayout {
        var listConfig = UICollectionLayoutListConfiguration(appearance: .plain)
        listConfig.showsSeparators = false
        listConfig.backgroundColor = .clear
        let layout = TranscriptCompositionalLayout { [weak self] sectionIndex, environment in
            if self?.dataSource?.sectionIdentifier(for: sectionIndex) == .spacer {
                return Self.makeSpacerSection(estimatedHeight: self?.footerSpacerHeight ?? 1)
            }
            let section = NSCollectionLayoutSection.list(using: listConfig, layoutEnvironment: environment)
            section.interGroupSpacing = 18
            section.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
            return section
        }
        layout.shouldSuppressStraddlingOffsetAdjustment = { [weak self] paths, unobscuredTopY in
            self?.shouldSuppressPassiveStraddlingAdjustment(paths: paths, unobscuredTopY: unobscuredTopY) ?? false
        }
        return layout
    }

    private func shouldSuppressPassiveStraddlingAdjustment(paths: [IndexPath], unobscuredTopY: CGFloat) -> Bool {
        guard !isTornDown, !isApplyingSnapshot, scrollState.operation == .idle,
            prependAnchor == nil, let listView = collectionView
        else { return false }
        var hasStraddlingAssistant = false
        for path in paths {
            guard let cellID = dataSource?.itemIdentifier(for: path), case .row(_, let rowID) = cellID,
                !isAnimatingExplicitResize(rowID: cellID), let cell = listView.cellForItem(at: path)
            else { return false }
            let frame = cell.frame
            if frame.maxY <= unobscuredTopY { return false }
            if frame.minY < unobscuredTopY, frame.maxY > unobscuredTopY {
                guard case .assistantTurn = uiState.box(for: rowID)?.item else { return false }
                hasStraddlingAssistant = true
            }
        }
        return hasStraddlingAssistant
    }

    func configureReturnButton() {
        returnButton.configureGlass { [weak self] in self?.requestJumpToBottom() }
        view.addSubview(returnButton)
        NSLayoutConstraint.activate([
            returnButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            returnButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            returnButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    func setReturnButtonVisible(_ visible: Bool, animated: Bool) {
        returnButton.setVisible(visible, animated: animated, reduceMotion: reduceMotion)
    }

    func updateReturnButtonVisibility() {
        guard let listView = collectionView else { return }
        scrollState.updateVisibility(
            viewport: currentViewport(listView),
            hasMessages: !lastItemIDs.isEmpty,
            hasPendingJump: pendingJump != nil,
            hasQueuedSend: queuedSendIntent != nil
        )
        setReturnButtonVisible(scrollState.showReturnButton, animated: scrollState.showReturnButton)
    }

    func requestJumpToBottom() {
        guard !isTornDown, !lastItemIDs.isEmpty else { return }
        setReturnButtonVisible(false, animated: false)
        cancelQueuedSendIntent()
        activeCorrectionPasses = 0
        recoveryTask?.cancel()
        recoveryTask = nil
        scrollState.cancelOperation()
        collectionView?.stopScrollingAndZooming()
        scrollState.endManualScroll()
        pendingJump = PendingJump(
            scopeKey: lastScopeKey, interactionGeneration: scrollState.userInteractionGeneration
        )
        drainPendingJumpIfReady()
    }

    func drainPendingJumpIfReady(ignoreScrollViewDragging: Bool = false) {
        guard let jump = pendingJump, !isTornDown, !isApplyingSnapshot, nextPendingConfig == nil else { return }
        if jump.scopeKey != lastScopeKey || jump.interactionGeneration != scrollState.userInteractionGeneration {
            pendingJump = nil
            updateReturnButtonVisibility()
            return
        }
        if scrollState.isUserDragging || (!ignoreScrollViewDragging && collectionView?.isDragging == true) {
            return
        }
        pendingJump = nil
        guard !lastItemIDs.isEmpty else {
            updateReturnButtonVisibility()
            return
        }
        collectionView?.stopScrollingAndZooming()
        scrollState.endManualScroll()
        performJumpToBottom()
    }

    func registerScrollIntents(from config: ChatTranscriptCollectionView) {
        onConsumeLocalSendIntent = config.onConsumeLocalSendIntent
        recordIncomingSendIntent(config.pendingLocalSendIntent, scopeKey: config.scopeKey)
    }

    func isAnimatingExplicitResize(rowID: CellID) -> Bool {
        (passiveFlush.explicitResizeCounts[rowID] ?? 0) > 0
    }

    func enqueuePassiveRowFlush(rowID: CellID, measuredHeight: CGFloat) {
        guard !isTornDown else { return }
        if isAnimatingExplicitResize(rowID: rowID) {
            passiveFlush.deferredDuringExplicitResize[rowID] = measuredHeight
            return
        }
        if !isApplyingSnapshot, cellMatchesMeasuredHeight(rowID: rowID, measuredHeight: measuredHeight) {
            return
        }
        passiveFlush.pendingRows.insert(rowID)
        schedulePassiveRowFlushIfNeeded()
    }

    private func cellMatchesMeasuredHeight(rowID: CellID, measuredHeight: CGFloat) -> Bool {
        guard let listView = collectionView,
            let path = dataSource?.indexPath(for: rowID),
            let cell = listView.cellForItem(at: path)
        else { return false }
        return abs(cell.bounds.height - measuredHeight) < 0.5
    }

    func schedulePassiveRowFlushIfNeeded() {
        guard !isTornDown, !isApplyingSnapshot, nextPendingConfig == nil,
            !passiveFlush.pendingRows.isEmpty, passiveFlush.flushTask == nil
        else { return }
        passiveFlush.flushTask = Task { @MainActor [weak self] in
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            self.passiveFlush.flushTask = nil
            self.flushPassiveRowResizes()
        }
    }

    func flushPassiveRowResizes() {
        guard !isTornDown, !isApplyingSnapshot, nextPendingConfig == nil else { return }
        let dirtyRows = passiveFlush.pendingRows
        guard !dirtyRows.isEmpty else { return }
        passiveFlush.pendingRows.removeAll()
        guard let listView = collectionView else { return }

        var flushedAny = false
        UIView.performWithoutAnimation {
            for cellID in dirtyRows where !isAnimatingExplicitResize(rowID: cellID) {
                if let path = dataSource?.indexPath(for: cellID), flushCellLayout(at: path, in: listView) {
                    flushedAny = true
                }
            }
            if flushedAny {
                listView.setNeedsLayout()
                listView.layoutIfNeeded()
            }
        }
        if flushedAny {
            pruneSettledTerminalRows(flushedRowIDs: dirtyRows, in: listView)
            reconcileOrClearAfterPassiveFlush(in: listView)
            updateReturnButtonVisibility()
        }
    }

    private func finishExplicitResize(rowID: CellID) {
        let remaining = (passiveFlush.explicitResizeCounts[rowID] ?? 0) - 1
        if remaining <= 0 {
            passiveFlush.explicitResizeCounts.removeValue(forKey: rowID)
            if let deferredHeight = passiveFlush.deferredDuringExplicitResize.removeValue(forKey: rowID) {
                enqueuePassiveRowFlush(rowID: rowID, measuredHeight: deferredHeight)
            }
        } else {
            passiveFlush.explicitResizeCounts[rowID] = remaining
        }
    }

    @discardableResult
    private func flushCellLayout(at indexPath: IndexPath, in listView: UICollectionView) -> Bool {
        guard let cell = listView.cellForItem(at: indexPath) else { return false }
        cell.contentView.setNeedsLayout()
        cell.contentView.layoutIfNeeded()
        cell.contentView.invalidateIntrinsicContentSize()
        cell.invalidateIntrinsicContentSize()
        return true
    }

    func animateUserBubbleResize(rowID: CellID, request: UserBubbleResizeRequest) {
        guard !isTornDown, !isApplyingSnapshot, let listView = collectionView, listView.window != nil,
            let indexPath = dataSource?.indexPath(for: rowID)
        else {
            request.runImmediate()
            return
        }
        passiveFlush.pendingRows.remove(rowID)
        passiveFlush.deferredDuringExplicitResize.removeValue(forKey: rowID)
        passiveFlush.explicitResizeCounts[rowID, default: 0] += 1
        let target = UserBubbleRevealTarget(
            rowID: rowID, scopeKey: lastScopeKey, interactionGeneration: scrollState.userInteractionGeneration
        )
        if request.isExpanding { prependAnchor = nil }

        if reduceMotion {
            request.mutate(false)
            flushCellLayout(at: indexPath, in: listView)
            UIView.performWithoutAnimation {
                applyUserBubbleBatch(in: listView, target: target, request: request, onBatchComplete: nil)
            }
            finishExplicitResize(rowID: rowID)
            request.onComplete()
            updateReturnButtonVisibility()
            return
        }

        let barrier = ResizeCompletionBarrier(expected: 3) { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.finishExplicitResize(rowID: rowID)
            request.onComplete()
            self.updateReturnButtonVisibility()
        }
        withAnimation(.snappy(duration: 0.22), completionCriteria: .removed) {
            request.mutate(true)
        } completion: {
            Task { @MainActor in barrier.arrive() }
        }
        flushCellLayout(at: indexPath, in: listView)
        UIView.animate(.snappy(duration: 0.22)) {
            applyUserBubbleBatch(
                in: listView, target: target, request: request, onBatchComplete: { barrier.arrive() }
            )
        } completion: {
            Task { @MainActor in barrier.arrive() }
        }
    }

    private func applyUserBubbleBatch(
        in listView: UICollectionView,
        target: UserBubbleRevealTarget,
        request: UserBubbleResizeRequest,
        onBatchComplete: (@MainActor () -> Void)?
    ) {
        listView.performBatchUpdates(nil) { _ in
            if let onBatchComplete { Task { @MainActor in onBatchComplete() } }
        }
        listView.layoutIfNeeded()
        guard request.isExpanding, !isTornDown, lastScopeKey == target.scopeKey,
            scrollState.userInteractionGeneration == target.interactionGeneration,
            !scrollState.isUserDragging, !listView.isDragging, !listView.isTracking,
            let indexPath = dataSource?.indexPath(for: target.rowID),
            let attrs = listView.layoutAttributesForItem(at: indexPath)
        else { return }
        let clampedOffset = min(max(0, request.textBubbleTopOffset), max(0, attrs.frame.height - 1))
        let pillHeight =
            returnButton.bounds.height > 0 ? returnButton.bounds.height : returnButton.intrinsicContentSize.height
        guard
            let targetY = TranscriptBubbleRevealGeometry.targetOffsetY(
                bubbleMinY: attrs.frame.minY + clampedOffset, bubbleMaxY: attrs.frame.maxY,
                viewport: currentViewport(listView), isReturnButtonVisible: scrollState.showReturnButton,
                returnButtonHeight: pillHeight
            )
        else { return }
        listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: targetY), animated: false)
    }
    func animateRowResize(rowID: CellID, mutation: @escaping @MainActor () -> Void) {
        guard !isTornDown, !isApplyingSnapshot, let listView = collectionView, listView.window != nil else {
            mutation()
            return
        }
        passiveFlush.pendingRows.remove(rowID)
        passiveFlush.deferredDuringExplicitResize.removeValue(forKey: rowID)
        passiveFlush.explicitResizeCounts[rowID, default: 0] += 1
        if reduceMotion {
            mutation()
        } else {
            withAnimation(.snappy(duration: 0.24)) { mutation() }
        }
        guard let indexPath = dataSource?.indexPath(for: rowID) else {
            finishExplicitResize(rowID: rowID)
            return
        }
        flushCellLayout(at: indexPath, in: listView)
        runRowResizeBatchUpdate(in: listView, rowID: rowID)
    }

    private func runRowResizeBatchUpdate(in listView: UICollectionView, rowID: CellID) {
        if reduceMotion {
            UIView.performWithoutAnimation { listView.performBatchUpdates(nil) }
            finishExplicitResize(rowID: rowID)
            updateReturnButtonVisibility()
            return
        }
        UIView.animate(
            withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
            options: [.beginFromCurrentState, .allowUserInteraction]
        ) {
            listView.performBatchUpdates(nil)
        } completion: { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.finishExplicitResize(rowID: rowID)
                self.updateReturnButtonVisibility()
            }
        }
    }
}
