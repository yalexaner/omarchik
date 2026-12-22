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
    let onLoadEarlier: () -> Void
    let onRefresh: @Sendable () async -> Void
    let onConsumeLocalSendIntent: (UUID) -> Void
    let onReturnButtonVisibilityChange: (Bool) -> Void

    func makeUIViewController(context: Context) -> ChatTranscriptViewController {
        ChatTranscriptViewController(uiState: uiState)
    }

    func updateUIViewController(_ controller: ChatTranscriptViewController, context: Context) {
        controller.apply(self)
    }

    static func dismantleUIViewController(_ controller: ChatTranscriptViewController, coordinator: ()) {
        controller.teardown()
    }
}

@MainActor
final class ChatTranscriptViewController: UIViewController, UICollectionViewDelegate {
    enum Section: Hashable, Sendable { case main }

    enum CellID: Hashable, Sendable {
        case loadEarlier(scope: String)
        case emptyState(scope: String)
        case row(scope: String, id: String)
    }

    let uiState: ChatTranscriptUIState
    var collectionView: TranscriptCollectionView?
    var dataSource: UICollectionViewDiffableDataSource<Section, CellID>?
    private let refreshControl = UIRefreshControl()

    var scrollState = TranscriptScrollState()
    var lastScopeKey = ""
    var lastItemIDs: [String] = []
    private var lastHasOlderPage = false
    var lastIsLoading = false
    var lastHistoryError: String?
    private var lastComposerInset: CGFloat = -1
    private var lastJumpNonce = 0
    var pendingJump: PendingJump?
    private var lastReportedReturnButton = false
    private var hasAppliedInitialSnapshot = false
    private var hasCompletedInitialLoad = false
    private var hasMeasuredComposerInset = false
    var isTornDown = false
    var isApplyingSnapshot = false
    var snapshotGeneration = 0
    var pendingConfig: ChatTranscriptCollectionView?
    var reduceMotion = false
    var footerSpacerHeight: CGFloat = 0
    var isUpdatingFooterLayout = false
    var preservedReadingOffsetY: CGFloat?
    var queuedSendIntent: QueuedSendIntent?
    var lastConsumedSendAttemptID: UUID?
    var heldSendAnchor: HeldSendAnchor?
    var activeEntranceAnimator: UIViewPropertyAnimator?
    weak var activeEntranceCell: UICollectionViewCell?
    var prependAnchor: PrependAnchor?
    var activeCorrectionPasses = 0
    private var refreshTask: Task<Void, Never>?
    var recoveryTask: Task<Void, Never>?
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?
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
            apply(pending)
        }
    }

    func apply(_ config: ChatTranscriptCollectionView) {
        guard !isTornDown else { return }
        if config.jumpToBottomNonce != lastJumpNonce {
            lastJumpNonce = config.jumpToBottomNonce
            cancelQueuedSendIntent()
            pendingJump = PendingJump(
                nonce: config.jumpToBottomNonce, scopeKey: config.scopeKey,
                interactionGeneration: scrollState.userInteractionGeneration
            )
        }
        recordIncomingSendIntent(config.pendingLocalSendIntent, scopeKey: config.scopeKey)
        guard isViewLoaded, dataSource != nil, !isApplyingSnapshot else {
            pendingConfig = config
            return
        }
        loadImage = config.loadImage
        onOpenImage = config.onOpenImage
        onLoadEarlier = config.onLoadEarlier
        onRefresh = config.onRefresh
        onConsumeLocalSendIntent = config.onConsumeLocalSendIntent
        onReturnButtonVisibilityChange = config.onReturnButtonVisibilityChange
        hasCompletedInitialLoad = config.chat.hasCompletedInitialLoad
        hasMeasuredComposerInset = config.hasMeasuredComposerInset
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
        let emptyStateChanged = itemIDs.isEmpty && (lastIsLoading != isLoading || lastHistoryError != historyError)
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
        reapplyPrependAnchorIfNeeded()
        if let pending = pendingConfig {
            pendingConfig = nil
            apply(pending)
            return
        }
        finishApplyAfterSnapshot()
    }

    func teardown() {
        isTornDown = true
        refreshTask?.cancel()
        recoveryTask?.cancel()
        refreshTask = nil
        recoveryTask = nil
        pendingConfig = nil
        pendingJump = nil
        queuedSendIntent = nil
        heldSendAnchor = nil
        preservedReadingOffsetY = nil
        cancelActiveEntranceAnimation()
        prependAnchor = nil
        activeCorrectionPasses = 0
        scrollState.cancelOperation()
        collectionView?.onLayoutSubviews = nil
        loadImage = nil
        onOpenImage = nil
        onLoadEarlier = nil
        onRefresh = nil
        onConsumeLocalSendIntent = nil
        onReturnButtonVisibilityChange = nil
    }

    private func finishApplyAfterSnapshot() {
        processQueuedSendIntentIfReady()
        if activeCorrectionPasses > 0, case .localSend(let attemptID, let rowID) = scrollState.operation {
            scheduleBoundedSendAlignment(attemptID: attemptID, anchorRowID: rowID)
        }
        attemptInitialOpenIfReady()
        if let jump = pendingJump {
            pendingJump = nil
            if jump.scopeKey == lastScopeKey, jump.interactionGeneration == scrollState.userInteractionGeneration {
                performJumpToBottom()
            }
        }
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
        heldSendAnchor = nil
        preservedReadingOffsetY = nil
        if let listView = collectionView { setFooterSpacerHeight(0, in: listView) }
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
        guard !isTornDown, !isUpdatingFooterLayout, !isApplyingSnapshot, pendingConfig == nil,
            let listView = collectionView
        else { return }
        reapplyPrependAnchorIfNeeded()
        reconcileFooterSpacerOnLayout(in: listView)
        processQueuedSendIntentIfReady()
        reapplyActiveOperationIfNeeded()
        attemptInitialOpenIfReady()
        updateReturnButtonVisibility()
    }

    private func attemptInitialOpenIfReady() {
        guard hasCompletedInitialLoad, hasMeasuredComposerInset, !isApplyingSnapshot,
            pendingConfig == nil, !lastItemIDs.isEmpty, let listView = collectionView
        else { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut, let generation = scrollState.beginInitialOpen() else { return }
        prependAnchor = nil
        listView.setContentOffset(
            CGPoint(x: listView.contentOffset.x, y: viewport.targetOffsetForRealBottom), animated: false
        )
        activeCorrectionPasses = 3
        scheduleBoundedBottomCorrection(operation: .initialOpen(generation: generation))
    }

    private func reapplyActiveOperationIfNeeded() {
        guard activeCorrectionPasses > 0, let listView = collectionView, !scrollState.isUserDragging else { return }
        switch scrollState.operation {
        case .initialOpen, .jumpToBottom:
            ensureLastRowAligned(in: listView)
            activeCorrectionPasses -= 1
            if activeCorrectionPasses == 0 {
                if case .initialOpen(let gen) = scrollState.operation {
                    scrollState.completeInitialOpen(generation: gen)
                    recordPreservedReadingOffset(in: listView)
                }
                if case .jumpToBottom(let gen) = scrollState.operation {
                    scrollState.completeJumpToBottom(generation: gen)
                    recordPreservedReadingOffset(in: listView)
                }
            }
        case .localSend(let attemptID, _):
            alignActiveLocalSendIfNeeded(in: listView)
            activeCorrectionPasses -= 1
            if activeCorrectionPasses == 0 {
                scrollState.completeLocalSend(attemptID: attemptID)
                recordPreservedReadingOffset(in: listView)
            }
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
            if let listView = self.collectionView { self.recordPreservedReadingOffset(in: listView) }
            self.updateReturnButtonVisibility()
        }
    }

    private func performJumpToBottom() {
        guard let listView = collectionView, !lastItemIDs.isEmpty else { return }
        prependAnchor = nil
        heldSendAnchor = nil
        preservedReadingOffsetY = nil
        setFooterSpacerHeight(0, in: listView)
        let generation = scrollState.beginJumpToBottom()
        reportReturnButton(false)
        let viewport = currentViewport(listView)
        listView.setContentOffset(
            CGPoint(x: listView.contentOffset.x, y: viewport.targetOffsetForRealBottom), animated: !reduceMotion
        )
        if reduceMotion {
            activeCorrectionPasses = 2
            scheduleBoundedBottomCorrection(operation: .jumpToBottom(generation: generation))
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

    private func reportReturnButton(_ visible: Bool) {
        guard visible != lastReportedReturnButton else { return }
        lastReportedReturnButton = visible
        Task { @MainActor [weak self] in
            guard let self, !self.isTornDown, self.lastReportedReturnButton == visible else { return }
            self.onReturnButtonVisibilityChange?(visible)
        }
    }
}
