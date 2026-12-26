import SwiftUI
import UIKit

@MainActor
struct ChatTranscriptCollectionView: UIViewControllerRepresentable {
    let scopeKey: String
    let chat: Chat
    let isConnected: Bool
    let hasMeasuredComposerInset: Bool
    let composerInset: CGFloat
    let jumpToBottomNonce: Int
    let pendingLocalSendIntent: LocalSendIntent?
    let reduceMotion: Bool
    let uiState: ChatTranscriptUIState
    let loadImage: ChatImageFetch
    let onOpenImage: (PresentedChatImage) -> Void
    var onSelectText: (String) -> Void = { _ in }
    let onLoadEarlier: () -> Void
    let onRefresh: @Sendable () async -> Void
    let onConsumeLocalSendIntent: (UUID) -> Void
    let onReturnButtonVisibilityChange: (Bool) -> Void

    func makeUIViewController(context: Context) -> ChatTranscriptViewController {
        ChatTranscriptViewController(uiState: uiState)
    }

    func updateUIViewController(_ controller: ChatTranscriptViewController, context: Context) {
        controller.scheduleApply(self)
    }

    static func dismantleUIViewController(_ controller: ChatTranscriptViewController, coordinator: ()) {
        controller.teardown()
    }
}

@MainActor
final class ChatTranscriptViewController: UIViewController, UICollectionViewDelegate {
    let uiState: ChatTranscriptUIState
    var collectionView: TranscriptCollectionView?
    var dataSource: UICollectionViewDiffableDataSource<Section, CellID>?
    private let refreshControl = UIRefreshControl()

    var scrollState = TranscriptScrollState()
    var lastScopeKey = ""
    var lastItemIDs: [String] = []
    private var lastHasOlderPage = false
    var lastIsLoading = false
    var lastShowsEmptyLoading = false
    var lastHistoryError: String?
    private var lastComposerInset: CGFloat = -1
    var lastJumpNonce = 0
    var pendingJump: PendingJump?
    private var lastReportedReturnButton = false
    private var hasAppliedInitialSnapshot = false
    private var hasCompletedInitialLoad = false
    private var hasMeasuredComposerInset = false
    var isTornDown = false
    var isApplyingSnapshot = false {
        didSet {
            if oldValue, !isApplyingSnapshot { schedulePassiveRowFlushIfNeeded() }
        }
    }
    var passiveFlush = PassiveRowFlushState()
    var snapshotGeneration = 0
    var pendingConfig: ChatTranscriptCollectionView?
    var scheduledConfig: ChatTranscriptCollectionView?
    var scheduledApplyTask: Task<Void, Never>?
    var nextPendingConfig: ChatTranscriptCollectionView? { scheduledConfig ?? pendingConfig }
    var reduceMotion = false
    var footerSpacerHeight: CGFloat = 0
    var spacerAnchor: (rowID: String, bottomY: CGFloat)?
    var hasActiveRunOrSend = false
    var queuedSendIntent: QueuedSendIntent?
    var lastConsumedSendAttemptID: UUID?
    var sendDispatchTask: Task<Void, Never>?
    var activeEntranceAnimator: UIViewPropertyAnimator?
    weak var activeEntranceCell: UICollectionViewCell?
    var prependAnchor: PrependAnchor?
    var activeCorrectionPasses = 0
    private var refreshTask: Task<Void, Never>?
    var recoveryTask: Task<Void, Never>?
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?
    var onSelectText: ((String) -> Void)?
    var onLoadEarlier: (() -> Void)?
    private var onRefresh: (@Sendable () async -> Void)?
    var onConsumeLocalSendIntent: ((UUID) -> Void)?
    private var onReturnButtonVisibilityChange: ((Bool) -> Void)?

