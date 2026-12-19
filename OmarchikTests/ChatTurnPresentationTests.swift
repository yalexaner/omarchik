import Foundation
import Testing

@testable import Omarchik

struct ChatTurnPresentationTests {
    @Test func emptyOrWorkOnlyFinalFallsBackToLiveTextWithoutDuplicatingProse() {
        // Stripped empty finalMessage falls back to live.text.
        let emptyFinal = ChatMessage(role: "assistant", id: "f1", content: [], runId: "r1", stopReason: "aborted")
        let live = LiveTurnState(
            runId: "r1", phase: "done", text: "Streamed partial", activityBlocks: [], endState: .aborted)
        let turn = AssistantTurn(
            id: "run:r1", runId: "r1", workSteps: [], finalMessage: emptyFinal, liveState: live, summaryLabel: nil
        )
        #expect(AssistantTurnPresentation.visibleFinalBlocks(in: turn.finalMessage).isEmpty)
        #expect(AssistantTurnPresentation.fallbackProse(for: turn) == "Streamed partial")
        #expect(AssistantTurnPresentation.isAborted(turn) == true)

        // Non-empty finalMessage suppresses fallbackProse (no duplication) while still showing Stopped for aborted.
        let partialFinal = ChatMessage(
            role: "assistant", id: "f2", content: [.text("Persisted partial")], runId: "r2", stopReason: "aborted"
        )
        let turnWithFinal = AssistantTurn(
            id: "run:r2", runId: "r2", workSteps: [], finalMessage: partialFinal, liveState: live, summaryLabel: nil
        )
        #expect(AssistantTurnPresentation.visibleFinalBlocks(in: turnWithFinal.finalMessage).count == 1)
        #expect(AssistantTurnPresentation.fallbackProse(for: turnWithFinal) == nil)
        #expect(AssistantTurnPresentation.isAborted(turnWithFinal) == true)

        // Image-only aborted finalMessage still allows fallbackProse alongside the image.
        let imageOnlyFinal = ChatMessage(
            role: "assistant", id: "f-img", content: [.remoteImage("media://inbound/a.png")],
            runId: "r-img", stopReason: "aborted"
        )
        let turnImageOnly = AssistantTurn(
            id: "run:r-img", runId: "r-img", workSteps: [], finalMessage: imageOnlyFinal, liveState: live,
            summaryLabel: nil
        )
        #expect(AssistantTurnPresentation.visibleFinalBlocks(in: turnImageOnly.finalMessage).count == 1)
        #expect(AssistantTurnPresentation.fallbackProse(for: turnImageOnly) == "Streamed partial")

        // Persisted stopReason == "aborted" without liveState still reports isAborted == true.
        let persistedAborted = AssistantTurn(
            id: "run:r3", runId: "r3", workSteps: [], finalMessage: partialFinal, liveState: nil, summaryLabel: nil
        )
        #expect(AssistantTurnPresentation.isAborted(persistedAborted) == true)
    }

    @Test func whitespaceOnlyLiveThinkingIsIgnoredForExpandabilityAndSummary() {
        let live = LiveTurnState(
            runId: "r1", phase: "waiting_for_model", text: "",
            activityBlocks: [.thinking("   \n  ")], endState: nil
        )
        let turn = AssistantTurn(
            id: "run:r1", runId: "r1", workSteps: [], finalMessage: nil, liveState: live, summaryLabel: nil
        )
        #expect(AssistantTurnPresentation.visibleLiveActivity(in: live).isEmpty)
        #expect(AssistantTurnPresentation.canExpandLive(turn, live: live) == false)
        #expect(AssistantTurnPresentation.liveSummaryText(live) == "Waiting For Model")
    }

    @Test func liveActivityExcludesPersistedToolCallsWhileKeepingDistinctResults() {
        let steps: [TurnStep] = [.tool(id: "s1", kind: .call, callID: "c1", name: "search", detail: "q")]
        let live: [ChatBlock] = [
            .tool(kind: .call, callID: "c1", name: "search", detail: "q"),
            .tool(kind: .result, callID: "c1", name: "search", detail: "ok"),
            .tool(kind: .call, callID: "c2", name: "fetch", detail: "url"),
            .tool(kind: .call, callID: nil, name: "anon", detail: nil)
        ]
        let filtered = ChatTimelineBuilder.unmatchedLiveActivity(from: live, excluding: steps)
        #expect(filtered.count == 3)
        #expect(filtered[0] == .tool(kind: .result, callID: "c1", name: "search", detail: "ok"))
        #expect(filtered[1] == .tool(kind: .call, callID: "c2", name: "fetch", detail: "url"))
        #expect(filtered[2] == .tool(kind: .call, callID: nil, name: "anon", detail: nil))
    }

    @Test func historicalImageIdentityTracksMessageIDAcrossTransitionsAndReconnect() {
        let nilID = ChatImageAttachment(id: 0, content: .remote(source: "media://inbound/a.png", messageID: nil))
        let overlayID = ChatImageAttachment(id: 0, content: .remote(source: "media://inbound/a.png", messageID: "E"))
        let historyID = ChatImageAttachment(id: 0, content: .remote(source: "media://inbound/a.png", messageID: "H"))

        // Transitioning nil -> H or E -> H with the same source changes both Identity and LoadKey.
        #expect(nilID != historyID)
        #expect(overlayID != historyID)
        #expect(
            ChatImageTile.LoadKey(attachment: nilID, isConnected: true, attempt: 0)
                != ChatImageTile.LoadKey(attachment: historyID, isConnected: true, attempt: 0)
        )
        #expect(
            ChatImageTile.LoadKey(attachment: overlayID, isConnected: true, attempt: 0)
                != ChatImageTile.LoadKey(attachment: historyID, isConnected: true, attempt: 0)
        )

        // Reconnect for the same record keeps Identity equal while updating LoadKey.
        let offlineKey = ChatImageTile.LoadKey(attachment: historyID, isConnected: false, attempt: 0)
        let onlineKey = ChatImageTile.LoadKey(attachment: historyID, isConnected: true, attempt: 0)
        #expect(offlineKey.attachment == onlineKey.attachment)
        #expect(offlineKey != onlineKey)
    }
}
