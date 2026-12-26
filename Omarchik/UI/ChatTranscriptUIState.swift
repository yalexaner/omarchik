import Foundation
import Observation

@MainActor
@Observable
final class ChatTranscriptRowBox {
    var item: ChatTimelineItem
    var isConnected: Bool

    init(item: ChatTimelineItem, isConnected: Bool) {
        self.item = item
        self.isConnected = isConnected
    }
}

@MainActor
@Observable
final class ChatTranscriptUIState {
    private static let maxMarkdownEntries = 48
    private static let maxImageStripEntries = 48
    private static let maxHighlightEntries = 64

    private struct StructuralSnapshot: Equatable {
        let scopeKey: String
        let messages: [ChatMessage]
        let finishedReplies: [PendingReply]
        let localTurns: [LocalUserTurn]
        let localTurnIdentities: [LocalTurnIdentity]
        let activeRunID: String?
        let activeRunLogicalID: String?
        let hasHistoryError: Bool
    }

    private(set) var scopeKey: String = ""
    private(set) var expandedLiveTurns: Set<String> = []
    private(set) var expandedCompletedTurns: Set<String> = []
    private(set) var expandedTools: Set<String> = []
    private(set) var expandedUserBubbles: Set<String> = []
    private(set) var liveTurnIDs: Set<String> = []
    private(set) var structuralBuildCount = 0

    @ObservationIgnored private var lastStructural: StructuralSnapshot?
    @ObservationIgnored private var lastIsConnected: Bool?
    @ObservationIgnored private var currentItemIDs: [String] = []
    @ObservationIgnored private var activeRunRowID: String?
    @ObservationIgnored private var rowBoxes: [String: ChatTranscriptRowBox] = [:]
    @ObservationIgnored private var imagePreviewsByKey: [String: ChatImagePreviews] = [:]
    @ObservationIgnored private var imagePreviewOrder: [String] = []
    @ObservationIgnored private var mountedImagePreviewCounts: [String: Int] = [:]
    @ObservationIgnored private var markdownByKey: [String: ChatMarkdownPresentation] = [:]
    @ObservationIgnored private var markdownOrder: [String] = []
    @ObservationIgnored private var mountedMarkdownCounts: [String: Int] = [:]
    @ObservationIgnored private var highlightCache: [ChatCodeHighlightRequest: AttributedString] = [:]
    @ObservationIgnored private var highlightOrder: [ChatCodeHighlightRequest] = []
    @ObservationIgnored private let makeMarkdownPresentation: @MainActor () -> ChatMarkdownPresentation

    init(
        makeMarkdownPresentation: @escaping @MainActor () -> ChatMarkdownPresentation = { ChatMarkdownPresentation() }
    ) {
        self.makeMarkdownPresentation = makeMarkdownPresentation
    }

    func syncScope(_ nextScope: String) {
        guard scopeKey != nextScope else { return }
        reset()
        scopeKey = nextScope
    }

    @discardableResult
    func syncTimeline(scopeKey: String, chat: Chat, isConnected: Bool) -> [String] {
        syncScope(scopeKey)
        let structural = StructuralSnapshot(
            scopeKey: scopeKey,
            messages: chat.messages,
            finishedReplies: chat.finishedReplies,
            localTurns: chat.localTurns,
            localTurnIdentities: chat.localTurnIdentities,
            activeRunID: chat.run?.id,
            activeRunLogicalID: chat.run?.logicalID,
            hasHistoryError: chat.historyError != nil
        )
        if structural == lastStructural, let run = chat.run, let rowID = activeRunRowID, let box = rowBoxes[rowID] {
            if lastIsConnected != isConnected {
                updateConnectionFlag(isConnected)
                lastIsConnected = isConnected
            }
            patchLiveRow(box, run: run, isConnected: isConnected)
            return currentItemIDs
        }
        if structural == lastStructural, chat.run == nil {
            if lastIsConnected != isConnected {
                updateConnectionFlag(isConnected)
                lastIsConnected = isConnected
            }
            return currentItemIDs
        }
        lastStructural = structural
        lastIsConnected = isConnected
        structuralBuildCount += 1
        let items = ChatTimelineBuilder.build(
            messages: chat.messages,
            activeRun: chat.run,
            finishedReplies: chat.finishedReplies,
            localTurns: chat.localTurns,
            localTurnIdentities: chat.localTurnIdentities,
            allowPendingProjection: chat.historyError == nil
        )
        updateRows(items, isConnected: isConnected)
        currentItemIDs = items.map(\.id)
        activeRunRowID =
            items.last { item in
                if case .assistantTurn(let turn) = item, turn.liveState?.isActive == true { return true }
                return false
            }?.id
        return currentItemIDs
    }

