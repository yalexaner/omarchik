import CoreGraphics
import Foundation
import UIKit

enum TranscriptSavedViewport: Equatable, Sendable {
    case bottom(following: Bool)
    case untouchedSendAnchor(rowID: String)
    case readingPosition(rowID: String, relativeTopOffset: CGFloat, following: Bool)
}

struct TranscriptMountedCache<Value> {
    var entries: [String: Value] = [:]
    var order: [String] = []
    var mounted: [String: Int] = [:]

    mutating func touch(_ key: String) {
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
    }

    mutating func remove(_ key: String) {
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }

    mutating func retain(_ key: String) { mounted[key, default: 0] += 1 }

    mutating func release(
        _ key: String, limit: Int, onZero: (Value) -> Void = { _ in }, onEvict: (Value) -> Void = { _ in }
    ) {
        if let count = mounted[key], count > 1 {
            mounted[key] = count - 1
        } else if mounted.removeValue(forKey: key) != nil, let value = entries[key] {
            onZero(value)
        }
        evictIdle(limit: limit, onEvict: onEvict)
    }

    mutating func evictIdle(limit: Int, onEvict: (Value) -> Void = { _ in }) {
        var idle = order.count { (mounted[$0] ?? 0) == 0 }
        var index = 0
        while idle > limit, index < order.count {
            let key = order[index]
            if (mounted[key] ?? 0) == 0 {
                order.remove(at: index)
                if let removed = entries.removeValue(forKey: key) { onEvict(removed) }
                idle -= 1
            } else {
                index += 1
            }
        }
    }

    mutating func prune(keeping keep: (String) -> Bool, onRemove: (Value) -> Void = { _ in }) {
        for (key, value) in entries where !keep(key) {
            onRemove(value)
            entries.removeValue(forKey: key)
        }
        mounted = mounted.filter { keep($0.key) }
        order.removeAll { entries[$0] == nil }
    }

    mutating func removeAll(onRemove: (Value) -> Void = { _ in }) {
        entries.values.forEach(onRemove)
        (entries, order, mounted) = ([:], [], [:])
    }
}

@MainActor
final class ChatTranscriptUIStateManager {
    static let maxWarmStates = 4
    static let maxTotalStates = 32

    struct Scope: Hashable, Sendable {
        let connectionVersion: UUID
        let sessionKey: String
    }

    private var states: [Scope: ChatTranscriptUIState] = [:]
    private var recencyOrder: [Scope] = []
    private var activeCounts: [Scope: Int] = [:]
    private var currentConnectionVersion: UUID
    private var incognitoSessions: Set<String> = []

    init(initialConnectionVersion: UUID = UUID()) {
        self.currentConnectionVersion = initialConnectionVersion
    }

    var trackedCount: Int { states.count }

    func existingUIState(for sessionKey: String, connectionVersion: UUID) -> ChatTranscriptUIState? {
        states[Scope(connectionVersion: connectionVersion, sessionKey: sessionKey)]
    }

    func uiState(
        for sessionKey: String, connectionVersion: UUID, isIncognito: Bool = false
    ) -> ChatTranscriptUIState {
        guard connectionVersion == currentConnectionVersion, !isIncognito, !incognitoSessions.contains(sessionKey)
        else { return ChatTranscriptUIState() }
        let scope = Scope(connectionVersion: connectionVersion, sessionKey: sessionKey)
        if let existing = states[scope] {
            touch(scope)
            enforceBounds()
            return existing
        }
        let created = ChatTranscriptUIState()
        states[scope] = created
        recencyOrder.append(scope)
        enforceBounds()
        return created
    }

    func markActive(sessionKey: String, connectionVersion: UUID) {
        let scope = Scope(connectionVersion: connectionVersion, sessionKey: sessionKey)
        guard states[scope] != nil else { return }
        activeCounts[scope, default: 0] += 1
        touch(scope)
        enforceBounds()
    }

