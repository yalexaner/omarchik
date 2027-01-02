import Foundation

enum ChatPreviewSource: Equatable, Sendable {
    case server(rawPreview: String?, effectiveTs: Double?)
    case derivedFromHistory(resolvedPreview: String?, replacingRawNotice: String?, effectiveTs: Double?)
}

struct ChatHistoryPreviewSummary: Equatable, Sendable {
    let resolvedPreview: String?
    let latestTimestampMs: Double?
    let trailingNoticeTexts: Set<String>
    let hasPendingLocalActivity: Bool
}

enum ChatPreviewResolver {
    struct Resolution: Equatable, Sendable {
        let session: ChatSession
        let provenance: ChatPreviewSource
    }

    struct IncomingContext: Sendable {
        let previousSession: ChatSession?
        let previousProvenance: ChatPreviewSource?
        let loadedSummary: ChatHistoryPreviewSummary?
        let cachedSummary: ChatHistoryPreviewSummary?
    }

    static func effectiveSessionTimestamp(_ session: ChatSession) -> Double? {
        session.lastInteractionAt ?? session.updatedAt
    }

    static func effectiveMessageTimestamp(_ message: ChatMessage) -> Double? {
        message.recordTimestampMs ?? message.timestamp
    }

    static func isStrictlyNewer(_ candidate: Double?, than baseline: Double?) -> Bool {
        guard let candidate, let baseline else { return false }
        return candidate > baseline
    }