    func updateRows(_ items: [ChatTimelineItem], isConnected: Bool) {
        var activeIDs: Set<String> = []
        activeIDs.reserveCapacity(items.count)
        for item in items {
            let id = item.id
            activeIDs.insert(id)
            if case .assistantTurn(let nextTurn) = item {
                if nextTurn.liveState != nil, !liveTurnIDs.contains(nextTurn.id) { liveTurnIDs.insert(nextTurn.id) }
                if let existingBox = rowBoxes[id], case .assistantTurn(let oldTurn) = existingBox.item {
                    invalidatePrimaryProseIfCleared(previous: oldTurn.liveState, next: nextTurn.liveState, turnID: id)
                }
            }
            if let box = rowBoxes[id] {
                if box.item != item { box.item = item }
                if box.isConnected != isConnected { box.isConnected = isConnected }
            } else {
                rowBoxes[id] = ChatTranscriptRowBox(item: item, isConnected: isConnected)
            }
        }
        prune(keeping: activeIDs)
    }

    func box(for rowID: String) -> ChatTranscriptRowBox? { rowBoxes[rowID] }
    func wasLiveTurn(id: String) -> Bool { liveTurnIDs.contains(id) }

    func isLiveExpanded(turnID: String) -> Bool { expandedLiveTurns.contains(turnID) }
    func toggleLiveExpanded(turnID: String) { toggle(turnID, in: &expandedLiveTurns) }
    func isCompletedExpanded(turnID: String) -> Bool { expandedCompletedTurns.contains(turnID) }
    func toggleCompletedExpanded(turnID: String) { toggle(turnID, in: &expandedCompletedTurns) }
    func isToolExpanded(key: String) -> Bool { expandedTools.contains(key) }
    func toggleToolExpanded(key: String) { toggle(key, in: &expandedTools) }
    func isUserBubbleExpanded(rowID: String) -> Bool { expandedUserBubbles.contains(rowID) }
    func toggleUserBubbleExpanded(rowID: String) { toggle(rowID, in: &expandedUserBubbles) }

    func imagePreviews(for key: String, images: [ChatImageAttachment]) -> ChatImagePreviews {
        let hasRemote = images.contains {
            if case .remote = $0.content { return true }
            return false
        }
        guard hasRemote else {
            imagePreviewsByKey.removeValue(forKey: key)
            imagePreviewOrder.removeAll { $0 == key }
            return ChatImagePreviews()
        }
        if var existing = imagePreviewsByKey[key] {
            existing.update(images)
            imagePreviewsByKey[key] = existing
            touch(key, in: &imagePreviewOrder)
            return existing
        }
        let created = ChatImagePreviews(images)
        imagePreviewsByKey[key] = created
        touch(key, in: &imagePreviewOrder)
        evictImagePreviewsIfNeeded()
        return created
    }

    func hasImagePreviewEntry(for key: String) -> Bool {
        imagePreviewsByKey[key] != nil
    }

    func storeImagePreview(
        _ data: Data, for attachment: ChatImageAttachment, key: String, images: [ChatImageAttachment]
    ) {
        if let prefix = Self.rowIDPrefix(of: key), rowBoxes[prefix] == nil { return }
        var current = imagePreviews(for: key, images: images)
        current.store(data, for: attachment)
        imagePreviewsByKey[key] = current
    }

