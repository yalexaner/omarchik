import SwiftUI
import UIKit

@MainActor
struct ChatTranscriptCollectionView: UIViewControllerRepresentable {
    let scopeKey: String
    let chat: Chat
    let isConnected: Bool
    let hasMeasuredComposerInset: Bool
    let composerInset: CGFloat
    let pendingLocalSendIntent: LocalSendIntent?
    let reduceMotion: Bool
    let uiState: ChatTranscriptUIState
    let loadImage: ChatImageFetch
    let onOpenImage: (PresentedChatImage) -> Void
    var onSelectText: (String) -> Void = { _ in }
    let onLoadEarlier: () -> Void
    let onRefresh: @Sendable () async -> Void
    let onConsumeLocalSendIntent: (UUID) -> Void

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
    let returnButton = TranscriptReturnButton(type: .system)
    var dataSource: UICollectionViewDiffableDataSource<Section, CellID>?
    private let refreshControl = UIRefreshControl()

    var scrollState = TranscriptScrollState()
    var lastScopeKey = ""
    var lastItemIDs: [String] = []
    private var lastHasOlderPage = false
    var lastIsLoading = false
    var lastShowsEmptyLoading = false
    var lastHistoryError: String?
    var lastComposerInset: CGFloat = -1
    var pendingJump: PendingJump?
    private var hasAppliedInitialSnapshot = false
    private var hasCompletedInitialLoad = false
    var hasMeasuredComposerInset = false
    var isTornDown = false
    var isApplyingSnapshot = false {
        didSet {
            if oldValue, !isApplyingSnapshot { schedulePassiveRowFlushIfNeeded() }
        }
    }
    var passiveFlush = PassiveRowFlushState()
    var keyboardState = TranscriptKeyboardState()
    var keyboardNotificationCenter: NotificationCenter = .default
    var keyboardObserverTokens: [any NSObjectProtocol] = []
    var snapshotGeneration = 0
    var pendingConfig: ChatTranscriptCollectionView?
    var scheduledConfig: ChatTranscriptCollectionView?
    var scheduledApplyTask: Task<Void, Never>?
    var nextPendingConfig: ChatTranscriptCollectionView? { scheduledConfig ?? pendingConfig }
    var reduceMotion = false
    var bottomReserveInset: CGFloat = 0
    var sendAnchor: SendAnchor?
    var isApplyingComposerInset = false
    var programmaticScrollDepth = 0
    var lastObservedOffsetY: CGFloat?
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
        listView.allowsSelection = false
        listView.automaticallyAdjustsScrollIndicatorInsets = false
        listView.selfSizingInvalidation = .enabled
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
        configureReturnButton()
        syncScrollIndicatorInsets(in: listView)
        startKeyboardObservation()
        if let pending = pendingConfig {
            pendingConfig = nil
            if scheduledConfig == nil { apply(pending) }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateWindowKeyboardTracking()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateWindowKeyboardTracking()
        guard let listView = collectionView else { return }
        syncScrollIndicatorInsets(in: listView)
        reconcileBottomReserveIfNeeded(in: listView, alignUntouchedAnchor: true)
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
        onConsumeLocalSendIntent = config.onConsumeLocalSendIntent
        hasCompletedInitialLoad = config.chat.hasCompletedInitialLoad
        hasMeasuredComposerInset = config.hasMeasuredComposerInset
        reduceMotion = config.reduceMotion
        let itemIDs = uiState.syncTimeline(
            scopeKey: config.scopeKey, chat: config.chat, isConnected: config.isConnected)
        if config.scopeKey == lastScopeKey {
            refreshVisibleUserCells()
        }
        applyStructuralUpdate(config: config, itemIDs: itemIDs)
    }

