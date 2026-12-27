import Foundation
import Observation

@MainActor
@Observable
final class ChatTranscriptRowBox {
    var item: ChatTimelineItem
    var isConnected: Bool
    init(item: ChatTimelineItem, isConnected: Bool) { (self.item, self.isConnected) = (item, isConnected) }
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

    private struct EmptyClearHold {
        let generation: Int
        var pendingTurn: AssistantTurn
        let task: Task<Void, Never>
    }

    private struct MountedCache<Value> {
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
    @ObservationIgnored private var imagePreviewCache = MountedCache<ChatImagePreviews>()
    @ObservationIgnored private var markdownCache = MountedCache<ChatMarkdownPresentation>()
    @ObservationIgnored private var highlightCache: [ChatCodeHighlightRequest: AttributedString] = [:]
    @ObservationIgnored private var highlightOrder: [ChatCodeHighlightRequest] = []
    @ObservationIgnored private var emptyClearHolds: [String: EmptyClearHold] = [:]
    @ObservationIgnored private var emptyClearHoldGeneration = 0
    @ObservationIgnored private let emptyClearHoldDuration: Duration
    @ObservationIgnored private let holdSleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let makeMarkdownPresentation: @MainActor () -> ChatMarkdownPresentation

    init(
        makeMarkdownPresentation: @escaping @MainActor () -> ChatMarkdownPresentation = { ChatMarkdownPresentation() },
        emptyClearHoldDuration: Duration = .milliseconds(150),
        holdSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.makeMarkdownPresentation = makeMarkdownPresentation
        self.emptyClearHoldDuration = emptyClearHoldDuration
        self.holdSleep = holdSleep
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
            scopeKey: scopeKey, messages: chat.messages, finishedReplies: chat.finishedReplies,
            localTurns: chat.localTurns, localTurnIdentities: chat.localTurnIdentities,
            activeRunID: chat.run?.id, activeRunLogicalID: chat.run?.logicalID,
            hasHistoryError: chat.historyError != nil
        )
        if structural == lastStructural {
            if lastIsConnected != isConnected {
                updateConnectionFlag(isConnected)
                lastIsConnected = isConnected
            }
            if let run = chat.run, let rowID = activeRunRowID, let box = rowBoxes[rowID] {
                patchLiveRow(box, run: run, isConnected: isConnected)
            }
            return currentItemIDs
        }
        lastStructural = structural
        lastIsConnected = isConnected
        structuralBuildCount += 1
        let items = ChatTimelineBuilder.build(
            messages: chat.messages, activeRun: chat.run, finishedReplies: chat.finishedReplies,
            localTurns: chat.localTurns, localTurnIdentities: chat.localTurnIdentities,
            allowPendingProjection: chat.historyError == nil
        )
        updateRows(items, isConnected: isConnected)
        currentItemIDs = items.map(\.id)
        activeRunRowID =
            items.last {
                if case .assistantTurn(let turn) = $0 { return turn.liveState?.isActive == true }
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
            if case .assistantTurn(let nextTurn) = item, nextTurn.liveState != nil, !liveTurnIDs.contains(id) {
                liveTurnIDs.insert(id)
            }
            guard let box = rowBoxes[id] else {
                rowBoxes[id] = ChatTranscriptRowBox(item: item, isConnected: isConnected)
                continue
            }
            if case .assistantTurn(let nextTurn) = item {
                applyAssistantTurn(nextTurn, to: box, isConnected: isConnected)
            } else {
                cancelEmptyClearHold(for: id)
                if box.item != item { box.item = item }
                if box.isConnected != isConnected { box.isConnected = isConnected }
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
        let hasRemote = images.contains { if case .remote = $0.content { true } else { false } }
        guard hasRemote else {
            imagePreviewCache.remove(key)
            return ChatImagePreviews()
        }
        if var existing = imagePreviewCache.entries[key] {
            existing.update(images)
            imagePreviewCache.entries[key] = existing
            imagePreviewCache.touch(key)
            return existing
        }
        let created = ChatImagePreviews(images)
        imagePreviewCache.entries[key] = created
        imagePreviewCache.touch(key)
        imagePreviewCache.evictIdle(limit: Self.maxImageStripEntries)
        return created
    }

    func hasImagePreviewEntry(for key: String) -> Bool { imagePreviewCache.entries[key] != nil }

    func storeImagePreview(
        _ data: Data, for attachment: ChatImageAttachment, key: String, images: [ChatImageAttachment]
    ) {
        if let prefix = Self.rowIDPrefix(of: key), rowBoxes[prefix] == nil { return }
        var current = imagePreviews(for: key, images: images)
        current.store(data, for: attachment)
        imagePreviewCache.entries[key] = current
    }

    func retainImagePreviews(for key: String) { imagePreviewCache.retain(key) }
    func releaseImagePreviews(for key: String) { imagePreviewCache.release(key, limit: Self.maxImageStripEntries) }

    func markdownPresentation(for key: String) -> ChatMarkdownPresentation {
        if let existing = markdownCache.entries[key] {
            markdownCache.touch(key)
            return existing
        }
        let created = makeMarkdownPresentation()
        markdownCache.entries[key] = created
        markdownCache.touch(key)
        markdownCache.evictIdle(limit: Self.maxMarkdownEntries) { $0.cancel() }
        return created
    }
    func retainMarkdownPresentation(for key: String) -> ChatMarkdownPresentation {
        markdownCache.retain(key)
        return markdownPresentation(for: key)
    }
    func releaseMarkdownPresentation(for key: String, matching expected: ChatMarkdownPresentation) {
        guard let current = markdownCache.entries[key], current === expected else {
            expected.cancelPendingWork()
            return
        }
        markdownCache.release(
            key, limit: Self.maxMarkdownEntries, onZero: { $0.cancelPendingWork() }, onEvict: { $0.cancel() }
        )
    }
    func invalidateMarkdownPresentation(for key: String) { markdownCache.entries[key]?.resetForEmptyClear() }

    func cachedHighlight(for request: ChatCodeHighlightRequest) -> AttributedString? {
        guard let hit = highlightCache[request] else { return nil }
        touch(request, in: &highlightOrder)
        return hit
    }
    func storeHighlight(_ text: AttributedString, for request: ChatCodeHighlightRequest) {
        highlightCache[request] = text
        touch(request, in: &highlightOrder)
        while highlightOrder.count > Self.maxHighlightEntries {
            highlightCache.removeValue(forKey: highlightOrder.removeFirst())
        }
    }

    func reset() {
        for hold in emptyClearHolds.values { hold.task.cancel() }
        emptyClearHolds.removeAll()
        markdownCache.removeAll { $0.cancel() }
        imagePreviewCache.removeAll()
        (highlightCache, highlightOrder, rowBoxes) = ([:], [], [:])
        (lastStructural, lastIsConnected, currentItemIDs, activeRunRowID) = (nil, nil, [], nil)
        (expandedLiveTurns, expandedCompletedTurns, expandedTools, expandedUserBubbles, liveTurnIDs) =
            ([], [], [], [], [])
    }

    private func patchLiveRow(_ box: ChatTranscriptRowBox, run: StreamingReply, isConnected: Bool) {
        guard case .assistantTurn(let displayedTurn) = box.item else {
            if box.isConnected != isConnected { box.isConnected = isConnected }
            return
        }
        let base = emptyClearHolds[displayedTurn.id]?.pendingTurn ?? displayedTurn
        let updatedLive = run.liveTurnState(allowProjection: true, activeOnly: true)
        let patched = AssistantTurn(
            id: base.id, runId: base.runId, workSteps: base.workSteps, finalMessage: base.finalMessage,
            liveState: updatedLive, summaryLabel: base.summaryLabel, notices: base.notices,
            finalRemoteImageMessageIDs: base.finalRemoteImageMessageIDs
        )
        applyAssistantTurn(patched, to: box, isConnected: isConnected)
    }

    private func applyAssistantTurn(_ nextTurn: AssistantTurn, to box: ChatTranscriptRowBox, isConnected: Bool) {
        if box.isConnected != isConnected { box.isConnected = isConnected }
        let id = nextTurn.id
        let prevTurn: AssistantTurn? = if case .assistantTurn(let existing) = box.item { existing } else { nil }
        if shouldHoldEmptyClear(previous: prevTurn, next: nextTurn) {
            stageEmptyClearHold(for: id, pendingTurn: nextTurn)
            return
        }
        let wasHolding = cancelEmptyClearHold(for: id)
        invalidatePrimaryProseIfCleared(
            previous: prevTurn?.liveState, next: nextTurn.liveState, turnID: id, forceActiveInvalidation: wasHolding
        )
        let nextItem = ChatTimelineItem.assistantTurn(nextTurn)
        if box.item != nextItem { box.item = nextItem }
    }

    private func shouldHoldEmptyClear(previous: AssistantTurn?, next: AssistantTurn) -> Bool {
        guard let previous, previous.id == next.id,
            let prev = previous.liveState, prev.isActive, !prev.text.isEmpty,
            let incoming = next.liveState, incoming.isActive
        else { return false }
        return prev.stepRevision == incoming.stepRevision && incoming.text.isEmpty
            && !incoming.activityBlocks.contains(where: \.isVisible)
    }

    private func stageEmptyClearHold(for id: String, pendingTurn: AssistantTurn) {
        if var hold = emptyClearHolds[id] {
            hold.pendingTurn = pendingTurn
            emptyClearHolds[id] = hold
            return
        }
        emptyClearHoldGeneration += 1
        let (generation, delay, sleep) = (emptyClearHoldGeneration, emptyClearHoldDuration, holdSleep)
        let task = Task { @MainActor [weak self] in
            do { try await sleep(delay) } catch { return }
            self?.completeEmptyClearHold(rowID: id, generation: generation)
        }
        emptyClearHolds[id] = EmptyClearHold(generation: generation, pendingTurn: pendingTurn, task: task)
    }

    @discardableResult
    private func cancelEmptyClearHold(for rowID: String) -> Bool {
        guard let hold = emptyClearHolds.removeValue(forKey: rowID) else { return false }
        hold.task.cancel()
        return true
    }

    private func completeEmptyClearHold(rowID: String, generation: Int) {
        guard !Task.isCancelled,
            let hold = emptyClearHolds[rowID], hold.generation == generation, let box = rowBoxes[rowID]
        else { return }
        emptyClearHolds.removeValue(forKey: rowID)
        invalidateMarkdownPresentation(for: Self.scopedKey(rowID: rowID, child: "prose-0"))
        let nextItem = ChatTimelineItem.assistantTurn(hold.pendingTurn)
        if box.item != nextItem { box.item = nextItem }
    }

    private func invalidatePrimaryProseIfCleared(
        previous: LiveTurnState?, next: LiveTurnState?, turnID: String, forceActiveInvalidation: Bool = false
    ) {
        guard let next, next.isActive else { return }
        let clearedText = next.text.isEmpty && previous?.text.isEmpty == false
        let advancedStep = previous.map { $0.stepRevision != next.stepRevision } ?? false
        guard forceActiveInvalidation || clearedText || advancedStep else { return }
        invalidateMarkdownPresentation(for: Self.scopedKey(rowID: turnID, child: "prose-0"))
    }

    private func updateConnectionFlag(_ isConnected: Bool) {
        for box in rowBoxes.values where box.isConnected != isConnected { box.isConnected = isConnected }
    }

    private func prune(keeping activeRowIDs: Set<String>) {
        for (id, hold) in emptyClearHolds where !activeRowIDs.contains(id) {
            hold.task.cancel()
            emptyClearHolds.removeValue(forKey: id)
        }
        if rowBoxes.count > activeRowIDs.count { rowBoxes = rowBoxes.filter { activeRowIDs.contains($0.key) } }
        expandedLiveTurns = expandedLiveTurns.filter(activeRowIDs.contains)
        expandedCompletedTurns = expandedCompletedTurns.filter(activeRowIDs.contains)
        expandedUserBubbles = expandedUserBubbles.filter(activeRowIDs.contains)
        let keptLive = liveTurnIDs.filter(activeRowIDs.contains)
        if keptLive != liveTurnIDs { liveTurnIDs = keptLive }
        let keepsKey: (String) -> Bool = { Self.rowIDPrefix(of: $0).map(activeRowIDs.contains) == true }
        expandedTools = expandedTools.filter(keepsKey)
        imagePreviewCache.prune(keeping: keepsKey)
        markdownCache.prune(keeping: keepsKey) { $0.cancel() }
    }

    private func toggle(_ key: String, in set: inout Set<String>) {
        if !set.insert(key).inserted { set.remove(key) }
    }
    private func touch<K: Equatable>(_ key: K, in order: inout [K]) {
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
    }
    nonisolated static func scopedKey(rowID: String, child: String) -> String { "\(rowID)\u{1F}\(child)" }
    private static func rowIDPrefix(of key: String) -> String? {
        key.split(separator: "\u{1F}", maxSplits: 1).first.map(String.init)
    }
}
