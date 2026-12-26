import SwiftUI
import UIKit

@MainActor
struct TranscriptHostedRow: View {
    let rowID: String
    let uiState: ChatTranscriptUIState
    let loadImage: ChatImageFetch?
    let onOpenImage: ((PresentedChatImage) -> Void)?
    let onSelectText: ((String) -> Void)?
    let onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void
    var onUserBubbleResize: ((UserBubbleResizeRequest) -> Void)?
    var onPassiveHeightChange: (CGFloat) -> Void = { _ in }
    var isAnimatingExplicitResize: () -> Bool = { false }

    var body: some View {
        Group {
            if let box = uiState.box(for: rowID) {
                TranscriptObservedRow(
                    box: box, uiState: uiState, loadImage: loadImage, onOpenImage: onOpenImage,
                    onSelectText: onSelectText, onAnimatedRowResize: onAnimatedRowResize,
                    onUserBubbleResize: onUserBubbleResize, onPassiveHeightChange: onPassiveHeightChange
                )
                .id(rowID)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .transaction { transaction in
            if !isAnimatingExplicitResize() { transaction.animation = nil }
        }
    }
}

@MainActor
private struct TranscriptObservedRow: View {
    let box: ChatTranscriptRowBox
    let uiState: ChatTranscriptUIState
    let loadImage: ChatImageFetch?
    let onOpenImage: ((PresentedChatImage) -> Void)?
    let onSelectText: ((String) -> Void)?
    let onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void
    let onUserBubbleResize: ((UserBubbleResizeRequest) -> Void)?
    let onPassiveHeightChange: (CGFloat) -> Void
    @State private var lastMeasuredHeight: CGFloat?

    var body: some View {
        rowContent
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: { newHeight in
                let changed = lastMeasuredHeight.map { abs(newHeight - $0) >= 0.5 } ?? true
                guard changed else { return }
                lastMeasuredHeight = newHeight
                onPassiveHeightChange(newHeight)
            }
    }

    @ViewBuilder private var rowContent: some View {
        switch box.item {
        case .user(let id, let message):
            UserMessageView(
                message: message, isConnected: box.isConnected,
                loadImage: loadImage, onOpenImage: onOpenImage,
                onSelectText: onSelectText, onAnimatedRowResize: onAnimatedRowResize,
                onUserBubbleResize: onUserBubbleResize, rowID: id, uiState: uiState
            )
            .id(id)
        case .assistantTurn(let turn):
            AssistantTurnView(
                turn: turn, isConnected: box.isConnected,
                loadImage: loadImage, onOpenImage: onOpenImage,
                onAnimatedRowResize: onAnimatedRowResize, uiState: uiState
            )
        case .standalone(let id, let message):
            StandaloneMessageView(
                message: message, isConnected: box.isConnected,
                loadImage: loadImage, onOpenImage: onOpenImage,
                onAnimatedRowResize: onAnimatedRowResize, rowID: id, uiState: uiState
            )
        }
    }
}

extension ChatTranscriptViewController {
    func configureDataSource(for listView: UICollectionView) {
        let rowReg = makeRowRegistration()
        let headerReg = makeHeaderRegistration()
        let emptyReg = makeEmptyRegistration()
        let spacerReg = makeSpacerRegistration()
        let source = UICollectionViewDiffableDataSource<Section, CellID>(
            collectionView: listView
        ) { [weak self] target, indexPath, cellID in
            switch cellID {
            case .loadEarlier:
                return target.dequeueConfiguredReusableCell(
                    using: headerReg, for: indexPath, item: self?.lastIsLoading ?? false
                )
            case .emptyState:
                return target.dequeueConfiguredReusableCell(using: emptyReg, for: indexPath, item: ())
            case .row:
                return target.dequeueConfiguredReusableCell(using: rowReg, for: indexPath, item: cellID)
            case .spacer:
                return target.dequeueConfiguredReusableCell(
                    using: spacerReg, for: indexPath, item: self?.footerSpacerHeight ?? 0
                )
            }
        }
        dataSource = source
    }

    private func makeRowRegistration() -> UICollectionView.CellRegistration<UICollectionViewCell, CellID> {
        UICollectionView.CellRegistration { [weak self] cell, _, cellID in
            guard let self, case .row(_, let rowID) = cellID else { return }
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = UIHostingConfiguration {
                TranscriptHostedRow(
                    rowID: rowID, uiState: self.uiState,
                    loadImage: self.loadImage, onOpenImage: self.onOpenImage,
                    onSelectText: { [weak self] text in self?.onSelectText?(text) },
                    onAnimatedRowResize: { [weak self] mutation in
                        guard let self else {
                            mutation()
                            return
                        }
                        self.animateRowResize(rowID: cellID, mutation: mutation)
                    },
                    onUserBubbleResize: { [weak self] request in
                        guard let self else {
                            request.runImmediate()
                            return
                        }
                        self.animateUserBubbleResize(rowID: cellID, request: request)
                    },
                    onPassiveHeightChange: { [weak self] height in
                        self?.enqueuePassiveRowFlush(rowID: cellID, measuredHeight: height)
                    },
                    isAnimatingExplicitResize: { [weak self] in
                        self?.isAnimatingExplicitResize(rowID: cellID) ?? false
                    }
                )
            }
            .margins(.all, 0)
            cell.clipsToBounds = true
            cell.contentView.clipsToBounds = true
        }
    }

    private func makeHeaderRegistration() -> UICollectionView.CellRegistration<UICollectionViewCell, Bool> {
        UICollectionView.CellRegistration { [weak self] cell, _, loading in
            guard let self else { return }
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = UIHostingConfiguration {
                Button("Load Earlier Messages") { [weak self] in self?.onLoadEarlier?() }
                    .disabled(loading)
                    .frame(maxWidth: .infinity)
            }
            .margins(.all, 0)
        }
    }

    private func makeEmptyRegistration() -> UICollectionView.CellRegistration<UICollectionViewCell, Void> {
        UICollectionView.CellRegistration { [weak self] cell, _, _ in
            guard let self else { return }
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = UIHostingConfiguration {
                TranscriptEmptyStateView(
                    isLoading: self.lastShowsEmptyLoading,
                    historyError: self.lastHistoryError,
                    onRetry: { [weak self] in self?.triggerRefresh() }
                )
            }
            .margins(.all, 0)
        }
    }

    func applySnapshot(
        scopeKey: String, itemIDs: [String], hasOlderPage: Bool,
        reconfigureLoadEarlier: Bool, reconfigureEmptyState: Bool
    ) {
        guard let dataSource else { return }
        if itemIDs.isEmpty {
            footerSpacerHeight = 0
            spacerAnchor = nil
        }
        var snapshot = NSDiffableDataSourceSnapshot<Section, CellID>()
        snapshot.appendSections([.main])
        if hasOlderPage { snapshot.appendItems([.loadEarlier(scope: scopeKey)], toSection: .main) }
        if itemIDs.isEmpty {
            snapshot.appendItems([.emptyState(scope: scopeKey)], toSection: .main)
        } else {
            snapshot.appendItems(itemIDs.map { .row(scope: scopeKey, id: $0) }, toSection: .main)
        }
        let existing = Set(dataSource.snapshot().itemIdentifiers)
        if footerSpacerHeight > 0, !itemIDs.isEmpty {
            let spacerID = CellID.spacer(scope: scopeKey)
            snapshot.appendSections([.spacer])
            snapshot.appendItems([spacerID], toSection: .spacer)
            if existing.contains(spacerID) {
                updateMaterializedSpacerCell(scopeKey: scopeKey, height: footerSpacerHeight)
                snapshot.reconfigureItems([spacerID])
            }
        }
        if reconfigureLoadEarlier, hasOlderPage, existing.contains(.loadEarlier(scope: scopeKey)) {
            snapshot.reconfigureItems([.loadEarlier(scope: scopeKey)])
        }
        if reconfigureEmptyState, itemIDs.isEmpty, existing.contains(.emptyState(scope: scopeKey)) {
            snapshot.reconfigureItems([.emptyState(scope: scopeKey)])
        }
        isApplyingSnapshot = true
        UIView.performWithoutAnimation {
            dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.isApplyingSnapshot = false
                    if self.nextPendingConfig == nil || self.nextPendingConfig?.scopeKey == self.lastScopeKey {
                        self.collectionView?.layoutIfNeeded()
                    }
                    self.onSnapshotApplied()
                }
            }
        }
    }