    func markInactive(sessionKey: String, connectionVersion: UUID, isIncognito: Bool) {
        let scope = Scope(connectionVersion: connectionVersion, sessionKey: sessionKey)
        if let count = activeCounts[scope], count > 1 {
            activeCounts[scope] = count - 1
        } else {
            activeCounts.removeValue(forKey: scope)
        }
        if isIncognito || incognitoSessions.contains(sessionKey) {
            purge(scope)
            return
        }
        enforceBounds()
    }

    func resetConnectionScope(to newConnectionVersion: UUID) {
        currentConnectionVersion = newConnectionVersion
        incognitoSessions.removeAll()
        let staleScopes = states.keys.filter { $0.connectionVersion != newConnectionVersion }
        for scope in staleScopes {
            states.removeValue(forKey: scope)?.reset()
        }
        recencyOrder.removeAll { states[$0] == nil }
        activeCounts = activeCounts.filter { states[$0.key] != nil }
    }

    func recordIncognitoSessions(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        incognitoSessions.formUnion(keys)
        let matching = states.keys.filter { keys.contains($0.sessionKey) }
        for scope in matching { purge(scope) }
    }

    private func touch(_ scope: Scope) {
        if let index = recencyOrder.firstIndex(of: scope) {
            recencyOrder.remove(at: index)
        }
        recencyOrder.append(scope)
    }

    private func purge(_ scope: Scope) {
        states.removeValue(forKey: scope)?.reset()
        recencyOrder.removeAll { $0 == scope }
        activeCounts.removeValue(forKey: scope)
    }

    private func enforceBounds() {
        while recencyOrder.count > Self.maxTotalStates {
            guard let evictIndex = recencyOrder.firstIndex(where: { (activeCounts[$0] ?? 0) == 0 }) else { break }
            let scope = recencyOrder.remove(at: evictIndex)
            states.removeValue(forKey: scope)?.reset()
        }
        let warmStart = max(0, recencyOrder.count - Self.maxWarmStates)
        for index in 0..<warmStart {
            let scope = recencyOrder[index]
            guard (activeCounts[scope] ?? 0) == 0 else { continue }
            states[scope]?.compactInactiveCaches()
        }
    }
}

extension ChatTranscriptViewController {
    func saveViewportForReentry() {
        guard scrollState.hasCompletedInitialPositioning, !lastScopeKey.isEmpty, uiState.scopeKey == lastScopeKey,
            let listView = collectionView, !lastItemIDs.isEmpty
        else { return }

        if let anchor = sendAnchor, anchor.sendGeneration == scrollState.userInteractionGeneration {
            if lastItemIDs.contains(anchor.rowID) {
                uiState.savedViewport = .untouchedSendAnchor(rowID: anchor.rowID)
                return
            }
        }
        if scrollState.isFollowingBottom {
            uiState.savedViewport = .bottom(following: true)
            return
        }
        let unobscured = unobscuredRect(in: listView)
        let visibleRows = listView.indexPathsForVisibleItems.sorted().compactMap { indexPath -> (String, CGRect)? in
            guard case .row(_, let id) = dataSource?.itemIdentifier(for: indexPath),
                let attrs = listView.layoutAttributesForItem(at: indexPath),
                attrs.frame.intersects(unobscured)
            else { return nil }
            return (id, attrs.frame)
        }
        if let first = visibleRows.first {
            let relativeTop = first.1.minY - unobscured.minY
            uiState.savedViewport = .readingPosition(rowID: first.0, relativeTopOffset: relativeTop, following: false)
        } else {
            uiState.savedViewport = .bottom(following: false)
        }
    }

