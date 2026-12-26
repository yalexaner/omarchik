import CoreGraphics
import UIKit

struct TranscriptSpacerAnchor: Equatable, Sendable {
    let rowID: String
    let sendGeneration: Int
}

struct TranscriptKeyboardState: Equatable, Sendable {
    var currentOverlap: CGFloat = 0
    var targetOverlap: CGFloat = 0
    var layoutBottomGap: CGFloat = 0
    var temporaryBottomReserveInset: CGFloat = 0
    var isTransitioning = false
    var hasKnownWindow = false
    var restingBoundsHeight: CGFloat?
    var lastObservedBoundsSize: CGSize = .zero
    var lastObservedAdjustedInset: UIEdgeInsets = .zero
    var injectedFullRestingViewport = false
    var restingComposerInset: CGFloat?
    var observedMinComposerInset: CGFloat?

    var isLayoutShortened: Bool { layoutBottomGap > 0.5 }
    var isVisibleOrTransitioning: Bool {
        currentOverlap > 0.5 || targetOverlap > 0.5 || isTransitioning || isLayoutShortened
    }

    var canRetireSpacer: Bool {
        (hasKnownWindow || injectedFullRestingViewport) && !isVisibleOrTransitioning
    }

    func restingBoundsHeightForReservation(currentBoundsHeight: CGFloat, windowHeight: CGFloat) -> CGFloat {
        max(currentBoundsHeight, restingBoundsHeight ?? windowHeight)
    }

    @MainActor
    static func windowOverlap(for screenFrame: CGRect, in window: UIWindow) -> CGFloat {
        guard !screenFrame.isNull, !screenFrame.isEmpty else { return 0 }
        let endInWindow = window.convert(screenFrame, from: window.screen.coordinateSpace)
        let intersection = window.bounds.intersection(endInWindow)
        guard !intersection.isNull, !intersection.isEmpty, intersection.width > 0 else { return 0 }
        return max(0, window.bounds.maxY - intersection.minY)
    }
}

