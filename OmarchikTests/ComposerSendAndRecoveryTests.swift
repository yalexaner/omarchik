import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct ComposerSendAndRecoveryTests {
    @Test(.timeLimit(.minutes(1)))
    func admitSendRejectsPreStageAndSuppressesRecoveryWhenPriorAmbiguousDelivered() async throws {
        try await StoreHarness.withConnected { harness in
            let sessionKey = "s-admit"
            let overCapImages = (0..<9).map { _ in DraftImage(data: Self.samplePNGData(), origin: .file) }
            if case .rejected = harness.store.admitSend(
                text: "Too many", images: overCapImages, id: UUID(), to: sessionKey
            ) {
                #expect(harness.store.chat(sessionKey).localTurns.isEmpty)
                #expect(harness.store.chat(sessionKey).restorableDrafts.isEmpty)
            } else {
                Issue.record("Expected > 8 images admission rejection")
            }

            harness.store.setProbing(true)
            if case .rejected = harness.store.admitSend(text: "Probing", images: [], id: UUID(), to: sessionKey) {
                #expect(harness.store.chat(sessionKey).localTurns.isEmpty)
                #expect(harness.store.pendingLocalSendIntent == nil)
            } else {
                Issue.record("Expected probing admission rejection")
            }
            harness.store.setProbing(false)

            // Prior ambiguous retry proves delivered before pre-dispatch rollback -> suppresses recovery.
            let deliveredID = UUID()
            let runID = deliveredID.uuidString
            var prior = LocalUserTurn(draftID: runID, text: "Already delivered", imagePreviews: [])
            prior.state = .ambiguous
            var chat = harness.store.chat(sessionKey)
            chat.upsertLocalTurn(prior)
            harness.store.chats[sessionKey] = chat

            let badImage = DraftImage(data: Data(), origin: .file)
            let admitted: AdmittedSend
            switch harness.store.admitSend(
                text: "Already delivered", images: [badImage], id: deliveredID, to: sessionKey
            ) {
            case .admitted(let send): admitted = send
            default:
                Issue.record("Expected admitted send for prior ambiguous turn")
                return
            }
            // Simulate terminal arriving before rollback executes.
            harness.store.chats[sessionKey]?.messages.append(
                ChatMessage(
                    role: "assistant", id: "a-del", content: [.text("Done")], runId: runID, stopReason: "stop"
                )
            )
            await #expect(throws: Error.self) {
                try await harness.store.executeAdmittedSend(admitted)
            }
            let after = harness.store.chat(sessionKey)
            #expect(after.matchesCompletedRun(runID))
            #expect(after.restorableDrafts.isEmpty)
            #expect(after.error == nil)
            #expect(after.localTurns.first?.state == .accepted)
        }
    }

    @Test
    func tailCompletenessClassifiesMissingFlagsMessagesAndClockSkewAsInconclusive() throws {
        // 1) Missing hasMore + non-empty olderCursor -> .inconclusiveAmbiguous.
        var missingFlagChat = makeChatWithAmbiguousTurn(id: UUID(), text: "Missing flag", createdAtMs: 9_999_999_999)
        let missingFlagAttempt = try #require(missingFlagChat.localTurns.first?.attemptID)
        let missingFlagHistory = ChatHistory(
            messages: [ChatMessage(role: "user", id: "u-old", content: [.text("Old")], timestamp: 1_000)],
            kind: nil, deltaCursor: "d1", olderCursor: "cursor-1", hasMore: nil,
            windowReset: nil, nextOffset: nil, inFlightRun: nil
        )
        missingFlagChat.applyHistory(missingFlagHistory, ambiguousAttemptsAtRequest: [missingFlagAttempt])
        #expect(missingFlagChat.localTurns.isEmpty)
        #expect(missingFlagChat.restorableDrafts.first?.kind == .inconclusiveAmbiguous)

        // 2) Missing messages (nil) even with hasMore == false -> .inconclusiveAmbiguous.
        var missingMsgsChat = makeChatWithAmbiguousTurn(id: UUID(), text: "Missing messages", createdAtMs: 5_000)
        let missingMsgsAttempt = try #require(missingMsgsChat.localTurns.first?.attemptID)
        let missingMsgsHistory = ChatHistory(
            messages: nil, kind: nil, deltaCursor: "d1", olderCursor: nil, hasMore: false,
            windowReset: nil, nextOffset: nil, inFlightRun: nil
        )
        missingMsgsChat.applyHistory(missingMsgsHistory, ambiguousAttemptsAtRequest: [missingMsgsAttempt])
        #expect(missingMsgsChat.localTurns.isEmpty)
        #expect(missingMsgsChat.restorableDrafts.first?.kind == .inconclusiveAmbiguous)

        // 3) Truncated tail with skewed device clock -> .inconclusiveAmbiguous (zero clock trust).
        var skewedChat = makeChatWithAmbiguousTurn(id: UUID(), text: "Skewed clock", createdAtMs: 9_000_000_000_000)
        let skewedAttempt = try #require(skewedChat.localTurns.first?.attemptID)
        let truncatedHistory = ChatHistory(
            messages: [ChatMessage(role: "user", id: "u-srv", content: [.text("Server")], timestamp: 1_000)],
            kind: nil, deltaCursor: "d1", olderCursor: nil, hasMore: true,
            windowReset: nil, nextOffset: 40, inFlightRun: nil
        )
        skewedChat.applyHistory(truncatedHistory, ambiguousAttemptsAtRequest: [skewedAttempt])
        #expect(skewedChat.localTurns.isEmpty)
        #expect(skewedChat.restorableDrafts.first?.kind == .inconclusiveAmbiguous)

        // 4) Complete raw authoritative tail -> .unsent.
        let completeID = UUID()
        var completeChat = makeChatWithAmbiguousTurn(id: completeID, text: "Complete tail", createdAtMs: 1_000)
        let completeAttempt = try #require(completeChat.localTurns.first?.attemptID)
        let completeHistory = ChatHistory(
            messages: [], kind: nil, deltaCursor: "d1", olderCursor: nil, hasMore: false,
            windowReset: nil, nextOffset: nil, inFlightRun: nil
        )
        completeChat.applyHistory(completeHistory, ambiguousAttemptsAtRequest: [completeAttempt])
        #expect(completeChat.localTurns.isEmpty)
        #expect(completeChat.restorableDrafts.first?.kind == .unsent)
        #expect(completeChat.restorableDrafts.first?.draftID == completeID)
    }

    @Test(.timeLimit(.minutes(1)))
    func authTailPathCarriesRawCompletenessToClassifyTruncatedMissAsInconclusive() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s-auth-tail") }
            let initReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: initReq.id, payload: #"{"messages":[],"deltaCursor":"d0"}"#)
            await openTask.value

            let ambigID = UUID()
            let sendTask = Task {
                try await harness.store.send(text: "AuthTail truncated", images: [], id: ambigID, to: "s-auth-tail")
            }
            _ = try await harness.nextRequest(method: "chat.send")
            sendTask.cancel()
            _ = try await sendTask.value

            let deltaReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: deltaReq.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d1"}"#)
            let authTailReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: authTailReq.id, payload: #"{"messages":[],"hasMore":true,"olderCursor":"c2"}"#)
            try await harness.waitUntil { !harness.store.chat("s-auth-tail").loading }
            let queued = try #require(harness.store.chat("s-auth-tail").restorableDrafts.first)
            #expect(queued.draftID == ambigID && queued.kind == .inconclusiveAmbiguous)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func inconclusiveAmbiguousRetryPreservesStatusOnPreDispatchFailureAndAutoRetiresOnEcho() async throws {
        try await StoreHarness.withConnected { harness in
            let session = ChatSession(key: "s-inc", title: "Inconclusive")
            let draftID = UUID()
            let badImage = DraftImage(data: Data(), origin: .paste)
            var chat = harness.store.chat(session.key)
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: draftID, text: "Unconfirmed send", images: [badImage],
                    kind: .inconclusiveAmbiguous, errorMessage: "Unconfirmed"
                )
            )
            harness.store.chats[session.key] = chat

            // Empty editable composer MUST NOT auto-claim .inconclusiveAmbiguous; exposes explicit immutable Retry.
            let voice = try DictationTestHarness(
                permission: .granted, connectionVersion: harness.store.connectionVersion)
            defer { voice.cleanup() }
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            try await Task.sleep(for: .milliseconds(30))
            #expect(hosted.findComposerTextView()?.text.isEmpty == true)
            #expect(harness.store.chat(session.key).restorableDrafts.count == 1)
            #expect(hosted.isButtonEnabled(accessibilityLabel: "Retry unconfirmed message"))

            // Pre-dispatch retry failure retains original UUID and .inconclusiveAmbiguous status.
            #expect(hosted.tapButton(accessibilityLabel: "Retry unconfirmed message"))
            try await TranscriptTestHost.waitUntil {
                !harness.store.chat(session.key).sending
                    && harness.store.chat(session.key).restorableDrafts.first?.draftID == draftID
            }
            let afterFailure = try #require(harness.store.chat(session.key).restorableDrafts.first)
            #expect(afterFailure.kind == .inconclusiveAmbiguous)
            #expect(afterFailure.text == "Unconfirmed send")
            #expect(afterFailure.images == [badImage])
            #expect(hosted.findComposerTextView()?.text.isEmpty == true)

            // Late keyed user echo arrives in chat.history -> automatically retires .inconclusiveAmbiguous draft.
            let refreshTask = Task { await harness.store.refreshHistory(session.key) }
            let histReq = try await harness.nextRequest(method: "chat.history")
            let keyedUser =
                #"{"role":"user","id":"u-late","idempotencyKey":"\#(draftID.uuidString):user","#
                + #""content":[{"type":"text","text":"Unconfirmed send"}]}"#
            harness.replyJSON(
                id: histReq.id, payload: #"{"messages":[\#(keyedUser)],"hasMore":false,"deltaCursor":"d1"}"#
            )
            await refreshTask.value
            #expect(harness.store.chat(session.key).restorableDrafts.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func lateCompletionAndEncodeErrorAfterResetChatsNeverRecreateRestorableDrafts() async throws {
        try await StoreHarness.withConnected { harness in
            let draft1 = UUID()
            let admitted1: AdmittedSend
            switch harness.store.admitSend(text: "In flight wire", images: [], id: draft1, to: "s-reset") {
            case .admitted(let send): admitted1 = send
            default:
                Issue.record("Expected admission")
                return
            }
            let task1 = Task { try await harness.store.executeAdmittedSend(admitted1) }
            let req1 = try await harness.nextRequest(method: "chat.send")
            harness.store.resetChats()
            harness.replyError(id: req1.id, code: "REJECTED")
            #expect(try await task1.value == .staleConnection)
            #expect(harness.store.chats["s-reset"] == nil)
            #expect(harness.store.chat("s-reset").restorableDrafts.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func twoUnclaimedRecoveriesSurviveBackAndReenterWithoutOverwriteOrImageOverflow() async throws {
        try await StoreHarness.withConnected { harness in
            let session = ChatSession(key: "s-multi-rec", title: "Multi")
            let incID = UUID()
            let unsent1ID = UUID()
            let unsent2ID = UUID()
            let fiveImages = (0..<5).map { _ in DraftImage(data: Self.samplePNGData(), origin: .file) }
            let fourImages = (0..<4).map { _ in DraftImage(data: Self.samplePNGData(), origin: .paste) }

            // Simulate two unclaimed recoveries accumulating while navigated away (+ one inconclusive).
            var chat = harness.store.chat(session.key)
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: incID, text: "Inconclusive one", images: [],
                    kind: .inconclusiveAmbiguous, errorMessage: nil
                )
            )
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: unsent1ID, text: "First unsent", images: fiveImages,
                    kind: .unsent, errorMessage: "Rejected 1"
                )
            )
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: unsent2ID, text: "Second unsent", images: fourImages,
                    kind: .unsent, errorMessage: "Rejected 2"
                )
            )
            harness.store.chats[session.key] = chat

            // Re-enter ChatView: first .unsent auto-claims into empty composer; inconclusive + 2nd unsent stay queued.
            let voice = try DictationTestHarness(
                permission: .granted, connectionVersion: harness.store.connectionVersion)
            defer { voice.cleanup() }
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            try await TranscriptTestHost.waitUntil { hosted.findComposerTextView()?.text == "First unsent" }

            let remaining = harness.store.chat(session.key).restorableDrafts
            #expect(remaining.map(\.draftID) == [incID, unsent2ID])

            // Merging 4 images into 5 images exceeds maximumDraftImages (8) -> refuses without dropping or trapping.
            let mergeResult = ChatComposerDraftMerge.merge(
                remaining[1], into: "First unsent", images: fiveImages, selectionUTF16: nil
            )
            #expect(mergeResult == .imageLimitExceeded)
            #expect(hosted.tapButton(accessibilityLabel: "Restore unsent message"))
            #expect(harness.store.chat(session.key).restorableDrafts.map(\.draftID) == [incID, unsent2ID])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func delayedAckTallComposerAnimatedSendObservesPreSendAnchorAndImmediateCollapse() async throws {
        try await StoreHarness.withConnected { harness in
            let session = ChatSession(key: "s-delayed-ack", title: "Delayed ACK")
            let (hosted, controller) = try await openTallTurnTwoChat(session: session, harness: harness)
            defer { hosted.tearDown() }
            let listView = try #require(controller.collectionView)

            let restingInset = controller.lastComposerInset
            hosted.host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 538)
            hosted.host.view.layoutIfNeeded()
            listView.layoutIfNeeded()

            let textView = try #require(hosted.findComposerTextView())
            #expect(textView.becomeFirstResponder() && textView.isFirstResponder)
            textView.text = (1...8).map { "Tall draft line \($0) expanding past 132 pt." }.joined(separator: "\n")
            textView.delegate?.textViewDidChange?(textView)
            try await TranscriptTestHost.waitUntil {
                controller.lastComposerInset > restingInset + 80
                    && hosted.isButtonEnabled(accessibilityLabel: "Send")
            }

            var observedOffsets: [CGFloat] = []
            let observer = listView.observe(\.contentOffset, options: [.new]) { _, change in
                MainActor.assumeIsolated { if let point = change.newValue { observedOffsets.append(point.y) } }
            }
            defer { observer.invalidate() }

            #expect(hosted.tapButton(accessibilityLabel: "Send"))
            let delayedReq = try await harness.nextRequest(method: "chat.send")

            try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true) {
                !textView.isFirstResponder && textView.text.isEmpty
                    && abs(controller.lastComposerInset - restingInset) <= 1.0
                    && controller.lastItemIDs.count == 4 && controller.sendAnchor != nil
            }
            let userRowID = try #require(controller.sendAnchor?.rowID)
            let preAckTop = try TranscriptTestHost.rowTopOffset(
                rowID: userRowID, scope: controller.lastScopeKey, in: controller
            )
            #expect(abs(preAckTop - 12) <= 2.0 && controller.bottomReserveInset > 0 && !observedOffsets.isEmpty)

            harness.replyJSON(id: delayedReq.id, payload: #"{"runId":"run-delayed"}"#)
            try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true) {
                !harness.store.chat(session.key).sending
            }
            for height: CGFloat in [690, 844] {
                hosted.host.view.frame = CGRect(x: 0, y: 0, width: 390, height: height)
                hosted.host.view.setNeedsLayout()
                hosted.host.view.layoutIfNeeded()
                listView.layoutIfNeeded()
                let top = try TranscriptTestHost.rowTopOffset(
                    rowID: userRowID, scope: controller.lastScopeKey, in: controller
                )
                #expect(abs(top - 12) <= 2.0)
            }
        }
    }

    private func openTallTurnTwoChat(
        session: ChatSession, harness: StoreHarness
    ) async throws -> (VoiceHostedChat, ChatTranscriptViewController) {
        let escapedReply = (1...8)
            .map { "Turn one line \($0) pushing Turn 2 below top." }
            .joined(separator: "\\n")
        let initial = [
            #"{"id":"u1","role":"user","content":[{"type":"text","text":"First prompt"}]}"#,
            #"{"id":"a1","role":"assistant","runId":"r1","stopReason":"stop","#
                + #""content":[{"type":"text","text":"\#(escapedReply)"}]}"#
        ]
        let host = UIHostingController(
            rootView: AnyView(
                NavigationStack {
                    ChatView(session: session, store: harness.store, diagnostics: SilentDiagnostics())
                }
            )
        )
        let window = TranscriptTestHost.attachToWindow(
            host, frame: CGRect(x: 0, y: 0, width: 390, height: 844), makeKey: true
        )
        let hosted = VoiceHostedChat(host: host, window: window)
        let openReq = try await harness.nextRequest(method: "chat.history")
        harness.replyHistory(id: openReq.id, messages: "[\(initial.joined(separator: ","))]")
        try await TranscriptTestHost.waitUntil {
            guard let ctrl = hosted.findTranscriptController() else { return false }
            return ctrl.hasMeasuredComposerInset && ctrl.lastComposerInset > 40
                && ctrl.lastItemIDs.count == 2 && !ctrl.isApplyingSnapshot
                && ctrl.scrollState.operation == .idle && hosted.findComposerTextView() != nil
        }
        let controller = try #require(hosted.findTranscriptController())
        controller.keyboardNotificationCenter = NotificationCenter()
        controller.startKeyboardObservation()
        (
            controller.keyboardState.currentOverlap, controller.keyboardState.targetOverlap,
            controller.keyboardState.isTransitioning
        ) = (0, 0, false)
        return (hosted, controller)
    }

    private func makeChatWithAmbiguousTurn(id: UUID, text: String, createdAtMs: Double) -> Chat {
        var chat = Chat()
        var turn = LocalUserTurn(
            draftID: id.uuidString, text: text, imagePreviews: [], createdAtMs: createdAtMs
        )
        turn.state = .ambiguous
        chat.upsertLocalTurn(turn)
        return chat
    }

    private static func samplePNGData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData {
            UIColor.systemBlue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }
}