    func retainImagePreviews(for key: String) {
        mountedImagePreviewCounts[key, default: 0] += 1
    }

    func releaseImagePreviews(for key: String) {
        if let count = mountedImagePreviewCounts[key] {
            if count <= 1 {
                mountedImagePreviewCounts.removeValue(forKey: key)
            } else {
                mountedImagePreviewCounts[key] = count - 1
            }
        }
        evictImagePreviewsIfNeeded()
    }

    func markdownPresentation(for key: String) -> ChatMarkdownPresentation {
        if let existing = markdownByKey[key] {
            touch(key, in: &markdownOrder)
            return existing
        }
        let created = makeMarkdownPresentation()
        markdownByKey[key] = created
        touch(key, in: &markdownOrder)
        evictIdleMarkdownIfNeeded()
        return created
    }

    func retainMarkdownPresentation(for key: String) -> ChatMarkdownPresentation {
        mountedMarkdownCounts[key, default: 0] += 1
        return markdownPresentation(for: key)
    }

    func releaseMarkdownPresentation(for key: String, matching expected: ChatMarkdownPresentation) {
        guard let current = markdownByKey[key], current === expected else {
            expected.cancelPendingWork()
            return
        }
        if let count = mountedMarkdownCounts[key] {
            if count <= 1 {
                mountedMarkdownCounts.removeValue(forKey: key)
                current.cancelPendingWork()
            } else {
                mountedMarkdownCounts[key] = count - 1
            }
        }
        evictIdleMarkdownIfNeeded()
    }

    func invalidateMarkdownPresentation(for key: String) {
        markdownByKey[key]?.resetForEmptyClear()
    }

    func cachedHighlight(for request: ChatCodeHighlightRequest) -> AttributedString? {
        guard let hit = highlightCache[request] else { return nil }
        touch(request, in: &highlightOrder)
        return hit
    }

    func storeHighlight(_ text: AttributedString, for request: ChatCodeHighlightRequest) {
        highlightCache[request] = text
        touch(request, in: &highlightOrder)
        while highlightOrder.count > Self.maxHighlightEntries {
            let evicted = highlightOrder.removeFirst()
            highlightCache.removeValue(forKey: evicted)
        }
    }

    func reset() {
        for presentation in markdownByKey.values { presentation.cancel() }
        markdownByKey.removeAll()
        markdownOrder.removeAll()
        mountedMarkdownCounts.removeAll()
        imagePreviewsByKey.removeAll()
        imagePreviewOrder.removeAll()
        mountedImagePreviewCounts.removeAll()
        highlightCache.removeAll()
        highlightOrder.removeAll()
        rowBoxes.removeAll()
        lastStructural = nil
        lastIsConnected = nil
        currentItemIDs = []
        activeRunRowID = nil
        expandedLiveTurns.removeAll()
        expandedCompletedTurns.removeAll()
        expandedTools.removeAll()
        expandedUserBubbles.removeAll()
        liveTurnIDs.removeAll()
    }

    private func patchLiveRow(_ box: ChatTranscriptRowBox, run: StreamingReply, isConnected: Bool) {
        if box.isConnected != isConnected { box.isConnected = isConnected }
        guard case .assistantTurn(let turn) = box.item else { return }
        let updatedLive = run.liveTurnState(allowProjection: true, activeOnly: true)
        invalidatePrimaryProseIfCleared(previous: turn.liveState, next: updatedLive, turnID: turn.id)
        guard turn.liveState != updatedLive else { return }
        let patched = AssistantTurn(
            id: turn.id, runId: turn.runId, workSteps: turn.workSteps,
            finalMessage: turn.finalMessage, liveState: updatedLive,
            summaryLabel: turn.summaryLabel, notices: turn.notices,
            finalRemoteImageMessageIDs: turn.finalRemoteImageMessageIDs
        )
        box.item = .assistantTurn(patched)
    }