extension ChatTranscriptViewController {
    func startKeyboardObservation() {
        stopKeyboardObservation()
        let center = keyboardNotificationCenter
        let willChange = center.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: nil
        ) { [weak self] notification in
            let begin = notification.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? CGRect
            let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            MainActor.assumeIsolated { self?.handleKeyboardWillChangeFrame(beginFrame: begin, endFrame: end) }
        }
        let didChange = center.addObserver(
            forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: nil
        ) { [weak self] notification in
            let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            MainActor.assumeIsolated { self?.handleKeyboardDidChangeFrame(endFrame: end) }
        }
        keyboardObserverTokens = [willChange, didChange]
    }

    func stopKeyboardObservation() {
        let center = keyboardNotificationCenter
        for token in keyboardObserverTokens { center.removeObserver(token) }
        keyboardObserverTokens = []
    }

    func windowLayoutBottomGap() -> CGFloat {
        guard let window = view.window, view.bounds.height > 1 else { return 0 }
        let viewBottomInWindow = view.convert(CGPoint(x: 0, y: view.bounds.maxY), to: window).y
        return max(0, window.bounds.maxY - viewBottomInWindow)
    }

    func updateWindowKeyboardTracking() {
        keyboardState.hasKnownWindow = view.window != nil
        guard let window = view.window, let listView = collectionView, listView.bounds.height > 1 else {
            keyboardState.layoutBottomGap = 0
            return
        }
        let gap = windowLayoutBottomGap()
        keyboardState.layoutBottomGap = gap
        if gap > 0.5 {
            let estimated = min(window.bounds.height, listView.bounds.height + gap)
            keyboardState.restingBoundsHeight = max(keyboardState.restingBoundsHeight ?? 0, estimated)
        } else if !keyboardState.isVisibleOrTransitioning {
            keyboardState.restingBoundsHeight = listView.bounds.height
        }
    }

    func setTemporaryBottomReserveInset(_ amount: CGFloat, in listView: UICollectionView?) {
        let rounded = max(0, (amount * 2).rounded() / 2)
        let changed =
            abs(rounded - keyboardState.temporaryBottomReserveInset) >= 0.5
            || (listView.map { abs($0.contentInset.bottom - rounded) >= 0.5 } ?? false)
        guard changed else { return }
        keyboardState.temporaryBottomReserveInset = rounded
        if let listView, abs(listView.contentInset.bottom - rounded) >= 0.5 {
            listView.contentInset.bottom = rounded
            if rounded == 0 { listView.layoutIfNeeded() }
        }
    }

    func applyComposerInset(_ inset: CGFloat, restingInset: CGFloat?) {
        let rounded = (inset * 2).rounded() / 2
        updateRestingComposerInset(restingInset, currentComposerInset: rounded)
        guard abs(rounded - lastComposerInset) >= 0.5 else { return }
        lastComposerInset = rounded
        additionalSafeAreaInsets.bottom = rounded
    }

    func updateRestingComposerInset(_ explicitResting: CGFloat?, currentComposerInset: CGFloat) {
        if let explicitResting, explicitResting > 0 {
            keyboardState.restingComposerInset = (explicitResting * 2).rounded() / 2
        }
        guard hasMeasuredComposerInset, currentComposerInset > 0 else { return }
        keyboardState.observedMinComposerInset =
            keyboardState.observedMinComposerInset.map { min($0, currentComposerInset) } ?? currentComposerInset
    }

    var effectiveRestingComposerInset: CGFloat? {
        keyboardState.restingComposerInset ?? keyboardState.observedMinComposerInset
    }

    var isComposerAtRestingHeight: Bool {
        guard lastComposerInset >= 0, let resting = effectiveRestingComposerInset else { return false }
        return lastComposerInset <= resting + 1.0
    }

    func handleKeyboardWillChangeFrame(beginFrame: CGRect?, endFrame: CGRect?) {
        guard !isTornDown, let window = view.window, let endFrame else { return }
        keyboardState.hasKnownWindow = true
        let beginOverlap = beginFrame.map { TranscriptKeyboardState.windowOverlap(for: $0, in: window) } ?? 0
        let endOverlap = TranscriptKeyboardState.windowOverlap(for: endFrame, in: window)
        let previousOverlap = max(keyboardState.currentOverlap, beginOverlap)
        let currentHeight = collectionView?.bounds.height ?? view.bounds.height
        updateRestingHeightBeforeKeyboardChange(
            currentHeight: currentHeight, windowHeight: window.bounds.height,
            previousOverlap: previousOverlap, endOverlap: endOverlap
        )
        (keyboardState.currentOverlap, keyboardState.targetOverlap, keyboardState.isTransitioning) =
            (previousOverlap, endOverlap, true)
        if endOverlap < previousOverlap - 0.5 {
            preReserveRestingSpacerIfNeeded()
        } else if spacerAnchor != nil {
            scheduleSpacerAnchorReconcile()
        }
    }

    func handleKeyboardDidChangeFrame(endFrame: CGRect?) {
        guard !isTornDown, let window = view.window, let endFrame else { return }
        let endOverlap = TranscriptKeyboardState.windowOverlap(for: endFrame, in: window)
        let gap = windowLayoutBottomGap()
        keyboardState.hasKnownWindow = true
        (keyboardState.currentOverlap, keyboardState.targetOverlap) = (endOverlap, endOverlap)
        (keyboardState.layoutBottomGap, keyboardState.isTransitioning) = (gap, false)
        if let height = collectionView?.bounds.height, height > 1 {
            if endOverlap <= 0.5, gap <= 0.5 {
                keyboardState.restingBoundsHeight = height
            } else if gap > 0.5 {
                let estimated = min(window.bounds.height, height + gap)
                keyboardState.restingBoundsHeight = max(keyboardState.restingBoundsHeight ?? 0, estimated)
            }
        }
        if spacerAnchor != nil { reconcileSpacerAnchorIfNeeded() } else { clearSettledSpacerIfSafe() }
    }

    private func updateRestingHeightBeforeKeyboardChange(
        currentHeight: CGFloat, windowHeight: CGFloat, previousOverlap: CGFloat, endOverlap: CGFloat
    ) {
        guard currentHeight > 1 else { return }
        if previousOverlap <= 0.5 {
            keyboardState.restingBoundsHeight = max(keyboardState.restingBoundsHeight ?? 0, currentHeight)
        }
        if endOverlap > 0.5 {
            let estimatedResting = min(windowHeight, currentHeight + endOverlap)
            keyboardState.restingBoundsHeight = max(keyboardState.restingBoundsHeight ?? 0, estimatedResting)
        }
    }

    func preflightComposerShrinkSpacerIfNeeded(
        config: ChatTranscriptCollectionView, scopeChanged: Bool
    ) -> Bool {
        let rounded = (config.composerInset * 2).rounded() / 2
        guard let listView = collectionView, !scopeChanged, queuedSendIntent == nil, let anchor = spacerAnchor,
            lastComposerInset >= 0, rounded < lastComposerInset - 0.5
        else { return false }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return false }
        let targetBottom = max(0, viewport.bottomInset - (lastComposerInset - rounded))
        let measured = measuredSendTarget(
            rowID: anchor.rowID, in: listView,
            boundsHeightOverride: spacerReconcileBoundsHeight(for: viewport), bottomInsetOverride: targetBottom
        )
        guard let measured, measured.spacerHeight > footerSpacerHeight + 0.5 else { return false }
        scheduledConfig = config
        applySpacerSnapshot(height: measured.spacerHeight)
        return true
    }

    func preReserveRestingSpacerIfNeeded() {
        guard !isTornDown, queuedSendIntent == nil, let anchor = spacerAnchor,
            let listView = collectionView, let window = view.window
        else { return }
        if case .jumpToBottom = scrollState.operation { return }
        if case .initialOpen = scrollState.operation { return }
        let viewport = currentViewport(listView)
        guard viewport.isLaidOut else { return }
        let restingHeight = keyboardState.restingBoundsHeightForReservation(
            currentBoundsHeight: viewport.boundsHeight, windowHeight: window.bounds.height
        )
        let measured = measuredSendTarget(rowID: anchor.rowID, in: listView, boundsHeightOverride: restingHeight)
        guard let measured, measured.spacerHeight > footerSpacerHeight + 0.5 else { return }
        if isApplyingSnapshot {
            needsSpacerAnchorReconcile = true
            let covered = min(footerSpacerHeight, laidOutSpacerHeight(in: listView))
            let uncovered = max(keyboardState.temporaryBottomReserveInset, measured.spacerHeight - covered)
            setTemporaryBottomReserveInset(uncovered, in: listView)
            return
        }
        applySpacerSnapshot(height: measured.spacerHeight)
    }

    func observeViewportGeometryChangeIfNeeded(in listView: UICollectionView) {
        updateWindowKeyboardTracking()
        let size = listView.bounds.size
        let rawInset = listView.adjustedContentInset
        let inset = UIEdgeInsets(
            top: rawInset.top, left: rawInset.left,
            bottom: max(0, rawInset.bottom - keyboardState.temporaryBottomReserveInset), right: rawInset.right
        )
        let widthChanged = abs(size.width - keyboardState.lastObservedBoundsSize.width) >= 0.5
        let sizeChanged = widthChanged || abs(size.height - keyboardState.lastObservedBoundsSize.height) >= 0.5
        let insetChanged =
            abs(inset.top - keyboardState.lastObservedAdjustedInset.top) >= 0.5
            || abs(inset.bottom - keyboardState.lastObservedAdjustedInset.bottom) >= 0.5
        guard sizeChanged || insetChanged else { return }
        if widthChanged, view.window != nil, !keyboardState.isVisibleOrTransitioning, size.height > 1 {
            keyboardState.restingBoundsHeight = size.height
        }
        keyboardState.lastObservedBoundsSize = size
        keyboardState.lastObservedAdjustedInset = inset
        if spacerAnchor != nil { scheduleSpacerAnchorReconcile() }
    }
}