    func restoreSavedViewportIfNeeded(in listView: UICollectionView) -> Bool {
        guard let saved = uiState.savedViewport else { return false }
        if scrollState.hasCompletedInitialPositioning || scrollState.userInteractionGeneration > 0 {
            uiState.savedViewport = nil
            return true
        }
        guard scrollState.operation == .idle, !scrollState.isUserDragging, !scrollState.isDecelerating else {
            return true
        }
        switch saved {
        case .bottom(let following):
            uiState.savedViewport = nil
            guard !following else { return false }
            return restoreBottomUnfollowing(in: listView)
        case .untouchedSendAnchor(let rowID):
            uiState.savedViewport = nil
            return restoreUntouchedSendAnchor(rowID: rowID, in: listView)
        case .readingPosition(let rowID, let relativeTopOffset, let following):
            uiState.savedViewport = nil
            return restoreReadingPosition(
                rowID: rowID, relativeTopOffset: relativeTopOffset, following: following, in: listView
            )
        }
    }

    private func restoreBottomUnfollowing(in listView: UICollectionView) -> Bool {
        guard scrollState.restoreInitialPositioning(isFollowingBottom: false) else { return true }
        prependAnchor = nil
        clearSendAnchorTracking()
        let target = currentViewport(listView).targetOffsetForRealBottom
        if abs(listView.contentOffset.y - target) > 0.5 { setProgrammaticOffsetY(target, in: listView) }
        lastObservedOffsetY = listView.contentOffset.y
        updateReturnButtonVisibility()
        return true
    }

    private func restoreUntouchedSendAnchor(rowID: String, in listView: UICollectionView) -> Bool {
        guard lastItemIDs.contains(rowID), let initial = measuredSendTarget(rowID: rowID, in: listView) else {
            return false
        }
        guard scrollState.restoreInitialPositioning(isFollowingBottom: false) else { return true }
        prependAnchor = nil
        applyRestoredSendTarget(rowID: rowID, measured: initial, in: listView)
        listView.layoutIfNeeded()
        if let refined = measuredSendTarget(rowID: rowID, in: listView) {
            applyRestoredSendTarget(rowID: rowID, measured: refined, in: listView)
        }
        lastObservedOffsetY = listView.contentOffset.y
        updateReturnButtonVisibility()
        return true
    }

    private func applyRestoredSendTarget(rowID: String, measured: SendTarget, in listView: UICollectionView) {
        sendAnchor =
            measured.retainsSendAnchor
            ? SendAnchor(rowID: rowID, sendGeneration: scrollState.userInteractionGeneration) : nil
        setBottomReserveInset(measured.neededReserve, in: listView)
        if abs(listView.contentOffset.y - measured.targetOffset) > 0.5 {
            setProgrammaticOffsetY(measured.targetOffset, in: listView)
        }
    }

    private func restoreReadingPosition(
        rowID: String, relativeTopOffset: CGFloat, following: Bool, in listView: UICollectionView
    ) -> Bool {
        guard let path = dataSource?.indexPath(for: .row(scope: lastScopeKey, id: rowID)),
            let initialAttrs = listView.layoutAttributesForItem(at: path)
        else {
            return following ? false : restoreBottomUnfollowing(in: listView)
        }
        guard scrollState.restoreInitialPositioning(isFollowingBottom: following) else { return true }
        prependAnchor = nil
        clearSendAnchorTracking()
        alignReadingPosition(attrs: initialAttrs, relativeTopOffset: relativeTopOffset, in: listView)
        listView.layoutIfNeeded()
        if let refinedAttrs = listView.layoutAttributesForItem(at: path) {
            alignReadingPosition(attrs: refinedAttrs, relativeTopOffset: relativeTopOffset, in: listView)
        }
        lastObservedOffsetY = listView.contentOffset.y
        updateReturnButtonVisibility()
        return true
    }

    private func alignReadingPosition(
        attrs: UICollectionViewLayoutAttributes, relativeTopOffset: CGFloat, in listView: UICollectionView
    ) {
        let viewport = currentViewport(listView)
        let raw = attrs.frame.minY - viewport.topInset - relativeTopOffset
        let clamped = min(viewport.maximumOffsetY, max(viewport.minimumOffsetY, raw))
        if abs(listView.contentOffset.y - clamped) > 0.5 {
            setProgrammaticOffsetY(clamped, in: listView)
        }
    }
}