    func capturePrependAnchorIfNeeded(
        previousIDs: [String], nextIDs: [String], previousHasOlderPage: Bool, nextHasOlderPage: Bool
    ) {
        guard let listView = collectionView, !scrollState.isUserDragging, !scrollState.isDecelerating,
            !listView.isDecelerating, !previousIDs.isEmpty, !nextIDs.isEmpty
        else { return }
        let unobscured = unobscuredRect(in: listView)
        let visibleRows = listView.indexPathsForVisibleItems.sorted().compactMap { indexPath -> (String, CGRect)? in
            guard case .row(_, let id) = dataSource?.itemIdentifier(for: indexPath),
                let attrs = listView.layoutAttributesForItem(at: indexPath),
                attrs.frame.intersects(unobscured)
            else { return nil }
            return (id, attrs.frame)
        }
        guard let firstVisible = visibleRows.first else { return }
        let headerChanged = previousHasOlderPage != nextHasOlderPage
        let prevIdx = previousIDs.firstIndex(of: firstVisible.0) ?? 0
        let nextIdx = nextIDs.firstIndex(of: firstVisible.0)
        let prefixChanged =
            headerChanged
            || (nextIdx.map { Array(nextIDs.prefix($0)) != Array(previousIDs.prefix(prevIdx)) } ?? true)
        guard prefixChanged else { return }

        let nextSet = Set(nextIDs)
        let chosen: (String, CGRect)? =
            visibleRows.first(where: { nextSet.contains($0.0) })
            ?? nearestSurvivingRow(around: prevIdx, in: previousIDs, nextSet: nextSet, fallbackFrame: firstVisible.1)
        guard let anchor = chosen else { return }
        prependAnchor = PrependAnchor(
            rowID: anchor.0, relativeMinY: anchor.1.minY - listView.contentOffset.y,
            interactionGeneration: scrollState.userInteractionGeneration,
            snapshotGeneration: snapshotGeneration
        )
    }