    private func applyStructuralUpdate(config: ChatTranscriptCollectionView, itemIDs: [String]) {
        let scopeChanged = resetIfScopeChanged(config.scopeKey)
        if !scopeChanged { handleAnchorRowRemovalIfNeeded(nextItemIDs: itemIDs) }
        applyComposerInset(config.composerInset)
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
        saveViewportForReentry()
        isTornDown = true
        stopKeyboardObservation()
        passiveFlush.reset()
        for task in [refreshTask, recoveryTask, sendDispatchTask, scheduledApplyTask] {
            task?.cancel()
        }
        (refreshTask, recoveryTask, sendDispatchTask, scheduledApplyTask) = (nil, nil, nil, nil)
        (pendingConfig, scheduledConfig, pendingJump, queuedSendIntent) = (nil, nil, nil, nil)
        clearSendAnchorTracking()
        cancelActiveEntranceAnimation()
        detachHostedRowControllers()
        setReturnButtonVisible(false, animated: false)
        prependAnchor = nil
        activeCorrectionPasses = 0
        scrollState.cancelOperation()
        collectionView?.onLayoutSubviews = nil
        (loadImage, onOpenImage, onSelectText, onLoadEarlier) = (nil, nil, nil, nil)
        (onRefresh, onConsumeLocalSendIntent) = (nil, nil)
    }

    private func finishApplyAfterSnapshot() {
        processQueuedSendIntentIfReady()
        if activeCorrectionPasses > 0, case .localSend(let attemptID, let rowID) = scrollState.operation {
            scheduleBoundedSendAlignment(attemptID: attemptID, anchorRowID: rowID)
        }
        attemptInitialOpenIfReady()
        drainPendingJumpIfReady()
        if let listView = collectionView {
            if lastObservedOffsetY == nil { lastObservedOffsetY = listView.contentOffset.y }
            reconcileBottomReserveIfNeeded(in: listView, alignUntouchedAnchor: true)
            clampOffsetToLegalMaximumIfNeeded(in: listView)
            followBottomIfNeeded(in: listView)
        }
        schedulePassiveRowFlushIfNeeded()
        updateReturnButtonVisibility()
    }

    private func resetIfScopeChanged(_ scopeKey: String) -> Bool {
        guard lastScopeKey != scopeKey else { return false }
        lastScopeKey = scopeKey
        lastItemIDs = []
        prependAnchor = nil
        passiveFlush.reset()
        clearSendAnchorTracking()
        sendDispatchTask?.cancel()
        sendDispatchTask = nil
        if pendingJump?.scopeKey != scopeKey { pendingJump = nil }
        if queuedSendIntent?.scopeKey != scopeKey { cancelQueuedSendIntent() }
        cancelActiveEntranceAnimation()
        activeCorrectionPasses = 0
        recoveryTask?.cancel()
        recoveryTask = nil
        scrollState.resetForSession()
        lastObservedOffsetY = nil
        setReturnButtonVisible(false, animated: false)
        return true
    }

    private func handleCollectionLayout() {
        guard !isTornDown, let listView = collectionView else { return }
        syncScrollIndicatorInsets(in: listView)
        observeViewportGeometryChangeIfNeeded(in: listView)
        guard !isApplyingSnapshot, nextPendingConfig == nil else { return }
        reapplyPrependAnchorIfNeeded()
        if queuedSendIntent != nil { scheduleQueuedSendProcessing() }
        reapplyActiveOperationIfNeeded()
        attemptInitialOpenIfReady()
        followBottomIfNeeded(in: listView)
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
            nextPendingConfig == nil, pendingJump == nil, !lastItemIDs.isEmpty, let listView = collectionView
        else { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        if restoreSavedViewportIfNeeded(in: listView) { return }
        guard let generation = scrollState.beginInitialOpen() else { return }
        prependAnchor = nil
        let targetOffset = viewport.targetOffsetForRealBottom
        if abs(listView.contentOffset.y - targetOffset) > 0.5 {
            setProgrammaticOffsetY(targetOffset, in: listView)
        }
        lastObservedOffsetY = listView.contentOffset.y
        activeCorrectionPasses = 3
        scheduleBoundedBottomCorrection(operation: .initialOpen(generation: generation))
    }

    private func reapplyActiveOperationIfNeeded() {
        guard activeCorrectionPasses > 0, let listView = collectionView, !scrollState.isUserDragging else { return }
        switch scrollState.operation {
        case .initialOpen, .jumpToBottom:
            let viewport = currentViewport(listView)
            if abs(listView.contentOffset.y - viewport.targetOffsetForRealBottom) > 1 {
                setProgrammaticOffsetY(viewport.targetOffsetForRealBottom, in: listView)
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
}