    init(uiState: ChatTranscriptUIState) {
        self.uiState = uiState
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let listView = TranscriptCollectionView(frame: view.bounds, collectionViewLayout: makeLayout())
        listView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        listView.backgroundColor = .clear
        listView.keyboardDismissMode = .interactive
        listView.alwaysBounceVertical = true
        listView.selfSizingInvalidation = .enabledIncludingConstraints
        listView.delegate = self
        listView.topEdgeEffect.style = .soft
        listView.bottomEdgeEffect.style = .soft
        listView.onLayoutSubviews = { [weak self] in self?.handleCollectionLayout() }
        refreshControl.addTarget(self, action: #selector(handleRefresh), for: .valueChanged)
        listView.refreshControl = refreshControl
        view.addSubview(listView)
        collectionView = listView
        setContentScrollView(listView, for: .top)
        setContentScrollView(listView, for: .bottom)
        configureDataSource(for: listView)
        if let pending = pendingConfig {
            pendingConfig = nil
            if scheduledConfig == nil { apply(pending) }
        }
    }

    func scheduleApply(_ config: ChatTranscriptCollectionView) {
        guard !isTornDown else { return }
        registerScrollIntents(from: config)
        scheduledConfig = config
        guard scheduledApplyTask == nil else { return }
        scheduledApplyTask = Task { @MainActor [weak self] in
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            self.scheduledApplyTask = nil
            guard let next = self.scheduledConfig else { return }
            self.scheduledConfig = nil
            self.apply(next)
        }
    }

    func apply(_ config: ChatTranscriptCollectionView) {
        guard !isTornDown else { return }
        scheduledApplyTask?.cancel()
        scheduledApplyTask = nil
        scheduledConfig = nil
        registerScrollIntents(from: config)
        guard isViewLoaded, dataSource != nil, !isApplyingSnapshot else {
            pendingConfig = config
            return
        }
        pendingConfig = nil
        (loadImage, onOpenImage, onSelectText) = (config.loadImage, config.onOpenImage, config.onSelectText)
        (onLoadEarlier, onRefresh) = (config.onLoadEarlier, config.onRefresh)
        (onConsumeLocalSendIntent, onReturnButtonVisibilityChange) = (
            config.onConsumeLocalSendIntent, config.onReturnButtonVisibilityChange
        )
        hasCompletedInitialLoad = config.chat.hasCompletedInitialLoad
        hasMeasuredComposerInset = config.hasMeasuredComposerInset
        hasActiveRunOrSend = config.chat.run != nil || config.chat.sending
        reduceMotion = config.reduceMotion
        let itemIDs = uiState.syncTimeline(
            scopeKey: config.scopeKey, chat: config.chat, isConnected: config.isConnected)
        applyStructuralUpdate(config: config, itemIDs: itemIDs)
    }

    private func applyStructuralUpdate(config: ChatTranscriptCollectionView, itemIDs: [String]) {
        applyComposerInset(config.composerInset)
        let scopeChanged = resetIfScopeChanged(config.scopeKey)
        let hasOlderPage = config.chat.olderPage != nil
        let isLoading = config.chat.loading
        let historyError = config.chat.historyError
        let showsEmptyLoading = isLoading && (!config.chat.hasCompletedInitialLoad || historyError != nil)
        let emptyStateChanged =
            itemIDs.isEmpty
            && (lastShowsEmptyLoading != showsEmptyLoading || lastHistoryError != historyError)
        let loadEarlierChanged = hasOlderPage && lastHasOlderPage && lastIsLoading != isLoading
        let structureChanged =
            !hasAppliedInitialSnapshot || scopeChanged
            || lastItemIDs != itemIDs || lastHasOlderPage != hasOlderPage
        let needsSnapshot = structureChanged || emptyStateChanged || loadEarlierChanged

        let previousIDs = lastItemIDs
        let previousHasOlderPage = lastHasOlderPage
        if !scopeChanged { handleAnchorRowRemovalIfNeeded(nextItemIDs: itemIDs) }
        lastItemIDs = itemIDs
        lastHasOlderPage = hasOlderPage
        lastIsLoading = isLoading
        lastShowsEmptyLoading = showsEmptyLoading
        lastHistoryError = historyError

        if needsSnapshot {
            hasAppliedInitialSnapshot = true
            if structureChanged {
                snapshotGeneration += 1
                if !scopeChanged {
                    capturePrependAnchorIfNeeded(
                        previousIDs: previousIDs, nextIDs: itemIDs,
                        previousHasOlderPage: previousHasOlderPage, nextHasOlderPage: hasOlderPage
                    )
                }
            }
            applySnapshot(
                scopeKey: config.scopeKey, itemIDs: itemIDs, hasOlderPage: hasOlderPage,
                reconfigureLoadEarlier: loadEarlierChanged, reconfigureEmptyState: emptyStateChanged
            )
            return
        }
        finishApplyAfterSnapshot()
    }

    func onSnapshotApplied() {
        guard !isTornDown else { return }
        let nextConfig = nextPendingConfig
        if nextConfig == nil || nextConfig?.scopeKey == lastScopeKey {
            reapplyPrependAnchorIfNeeded()
        }
        if let next = nextConfig {
            pendingConfig = nil
            apply(next)
            return
        }
        finishApplyAfterSnapshot()
    }

    func teardown() {
        isTornDown = true
        passiveFlush.reset()
        for task in [refreshTask, recoveryTask, sendDispatchTask, scheduledApplyTask] { task?.cancel() }
        (refreshTask, recoveryTask, sendDispatchTask, scheduledApplyTask) = (nil, nil, nil, nil)
        (pendingConfig, scheduledConfig, pendingJump, queuedSendIntent) = (nil, nil, nil, nil)
        spacerAnchor = nil
        cancelActiveEntranceAnimation()
        prependAnchor = nil
        activeCorrectionPasses = 0
        scrollState.cancelOperation()
        collectionView?.onLayoutSubviews = nil
        (loadImage, onOpenImage, onSelectText, onLoadEarlier) = (nil, nil, nil, nil)
        (onRefresh, onConsumeLocalSendIntent, onReturnButtonVisibilityChange) = (nil, nil, nil)
    }

    private func finishApplyAfterSnapshot() {
        processQueuedSendIntentIfReady()
        if activeCorrectionPasses > 0, case .localSend(let attemptID, let rowID) = scrollState.operation {
            scheduleBoundedSendAlignment(attemptID: attemptID, anchorRowID: rowID)
        }
        attemptInitialOpenIfReady()
        if let jump = pendingJump {
            pendingJump = nil
            let canJump =
                jump.scopeKey == lastScopeKey && !scrollState.isUserDragging
                && jump.interactionGeneration == scrollState.userInteractionGeneration
            if canJump { performJumpToBottom() }
        }
        clearSettledSpacerIfSafe()
        schedulePassiveRowFlushIfNeeded()
        updateReturnButtonVisibility()
    }

    private func applyComposerInset(_ inset: CGFloat) {
        let rounded = (inset * 2).rounded() / 2
        guard abs(rounded - lastComposerInset) >= 0.5 else { return }
        lastComposerInset = rounded
        additionalSafeAreaInsets.bottom = rounded
    }

    private func resetIfScopeChanged(_ scopeKey: String) -> Bool {
        guard lastScopeKey != scopeKey else { return false }
        lastScopeKey = scopeKey
        lastItemIDs = []
        prependAnchor = nil
        passiveFlush.reset()
        footerSpacerHeight = 0
        spacerAnchor = nil
        sendDispatchTask?.cancel()
        sendDispatchTask = nil
        if pendingJump?.scopeKey != scopeKey { pendingJump = nil }
        if queuedSendIntent?.scopeKey != scopeKey { cancelQueuedSendIntent() }
        cancelActiveEntranceAnimation()
        activeCorrectionPasses = 0
        recoveryTask?.cancel()
        recoveryTask = nil
        scrollState.resetForSession()
        reportReturnButton(false)
        return true
    }

    private func handleCollectionLayout() {
        guard !isTornDown, !isApplyingSnapshot, nextPendingConfig == nil else { return }
        reapplyPrependAnchorIfNeeded()
        if queuedSendIntent != nil { scheduleQueuedSendProcessing() }
        reapplyActiveOperationIfNeeded()
        attemptInitialOpenIfReady()
        updateReturnButtonVisibility()
    }

    func scheduleQueuedSendProcessing() {
        guard queuedSendIntent != nil, sendDispatchTask == nil else { return }
        sendDispatchTask = Task { @MainActor [weak self] in
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            self.sendDispatchTask = nil
            self.processQueuedSendIntentIfReady()
        }
    }

    private func attemptInitialOpenIfReady() {
        guard hasCompletedInitialLoad, hasMeasuredComposerInset, !isApplyingSnapshot,
            nextPendingConfig == nil, !lastItemIDs.isEmpty, let listView = collectionView
        else { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut, let generation = scrollState.beginInitialOpen() else { return }
        prependAnchor = nil
        let targetOffset = viewport.targetOffsetForRealBottom
        if abs(listView.contentOffset.y - targetOffset) > 0.5 {
            listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: targetOffset), animated: false)
        }
        activeCorrectionPasses = 3
        scheduleBoundedBottomCorrection(operation: .initialOpen(generation: generation))
    }