    private func nearestSurvivingRow(
        around index: Int, in previousIDs: [String], nextSet: Set<String>, fallbackFrame: CGRect
    ) -> (String, CGRect)? {
        for offset in 1..<previousIDs.count {
            if index + offset < previousIDs.count, nextSet.contains(previousIDs[index + offset]) {
                return (previousIDs[index + offset], fallbackFrame)
            }
            if index - offset >= 0, nextSet.contains(previousIDs[index - offset]) {
                return (previousIDs[index - offset], fallbackFrame)
            }
        }
        return nil
    }

    func reapplyPrependAnchorIfNeeded() {
        guard let anchor = prependAnchor, let listView = collectionView, let dataSource else { return }
        guard !scrollState.isUserDragging, !scrollState.isDecelerating, !listView.isDecelerating,
            anchor.interactionGeneration == scrollState.userInteractionGeneration,
            anchor.snapshotGeneration == snapshotGeneration
        else {
            prependAnchor = nil
            return
        }
        guard let indexPath = dataSource.indexPath(for: .row(scope: lastScopeKey, id: anchor.rowID)),
            let attrs = listView.layoutAttributesForItem(at: indexPath)
        else {
            prependAnchor = nil
            return
        }
        let viewport = currentViewport(listView)
        let clamped = min(viewport.maximumOffsetY, max(viewport.minimumOffsetY, attrs.frame.minY - anchor.relativeMinY))
        if abs(listView.contentOffset.y - clamped) > 0.5 {
            listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: clamped), animated: false)
        }
    }

    func isLastRowMaterialized(in listView: UICollectionView) -> Bool {
        guard let lastID = lastItemIDs.last,
            let lastPath = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: lastID)),
            listView.indexPathsForVisibleItems.contains(lastPath),
            let attrs = listView.layoutAttributesForItem(at: lastPath)
        else { return false }
        return attrs.frame.intersects(unobscuredRect(in: listView))
    }

    func ensureLastRowAligned(in listView: UICollectionView) {
        let viewport = currentViewport(listView)
        let isLongChat = viewport.targetOffsetForRealBottom > viewport.minimumOffsetY + 0.5
        let needsAlign =
            abs(listView.contentOffset.y - viewport.targetOffsetForRealBottom) > 1
            || (isLongChat && !isLastRowMaterialized(in: listView))
        guard needsAlign else { return }
        listView.setContentOffset(
            CGPoint(x: listView.contentOffset.x, y: viewport.targetOffsetForRealBottom), animated: false
        )
        guard isLongChat, !isLastRowMaterialized(in: listView),
            let lastID = lastItemIDs.last,
            let lastPath = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: lastID))
        else { return }
        listView.scrollToItem(at: lastPath, at: .bottom, animated: false)
        listView.layoutIfNeeded()
    }

    func unobscuredRect(in listView: UICollectionView) -> CGRect {
        let bottomInset = max(0, listView.adjustedContentInset.bottom - keyboardState.temporaryBottomReserveInset)
        let height = max(0, listView.bounds.height - listView.adjustedContentInset.top - bottomInset)
        return CGRect(
            x: listView.contentOffset.x,
            y: listView.contentOffset.y + listView.adjustedContentInset.top,
            width: listView.bounds.width,
            height: height
        )
    }

    func currentViewport(_ listView: UICollectionView) -> TranscriptViewport {
        let reserve = keyboardState.temporaryBottomReserveInset
        return TranscriptViewport(
            offsetY: listView.contentOffset.y,
            boundsHeight: listView.bounds.height,
            topInset: listView.adjustedContentInset.top,
            bottomInset: max(0, listView.adjustedContentInset.bottom - reserve),
            contentHeight: listView.contentSize.height + reserve,
            footerSpacerHeight: laidOutSpacerHeight(in: listView) + reserve
        )
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        prependAnchor = nil
        pendingJump = nil
        sendDispatchTask?.cancel()
        sendDispatchTask = nil
        cancelQueuedSendIntent()
        cancelActiveEntranceAnimation()
        activeCorrectionPasses = 0
        recoveryTask?.cancel()
        recoveryTask = nil
        scrollState.beginManualScroll()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        scrollState.endDragging(willDecelerate: decelerate)
        drainPendingJumpIfReady(ignoreScrollViewDragging: true)
        if !decelerate {
            processQueuedSendIntentIfReady()
            reconcileOrClearSettledSpacer()
        }
        updateReturnButtonVisibility()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scrollState.endDecelerating()
        drainPendingJumpIfReady()
        processQueuedSendIntentIfReady()
        reconcileOrClearSettledSpacer()
        updateReturnButtonVisibility()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        switch scrollState.operation {
        case .jumpToBottom(let gen):
            activeCorrectionPasses = 2
            scheduleBoundedBottomCorrection(operation: .jumpToBottom(generation: gen))
        case .localSend(let attemptID, let rowID):
            activeCorrectionPasses = 2
            scheduleBoundedSendAlignment(attemptID: attemptID, anchorRowID: rowID)
        case .idle, .initialOpen:
            break
        }
        updateReturnButtonVisibility()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateReturnButtonVisibility()
    }
}
