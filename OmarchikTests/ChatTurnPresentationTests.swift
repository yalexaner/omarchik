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

    @Test func liveStatusProgressesFromPreparingThroughPhasesWorkingAndWriting() {
        var reply = StreamingReply(id: "r1")
        #expect(reply.phase.isEmpty)
        #expect(AssistantTurnPresentation.liveSummaryText(reply.liveTurnState(activeOnly: true)) == "Preparing…")
        reply.phase = "preparing_workspace"
        #expect(
            AssistantTurnPresentation.liveSummaryText(reply.liveTurnState(activeOnly: true)) == "Preparing Workspace")
        let firstDelta = ChatEvent(
            sessionKey: "s", runId: "r1", seq: 1, state: .delta, phase: nil, deltaText: "Checking...",
            errorMessage: nil, stopReason: nil, replace: nil, message: nil
        )
        reply.apply(firstDelta)
        #expect(AssistantTurnPresentation.liveSummaryText(reply.liveTurnState(activeOnly: true)) == "Writing…")
        let clearDelta = ChatEvent(
            sessionKey: "s", runId: "r1", seq: 2, state: .delta, phase: nil, deltaText: "",
            errorMessage: nil, stopReason: nil, replace: true, message: nil
        )
        reply.apply(clearDelta)
        #expect(reply.stepRevision == 0 && reply.pendingClearedStep == "Checking...")
        #expect(reply.liveTurnState(activeOnly: true).hasPendingClearedStep)
        #expect(AssistantTurnPresentation.liveSummaryText(reply.liveTurnState(activeOnly: true)) == "Checking...")
        let toolLive = LiveTurnState(
            runId: "r1", phase: "starting_model", text: "Draft",
            activityBlocks: [.tool(kind: .call, callID: "c1", name: "grep", detail: nil)],
            endState: nil, replaceRevision: 1, stepRevision: 1
        )
        #expect(AssistantTurnPresentation.liveSummaryText(toolLive) == "Using grep…")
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

    @Test func operationalNoticeDecodingAndPositiveVariants() throws {
        let noticeJSON = """
            {"role":"assistant","id":"bb56","provider":"openclaw","model":"delivery-mirror","stopReason":"stop",
            "openclawDeliveryMirror":{"kind":"model-fallback","fromModel":"google/gemini-4-neon",
            "toModel":"openai/gpt-6.3-astra","reason":"auth"},
            "idempotencyKey":"model-fallback:abc","__openclaw":{"runId":"r1"},
            "content":[{"type":"text","text":"Model switched."}]}
            """
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(noticeJSON.utf8))
        #expect(decoded.provider == "openclaw" && decoded.model == "delivery-mirror")
        #expect(decoded.deliveryMirror?.kind == "model-fallback")
        #expect(decoded.deliveryMirror?.fromModel == "google/gemini-4-neon")
        #expect(decoded.deliveryMirror?.toModel == "openai/gpt-6.3-astra")
        #expect(decoded.deliveryMirror?.reason == "auth")
        #expect(decoded.isOperationalNotice == true)
        #expect(decoded.isAuthoritativeTerminal(for: .final) == false)
        #expect(Chat.isTerminalAssistant(decoded) == false)

        let roundTripped = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(decoded))
        #expect(roundTripped == decoded)
        let replaced = decoded.replacingContent([.text("Updated")])
        #expect(replaced.provider == "openclaw" && replaced.model == "delivery-mirror")
        #expect(replaced.deliveryMirror == decoded.deliveryMirror)

        let positiveMirrors: [DeliveryMirror] = [
            DeliveryMirror(kind: "model-fallback", phase: "retry"),
            DeliveryMirror(kind: "model-fallback", phase: "restored"),
            DeliveryMirror(kind: "plugin-notice"),
            DeliveryMirror(kind: "message-tool-source-reply", final: false),
            DeliveryMirror(kind: "message-tool-source-reply", final: nil)
        ]
        for mirror in positiveMirrors {
            let notice = ChatMessage(
                role: "assistant", content: [.text("Notice")], stopReason: "stop", deliveryMirror: mirror
            )
            #expect(notice.isOperationalNotice == true)
            #expect(notice.isAuthoritativeTerminal(for: .final) == false)
        }
    }

    @Test func operationalNoticeLegacyKeysAndNegativeControls() {
        let legacyKeys = [
            "model-fallback:1", "model-fallback-restored:1", "skill-workshop-notice:1",
            "main-session-restart-recovery:pending-final:1", "restart-sentinel-notice:1",
            "update-run-finished:1", "media-completion-retained:r1", "handoff:undelivered"
        ]
        for key in legacyKeys {
            let legacy = ChatMessage(
                role: "assistant", content: [.text("Legacy")], idempotencyKey: key,
                stopReason: "stop", provider: "openclaw", model: "delivery-mirror"
            )
            #expect(legacy.isOperationalNotice == true)
            #expect(legacy.isAuthoritativeTerminal(for: .final) == false)
        }

        func makeReply(
            role: String = "assistant", key: String? = nil, model: String = "delivery-mirror",
            mirror: DeliveryMirror? = nil
        ) -> ChatMessage {
            ChatMessage(
                role: role, content: [.text("Real")], idempotencyKey: key, stopReason: "stop",
                provider: "openclaw", model: model, deliveryMirror: mirror
            )
        }
        let realReplies: [ChatMessage] = [
            makeReply(mirror: DeliveryMirror(kind: "channel-final")),
            makeReply(mirror: DeliveryMirror(kind: "message-tool-source-reply", final: true)),
            makeReply(model: "command"),
            makeReply(model: "automation-result"),
            makeReply(model: "gateway-injected"),
            makeReply(key: "plugin-command-schedule:42"),
            makeReply(role: "user", mirror: DeliveryMirror(kind: "model-fallback"))
        ]
        for reply in realReplies {
            #expect(reply.isOperationalNotice == false)
            if reply.role == "assistant" {
                #expect(reply.isAuthoritativeTerminal(for: .final) == true)
            }
        }
    }

    @Test func modelFallbackNoticeSurfacesOutsideWorkTrailAndPreservesFinalReply() {
        let user = ChatMessage(
            role: "user", id: "u1", content: [.text("Hi")], timestamp: 1_000, idempotencyKey: "r1:user"
        )
        let tool = ChatMessage(
            role: "assistant", id: "t1", content: [.tool(kind: .call, callID: "c1", name: "web", detail: nil)],
            runId: "r1", stopReason: "toolUse"
        )
        let seq9 = ChatMessage(
            role: "assistant", id: "seq9", content: [.text("Real reply")],
            runId: "r1", recordTimestampMs: 4_000, stopReason: "stop", provider: "openai", model: "gpt-6.3-astra"
        )
        let seq10 = ChatMessage(
            role: "assistant", id: "seq10", content: [.text("Model switched from A to B (auth).")],
            idempotencyKey: "model-fallback:1", runId: "r1", recordTimestampMs: 4_160, stopReason: "stop",
            provider: "openclaw", model: "delivery-mirror",
            deliveryMirror: DeliveryMirror(kind: "model-fallback", fromModel: "A", toModel: "B", reason: "auth")
        )
        let items = ChatTimelineBuilder.build(messages: [user, tool, seq9, seq10])
        #expect(items.count == 2)
        guard case .assistantTurn(let turn) = items[1] else {
            Issue.record("Expected assistant turn")
            return
        }
        #expect(turn.finalMessage?.id == "seq9")
        #expect(turn.workSteps.count == 1)
        #expect(turn.summaryLabel == "Worked for 3s")
        #expect(turn.notices == [seq10])

        let noWorkItems = ChatTimelineBuilder.build(messages: [user, seq9, seq10])
        guard case .assistantTurn(let plainTurn) = noWorkItems[1] else {
            Issue.record("Expected plain assistant turn")
            return
        }
        #expect(plainTurn.finalMessage?.id == "seq9")
        #expect(plainTurn.workSteps.isEmpty)
        #expect(plainTurn.summaryLabel == nil)
        #expect(plainTurn.notices == [seq10])
    }

    @Test func interleavedOrphanAndRunlessNoticesKeepTurnIdentityAndPrecedingUser() {
        let user1 = ChatMessage(role: "user", id: "u1", content: [.text("One")], timestamp: 1_000)
        let ans1 = ChatMessage(role: "assistant", id: "a1", content: [.text("Ans 1")], runId: "r1", stopReason: "stop")
        let user2 = ChatMessage(role: "user", id: "u2", content: [.text("Two")], timestamp: 10_000)
        let r1LateNotice = ChatMessage(
            role: "assistant", id: "n-r1", content: [.text("Switched r1")], runId: "r1", stopReason: "stop",
            deliveryMirror: DeliveryMirror(kind: "model-fallback")
        )
        let orphanNotice = ChatMessage(
            role: "assistant", id: "n-orphan", content: [.text("Orphan")], runId: "r-missing", stopReason: "stop",
            deliveryMirror: DeliveryMirror(kind: "plugin-notice")
        )
        let tool2 = ChatMessage(
            role: "assistant", id: "t2", content: [.thinking("plan")], runId: "r2", stopReason: "toolUse"
        )
        let ans2 = ChatMessage(
            role: "assistant", id: "a2", content: [.text("Ans 2")],
            runId: "r2", recordTimestampMs: 15_000, stopReason: "stop"
        )
        let runlessNotice = ChatMessage(
            role: "assistant", id: "n-cron", content: [.text("Cron finished")], stopReason: "stop",
            deliveryMirror: DeliveryMirror(kind: "plugin-notice")
        )

        let items = ChatTimelineBuilder.build(
            messages: [user1, ans1, user2, r1LateNotice, orphanNotice, tool2, ans2, runlessNotice]
        )
        #expect(items.count == 6)
        guard case .assistantTurn(let turn1) = items[1],
            case .standalone(_, let standaloneOrphan) = items[3],
            case .assistantTurn(let turn2) = items[4],
            case .standalone(_, let standaloneCron) = items[5]
        else {
            Issue.record("Unexpected item layout: \(items)")
            return
        }
        #expect(turn1.id == "run:r1")
        #expect(turn1.notices == [r1LateNotice])
        #expect(standaloneOrphan.id == "n-orphan")
        #expect(turn2.id == "run:r2")
        #expect(turn2.summaryLabel == "Worked for 5s")
        #expect(standaloneCron.id == "n-cron")
    }

    @MainActor
    @Test func patchLiveRowPreservesNoticesAndMergeOverlayPreservesMetadata() {
        let user = ChatMessage(role: "user", id: "u1", content: [.text("Hi")])
        let notice = ChatMessage(
            role: "assistant", id: "n1", content: [.text("Retried")], runId: "r1", stopReason: "stop",
            provider: "openclaw", model: "delivery-mirror",
            deliveryMirror: DeliveryMirror(kind: "model-fallback", phase: "retry")
        )
        let tool = ChatMessage(
            role: "assistant", id: "t1", content: [.thinking("check")], runId: "r1", stopReason: "toolUse"
        )
        var chat = Chat()
        chat.messages = [user, tool, notice]
        var live = StreamingReply(id: "r1")
        live.text = "Hello"
        chat.run = live

        let uiState = ChatTranscriptUIState()
        let ids = uiState.syncTimeline(scopeKey: "s1", chat: chat, isConnected: true)
        #expect(uiState.structuralBuildCount == 1)
        chat.run?.text = "Hello world"
        _ = uiState.syncTimeline(scopeKey: "s1", chat: chat, isConnected: true)
        #expect(uiState.structuralBuildCount == 1)
        if let turnID = ids.last, case .assistantTurn(let turn) = uiState.box(for: turnID)?.item {
            #expect(turn.liveState?.text == "Hello world")
            #expect(turn.notices == [notice])
        } else {
            Issue.record("Expected patched live assistant turn")
        }

        let overlay = ChatMessage(
            role: "assistant", id: "ov1", content: [.text("Prose")],
            provider: "openai", model: "gpt-6.3-astra", deliveryMirror: DeliveryMirror(kind: "channel-final")
        )
        let historyRow = ChatMessage(role: "assistant", id: "h1", content: [.remoteImage("media://a.png")])
        let merged = ChatTimelineBuilder.mergeOverlayFinal(overlay, into: historyRow).message
        #expect(merged.provider == "openai" && merged.model == "gpt-6.3-astra")
        #expect(merged.deliveryMirror == DeliveryMirror(kind: "channel-final"))
    }

    @MainActor
    @Test func userBubbleAndDisclosureStateTransitionsAndCallbackDefaults() throws {
        let uiState = ChatTranscriptUIState()
        let user = ChatMessage(role: "user", id: "u1", content: [.text("Long prompt\nLine 2\nLine 3\nLine 4\nLine 5")])
        let tool = ChatMessage(
            role: "assistant", id: "t1", content: [.tool(kind: .call, callID: "c1", name: "web", detail: "query")],
            runId: "r1", stopReason: "toolUse"
        )
        let reply = ChatMessage(role: "assistant", id: "a1", content: [.text("Done")], runId: "r1", stopReason: "stop")
        var chat = Chat()
        chat.messages = [user, tool, reply]
        let ids = uiState.syncTimeline(scopeKey: "s1", chat: chat, isConnected: true)
        let userID = ids[0]
        let turnID = ids[1]
        let toolKey = try #require(
            ChatTurnWorkKeys.toolKey(
                rowID: turnID, kind: .call, callID: "c1", name: "web", fallback: "s1"
            )
        )

        #expect(!uiState.isUserBubbleExpanded(rowID: userID))
        uiState.toggleUserBubbleExpanded(rowID: userID)
        #expect(uiState.isUserBubbleExpanded(rowID: userID))
        uiState.toggleUserBubbleExpanded(rowID: userID)
        #expect(!uiState.isUserBubbleExpanded(rowID: userID))

        uiState.toggleCompletedExpanded(turnID: turnID)
        #expect(uiState.isCompletedExpanded(turnID: turnID))
        uiState.toggleToolExpanded(key: toolKey)
        #expect(uiState.isToolExpanded(key: toolKey))
    }

    @Test func resolveFinalIgnoresOperationalNoticeOverlay() {
        let notice = ChatMessage(
            role: "assistant", id: "n1", content: [.text("Model switched.")],
            runId: "r1", stopReason: "stop", provider: "openclaw", model: "delivery-mirror",
            deliveryMirror: DeliveryMirror(kind: "model-fallback")
        )
        let realReply = ChatMessage(
            role: "assistant", id: "a1", content: [.text("Real answer")], runId: "r1", stopReason: "stop"
        )
        let withoutHistory = ChatTimelineBuilder.resolveFinal(rows: [], historyFinal: nil, overlayFinal: notice)
        #expect(withoutHistory.finalIndex == nil && withoutHistory.rawFinal == nil)

        let withHistory = ChatTimelineBuilder.resolveFinal(rows: [realReply], historyFinal: 0, overlayFinal: notice)
        #expect(withHistory.finalIndex == 0 && withHistory.rawFinal?.id == "a1")
    }

    @MainActor
    @Test(arguments: [false, true])
    func whitespaceOnlyDeltaAfterEmptyReplaceKeepsStepStaged(isReplace: Bool) throws {
        var reply = StreamingReply(id: "r")
        reply.apply(TranscriptTestHost.makeDeltaEvent("r", seq: 1, text: "Answer"))
        reply.apply(TranscriptTestHost.makeDeltaEvent("r", seq: 2, text: "", replace: true))
        let blank = isReplace ? " \n" : "\n"
        reply.apply(TranscriptTestHost.makeDeltaEvent("r", seq: 3, text: blank, replace: isReplace ? true : nil))
        #expect(reply.stepRevision == 0 && reply.clearedPreambles.isEmpty)
        #expect(reply.pendingClearedStep == "Answer" && reply.projectedLiveText.isEmpty && reply.text == blank)
        let msg = ChatMessage(role: "assistant", id: "a", content: [.text("Answer")], runId: "r", stopReason: "stop")
        reply.apply(TranscriptTestHost.makeFinalEvent("r", seq: 4, message: msg))
        let items = ChatTimelineBuilder.build(messages: [], finishedReplies: [PendingReply(reply: reply)])
        guard case .assistantTurn(let turn) = items.first else { throw GatewayError.invalidResponse }
        #expect(turn.workSteps.isEmpty && turn.summaryLabel == nil && turn.finalMessage?.content == [.text("Answer")])
    }
}