    private func reapplyActiveOperationIfNeeded() {
        guard activeCorrectionPasses > 0, let listView = collectionView, !scrollState.isUserDragging else { return }
        switch scrollState.operation {
        case .initialOpen, .jumpToBottom:
            let viewport = currentViewport(listView)
            if abs(listView.contentOffset.y - viewport.targetOffsetForRealBottom) > 1 {
                listView.setContentOffset(
                    CGPoint(x: listView.contentOffset.x, y: viewport.targetOffsetForRealBottom), animated: false
                )
            }
            activeCorrectionPasses -= 1
        case .localSend:
            break
        case .idle:
            activeCorrectionPasses = 0
        }
    }

    func scheduleBoundedBottomCorrection(operation: TranscriptScrollOperation) {
        let scope = lastScopeKey
        let interactionGen = scrollState.userInteractionGeneration
        recoveryTask?.cancel()
        recoveryTask = Task { @MainActor [weak self] in
            for _ in 0..<2 {
                await Task.yield()
                guard let self, !self.isTornDown, !Task.isCancelled,
                    self.lastScopeKey == scope,
                    self.scrollState.operation == operation,
                    self.scrollState.userInteractionGeneration == interactionGen,
                    let listView = self.collectionView, !self.lastItemIDs.isEmpty
                else { return }
                listView.layoutIfNeeded()
                self.ensureLastRowAligned(in: listView)
            }
            guard let self, !self.isTornDown, !Task.isCancelled,
                self.lastScopeKey == scope,
                self.scrollState.operation == operation,
                self.scrollState.userInteractionGeneration == interactionGen
            else { return }
            self.activeCorrectionPasses = 0
            if case .initialOpen(let gen) = operation { self.scrollState.completeInitialOpen(generation: gen) }
            if case .jumpToBottom(let gen) = operation { self.scrollState.completeJumpToBottom(generation: gen) }
            self.updateReturnButtonVisibility()
        }
    }

    @objc private func handleRefresh() { triggerRefresh() }

    func triggerRefresh() {
        guard refreshTask == nil, let onRefresh else {
            refreshControl.endRefreshing()
            return
        }
        refreshTask = Task { @MainActor [weak self] in
            await onRefresh()
            self?.refreshControl.endRefreshing()
            self?.refreshTask = nil
        }
    }

    func updateReturnButtonVisibility() {
        guard let listView = collectionView else { return }
        scrollState.updateVisibility(viewport: currentViewport(listView), hasMessages: !lastItemIDs.isEmpty)
        reportReturnButton(scrollState.showReturnButton)
    }

    func reportReturnButton(_ visible: Bool) {
        guard visible != lastReportedReturnButton else { return }
        lastReportedReturnButton = visible
        Task { @MainActor [weak self] in
            guard let self, !self.isTornDown, self.lastReportedReturnButton == visible else { return }
            self.onReturnButtonVisibilityChange?(visible)
        }
    }
}
