import Foundation

extension ChatTimelineBuildState {
    static func collectSteps(
        id: String, from draft: TurnDraft, finalIndex: Int?, terminalFinal: ChatMessage? = nil
    ) -> [TurnStep] {
        var steps: [TurnStep] = []
        func stepID() -> String { "\(id)-step-\(steps.count + 1)" }

        func appendNarration(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { steps.append(.narration(id: stepID(), text: trimmed)) }
        }

        func append(
            _ blocks: [ChatBlock], includeNonFinalContent: Bool, images: [ChatBlock] = [], messageID: String? = nil
        ) {
            var pendingImages = images
            var deferredNarration: [String] = []
            for block in blocks {
                switch block {
                case .thinking(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { steps.append(.thinking(id: stepID(), text: trimmed)) }
                case .text(let text) where includeNonFinalContent:
                    if pendingImages.isEmpty { appendNarration(text) } else { deferredNarration.append(text) }
                case .tool(let kind, let callID, let name, let detail):
                    steps.append(.tool(id: stepID(), kind: kind, callID: callID, name: name, detail: detail))
                case .image, .remoteImage, .unavailableImage:
                    guard !pendingImages.isEmpty else { continue }
                    steps.append(.images(id: stepID(), messageID: messageID, blocks: pendingImages))
                    pendingImages.removeAll()
                    for text in deferredNarration { appendNarration(text) }
                default: break
                }
            }
        }

        for (index, row) in draft.rows.enumerated() where !row.isOperationalNotice {
            let isWork = index != finalIndex
            append(
                row.content, includeNonFinalContent: isWork,
                images: isWork ? row.visibleImageBlocks : [], messageID: row.id
            )
        }
        if let overlayFinal = draft.overlayFinal, !overlayFinal.isOperationalNotice {
            let filtered = ChatTimelineBuilder.unmatchedOverlayBlocks(from: overlayFinal.content, excluding: steps)
            append(filtered, includeNonFinalContent: false)
        }
        if let live = draft.liveState, !live.isActive {
            if !live.activityBlocks.isEmpty {
                let missing = ChatTimelineBuilder.unmatchedLiveActivity(from: live.activityBlocks, excluding: steps)
                append(missing, includeNonFinalContent: false)
            }
            if steps.isEmpty { settledPreambles(for: draft, terminalFinal: terminalFinal).forEach(appendNarration) }
        }
        return steps
    }

    private static func settledPreambles(for draft: TurnDraft, terminalFinal: ChatMessage?) -> [String] {
        guard let live = draft.liveState, !live.clearedPreambles.isEmpty else { return [] }
        let finalMessage = terminalFinal ?? draft.overlayFinal
        if let finalMessage, !finalMessage.isOperationalNotice, finalMessage.hasVisibleProse {
            return PreambleProjection.unshownPreambles(live.clearedPreambles, in: finalMessage.content)
        }
        if !live.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return PreambleProjection.unshownPreambles(live.clearedPreambles, in: [.text(live.text)])
        }
        return live.clearedPreambles
    }

    static func collectNotices(from draft: TurnDraft) -> [ChatMessage] {
        draft.rows.filter(\.isOperationalNotice)
    }

    static func stripWorkBlocks(from msg: ChatMessage) -> ChatMessage {
        msg.replacingContent(
            msg.content.filter { block in
                switch block {
                case .thinking, .tool: false
                default: true
                }
            }
        )
    }

    mutating func appendNoticeToExistingTurn(_ message: ChatMessage, runId: String) -> Bool {
        guard
            let index = entries.lastIndex(where: { entry in
                if case .turn(let draft) = entry { return draft.runId == runId }
                return false
            }),
            case .turn(var draft) = entries[index]
        else { return false }
        draft.rows.append(message)
        entries[index] = .turn(draft)
        return true
    }
}