    static func isModelFallbackPreviewText(_ rawText: String) -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isNewline) else { return false }
        if text.hasPrefix("↪️ Model Fallback: ") { return text.count > "↪️ Model Fallback: ".count }
        if text.hasPrefix("↪️ Model Fallback cleared: ") { return text.count > "↪️ Model Fallback cleared: ".count }
        return matchesModelSwitchedTemplate(text) || matchesModelRestoredTemplate(text)
    }

    static func summary(for chat: Chat) -> ChatHistoryPreviewSummary {
        let base = summary(for: chat.messages)
        guard !chat.finishedReplies.isEmpty else { return base }
        let timeline = ChatTimelineBuilder.build(
            messages: chat.messages,
            finishedReplies: chat.finishedReplies,
            localTurnIdentities: chat.localTurnIdentities
        )
        guard let lastItem = lastConversationalItem(in: timeline),
            case .assistantTurn(let turn) = lastItem,
            let liveState = turn.liveState,
            let reply = matchingPendingReply(for: liveState, in: chat.finishedReplies),
            reply.successorRunIDs.isEmpty, !reply.lostSuccessorIDs,
            let pendingText = finishText(of: reply)
        else { return base }
        return ChatHistoryPreviewSummary(
            resolvedPreview: pendingText,
            latestTimestampMs: reply.reply.finalMessage.flatMap(effectiveMessageTimestamp),
            trailingNoticeTexts: [],
            hasPendingLocalActivity: true
        )
    }

    static func summary(for messages: [ChatMessage]) -> ChatHistoryPreviewSummary {
        var latestTs: Double?
        var trailingNotices: Set<String> = []
        var foundRealMessage = false
        var resolvedPreview: String?

        for message in messages.reversed() {
            guard message.role == "user" || message.role == "assistant" else { continue }
            if let stamp = effectiveMessageTimestamp(message) { latestTs = maxTimestamp(latestTs, stamp) }
            guard let text = previewText(of: message) else { continue }
            if message.isOperationalNotice {
                if !foundRealMessage { trailingNotices.insert(text) }
                continue
            }
            if !foundRealMessage {
                foundRealMessage = true
                resolvedPreview = text
            }
        }
        return ChatHistoryPreviewSummary(
            resolvedPreview: resolvedPreview,
            latestTimestampMs: latestTs,
            trailingNoticeTexts: trailingNotices,
            hasPendingLocalActivity: false
        )
    }

    static func resolveIncomingSession(_ incoming: ChatSession, context: IncomingContext) -> Resolution {
        let incomingTs = effectiveSessionTimestamp(incoming)
        let rawPreview = normalized(incoming.lastMessagePreview)

        if let rawPreview, classifyIncomingNotice(rawPreview: rawPreview, incomingTs: incomingTs, context: context) {
            let substitute = substituteForNotice(rawNotice: rawPreview, incomingTs: incomingTs, context: context)
            let effectiveTs =
                incomingTs ?? context.loadedSummary?.latestTimestampMs ?? context.cachedSummary?.latestTimestampMs
            return makeDerivedUpdate(
                session: incoming, preview: substitute, replacingRawNotice: rawPreview, effectiveTs: effectiveTs
            )
        }
        if let rawPreview {
            return resolveNonNoticeIncoming(
                incoming, rawPreview: rawPreview, incomingTs: incomingTs, loadedSummary: context.loadedSummary
            )
        }
        if let loaded = context.loadedSummary, let loadedPreview = loaded.resolvedPreview {
            if !isStrictlyNewer(incomingTs, than: loaded.latestTimestampMs) {
                return makeDerivedUpdate(
                    session: incoming, preview: loadedPreview, replacingRawNotice: nil,
                    effectiveTs: loaded.latestTimestampMs ?? incomingTs
                )
            }
        }
        return Resolution(session: incoming, provenance: .server(rawPreview: nil, effectiveTs: incomingTs))
    }

    static func resolveHistoryUpdate(
        session: ChatSession, currentProvenance: ChatPreviewSource?, summary: ChatHistoryPreviewSummary
    ) -> Resolution? {
        let sessionTs = effectiveSessionTimestamp(session)
        let currentPreview = normalized(session.lastMessagePreview)
        let currentIsNotice: Bool =
            if let currentPreview, !isStrictlyNewer(sessionTs, than: summary.latestTimestampMs) {
                summary.trailingNoticeTexts.contains(currentPreview)
                    || (isModelFallbackPreviewText(currentPreview) && summary.resolvedPreview != currentPreview)
            } else {
                false
            }
        if currentIsNotice {
            return makeDerivedUpdate(
                session: session, preview: summary.resolvedPreview, replacingRawNotice: currentPreview,
                effectiveTs: summary.latestTimestampMs ?? sessionTs
            )
        }
        if case .derivedFromHistory(_, let replacingRawNotice, _) = currentProvenance {
            let matchesReplacedNotice = replacingRawNotice.map { summary.trailingNoticeTexts.contains($0) } == true
            let canFillStrippedNotice = replacingRawNotice != nil && (currentPreview == nil || matchesReplacedNotice)
            guard !isStrictlyNewer(sessionTs, than: summary.latestTimestampMs) || canFillStrippedNotice,
                let nextPreview = summary.resolvedPreview
            else { return nil }
            return makeDerivedUpdate(
                session: session, preview: nextPreview, replacingRawNotice: replacingRawNotice,
                effectiveTs: summary.latestTimestampMs ?? sessionTs
            )
        }
        if currentPreview == nil {
            guard !isStrictlyNewer(sessionTs, than: summary.latestTimestampMs),
                let nextPreview = summary.resolvedPreview
            else { return nil }
            return makeDerivedUpdate(
                session: session, preview: nextPreview, replacingRawNotice: nil,
                effectiveTs: summary.latestTimestampMs ?? sessionTs
            )
        }
        let canAdvanceServer =
            isStrictlyNewer(summary.latestTimestampMs, than: sessionTs)
            || (summary.hasPendingLocalActivity && sessionTs == nil && summary.latestTimestampMs == nil)
        guard canAdvanceServer, let nextPreview = summary.resolvedPreview else { return nil }
        return makeDerivedUpdate(
            session: session, preview: nextPreview, replacingRawNotice: nil,
            effectiveTs: summary.latestTimestampMs ?? sessionTs
        )
    }

    /// Loaded/cached history evidence and freshness take precedence over template matching:
    /// a strictly newer incoming preview is never classified as a known older loaded/cached notice
    /// even if it matches an anchored fallback template, and a real non-notice message matching the
    /// template is preserved. Cold uncached rows (or rows without contradicting notice/real-message
    /// evidence) fall back to the owner-approved anchored fallback template check.
    private static func classifyIncomingNotice(
        rawPreview: String, incomingTs: Double?, context: IncomingContext
    ) -> Bool {
        if let evidence = context.loadedSummary ?? context.cachedSummary {
            if evidence.trailingNoticeTexts.contains(rawPreview) {
                return !isStrictlyNewer(incomingTs, than: evidence.latestTimestampMs)
            }
            if evidence.resolvedPreview == rawPreview, !isStrictlyNewer(incomingTs, than: evidence.latestTimestampMs) {
                return false
            }
        }
        return isModelFallbackPreviewText(rawPreview)
    }

    private static func resolveNonNoticeIncoming(
        _ incoming: ChatSession, rawPreview: String, incomingTs: Double?, loadedSummary: ChatHistoryPreviewSummary?
    ) -> Resolution {
        if let loaded = loadedSummary, let loadedPreview = loaded.resolvedPreview {
            if isStrictlyNewer(loaded.latestTimestampMs, than: incomingTs) {
                return makeDerivedUpdate(
                    session: incoming, preview: loadedPreview, replacingRawNotice: nil,
                    effectiveTs: loaded.latestTimestampMs ?? incomingTs
                )
            }
        }
        return Resolution(session: incoming, provenance: .server(rawPreview: rawPreview, effectiveTs: incomingTs))
    }

    private static func substituteForNotice(
        rawNotice: String, incomingTs: Double?, context: IncomingContext
    ) -> String? {
        if let loaded = context.loadedSummary, let preview = loaded.resolvedPreview {
            return preview
        }
        if let cached = context.cachedSummary, let preview = cached.resolvedPreview {
            return preview
        }
        if let previous = context.previousSession, let prevText = normalized(previous.lastMessagePreview) {
            if !isModelFallbackPreviewText(prevText) {
                let prevTs = effectiveSessionTimestamp(previous)
                let sameEpoch = incomingTs != nil && prevTs == incomingTs
                let sameNoticeSubstitute: Bool =
                    if case .derivedFromHistory(_, let prevNotice, let prevTs) = context.previousProvenance {
                        prevNotice == rawNotice && !isStrictlyNewer(incomingTs, than: prevTs)
                    } else {
                        false
                    }
                if sameEpoch || sameNoticeSubstitute { return prevText }
            }
        }
        return nil
    }

    private static func makeDerivedUpdate(
        session: ChatSession, preview: String?, replacingRawNotice: String?, effectiveTs: Double?
    ) -> Resolution {
        var updated = session
        updated.lastMessagePreview = preview
        let provenance = ChatPreviewSource.derivedFromHistory(
            resolvedPreview: preview, replacingRawNotice: replacingRawNotice, effectiveTs: effectiveTs
        )
        return Resolution(session: updated, provenance: provenance)
    }

    private static func lastConversationalItem(in timeline: [ChatTimelineItem]) -> ChatTimelineItem? {
        timeline.reversed().first { item in
            switch item {
            case .user(_, let message):
                return !message.isOperationalNotice
            case .standalone(_, let message):
                return (message.role == "user" || message.role == "assistant") && !message.isOperationalNotice
            case .assistantTurn(let turn):
                if let final = turn.finalMessage, !final.isOperationalNotice { return true }
                return turn.liveState != nil || !turn.workSteps.isEmpty
            }
        }
    }

    private static func matchingPendingReply(
        for liveState: LiveTurnState, in finishedReplies: [PendingReply]
    ) -> PendingReply? {
        finishedReplies.reversed().first { pending in
            pending.reply.id == liveState.runId || pending.reply.logicalID == liveState.logicalID
        }
    }

    private static func finishText(of pending: PendingReply) -> String? {
        if let finalMsg = pending.reply.finalMessage, !finalMsg.isOperationalNotice {
            if let text = previewText(of: finalMsg) { return text }
        }
        return normalized(pending.reply.projectedLiveText) ?? normalized(pending.reply.text)
    }

    private static func previewText(of message: ChatMessage) -> String? {
        let joined = message.content.compactMap { block -> String? in
            if case .text(let value) = block { return normalized(value) }
            return nil
        }.joined(separator: "\n")
        return normalized(joined)
    }

    private static func normalized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func maxTimestamp(_ lhs: Double?, _ rhs: Double?) -> Double? {
        switch (lhs, rhs) {
        case (let first?, let second?): max(first, second)
        case (let first?, nil): first
        case (nil, let second?): second
        case (nil, nil): nil
        }
    }

    private static func matchesModelSwitchedTemplate(_ text: String) -> Bool {
        let prefix = "Model switched from "
        guard text.hasPrefix(prefix), text.hasSuffix(".") else { return false }
        let body = text.dropFirst(prefix.count).dropLast()
        guard let toRange = body.range(of: " to ") else { return false }
        let fromToken = body[..<toRange.lowerBound]
        guard !fromToken.isEmpty, !fromToken.contains(where: \.isWhitespace) else { return false }
        let afterTo = body[toRange.upperBound...]
        guard !afterTo.isEmpty else { return false }
        if !afterTo.contains(where: \.isWhitespace) { return true }
        guard let openParen = afterTo.range(of: " ("), afterTo.hasSuffix(")") else { return false }
        let toToken = afterTo[..<openParen.lowerBound]
        let reason = afterTo[openParen.upperBound..<afterTo.index(before: afterTo.endIndex)]
        return !toToken.isEmpty && !toToken.contains(where: \.isWhitespace)
            && !reason.isEmpty && !reason.contains(")")
    }

    private static func matchesModelRestoredTemplate(_ text: String) -> Bool {
        let prefix = "Selected model "
        guard text.hasPrefix(prefix), text.hasSuffix(").") else { return false }
        let body = text.dropFirst(prefix.count).dropLast(2)
        guard let midRange = body.range(of: " restored (was ") else { return false }
        let restoredToken = body[..<midRange.lowerBound]
        let previousToken = body[midRange.upperBound...]
        return !restoredToken.isEmpty && !restoredToken.contains(where: \.isWhitespace)
            && !previousToken.isEmpty && !previousToken.contains(where: \.isWhitespace)
    }
}