    private func invalidatePrimaryProseIfCleared(
        previous: LiveTurnState?, next: LiveTurnState?, turnID: String
    ) {
        guard let next, next.isActive else { return }
        let clearedText = next.text.isEmpty && previous?.text.isEmpty == false
        let advancedStep = previous.map { $0.stepRevision != next.stepRevision } ?? false
        guard clearedText || advancedStep else { return }
        invalidateMarkdownPresentation(for: Self.scopedKey(rowID: turnID, child: "prose-0"))
    }

    private func updateConnectionFlag(_ isConnected: Bool) {
        for box in rowBoxes.values where box.isConnected != isConnected {
            box.isConnected = isConnected
        }
    }

    private func prune(keeping activeRowIDs: Set<String>) {
        if rowBoxes.count > activeRowIDs.count {
            rowBoxes = rowBoxes.filter { activeRowIDs.contains($0.key) }
        }
        expandedLiveTurns = expandedLiveTurns.filter { activeRowIDs.contains($0) }
        expandedCompletedTurns = expandedCompletedTurns.filter { activeRowIDs.contains($0) }
        expandedUserBubbles = expandedUserBubbles.filter { activeRowIDs.contains($0) }
        let keptLive = liveTurnIDs.filter { activeRowIDs.contains($0) }
        if keptLive != liveTurnIDs { liveTurnIDs = keptLive }
        expandedTools = expandedTools.filter { Self.rowIDPrefix(of: $0).map(activeRowIDs.contains) ?? false }
        imagePreviewsByKey = imagePreviewsByKey.filter {
            Self.rowIDPrefix(of: $0.key).map(activeRowIDs.contains) ?? false
        }
        mountedImagePreviewCounts = mountedImagePreviewCounts.filter {
            Self.rowIDPrefix(of: $0.key).map(activeRowIDs.contains) ?? false
        }
        imagePreviewOrder.removeAll { imagePreviewsByKey[$0] == nil }
        for (key, presentation) in markdownByKey where Self.rowIDPrefix(of: key).map(activeRowIDs.contains) == false {
            presentation.cancel()
            markdownByKey.removeValue(forKey: key)
            mountedMarkdownCounts.removeValue(forKey: key)
        }
        markdownOrder.removeAll { markdownByKey[$0] == nil }
    }

    private func evictIdleMarkdownIfNeeded() {
        var idleCount = markdownOrder.count { (mountedMarkdownCounts[$0] ?? 0) == 0 }
        guard idleCount > Self.maxMarkdownEntries else { return }
        var index = 0
        while idleCount > Self.maxMarkdownEntries, index < markdownOrder.count {
            let key = markdownOrder[index]
            if (mountedMarkdownCounts[key] ?? 0) == 0 {
                markdownOrder.remove(at: index)
                markdownByKey.removeValue(forKey: key)?.cancel()
                idleCount -= 1
            } else {
                index += 1
            }
        }
    }

    private func evictImagePreviewsIfNeeded() {
        var idleCount = imagePreviewOrder.count { (mountedImagePreviewCounts[$0] ?? 0) == 0 }
        guard idleCount > Self.maxImageStripEntries else { return }
        var index = 0
        while idleCount > Self.maxImageStripEntries, index < imagePreviewOrder.count {
            let key = imagePreviewOrder[index]
            if (mountedImagePreviewCounts[key] ?? 0) == 0 {
                imagePreviewOrder.remove(at: index)
                imagePreviewsByKey.removeValue(forKey: key)
                idleCount -= 1
            } else {
                index += 1
            }
        }
    }

    private func toggle(_ key: String, in set: inout Set<String>) {
        if set.contains(key) { set.remove(key) } else { set.insert(key) }
    }

    private func touch<K: Equatable>(_ key: K, in order: inout [K]) {
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
    }

    nonisolated static func scopedKey(rowID: String, child: String) -> String {
        "\(rowID)\u{1F}\(child)"
    }

    private static func rowIDPrefix(of key: String) -> String? {
        key.split(separator: "\u{1F}", maxSplits: 1).first.map(String.init)
    }
}
