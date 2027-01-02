import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct RestorableDraftQueueTests {
    @Test
    func recoveryQueuePreservesMoreThanEightEntriesInOrderWithPayloads() {
        var chat = Chat()
        let expected: [RestorableDraft] = (0..<10).map { idx in
            let image = DraftImage(data: Data([UInt8(idx), 0xAA]), origin: idx.isMultiple(of: 2) ? .file : .paste)
            return RestorableDraft(
                draftID: UUID(),
                text: "Queued draft \(idx)",
                images: [image],
                kind: idx.isMultiple(of: 3) ? .inconclusiveAmbiguous : .unsent,
                errorMessage: "Error \(idx)"
            )
        }
        for draft in expected {
            chat.enqueueRestorableDraft(draft)
        }
        #expect(chat.restorableDrafts.count == 10)
        #expect(chat.restorableDrafts == expected)
    }

    @Test(.timeLimit(.minutes(1)))
    func staleRecoveryRetryAfterLateKeyedUserEchoWithoutTerminalIsIgnored() async throws {
        try await StoreHarness.withConnected { harness in
            let session = ChatSession(key: "s-stale-retry", title: "Stale Retry")
            let draftID = UUID()
            let image = DraftImage(data: Self.samplePNGData(), origin: .paste)
            var chat = harness.store.chat(session.key)
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: draftID, text: "Delivered without terminal yet", images: [image],
                    kind: .inconclusiveAmbiguous, errorMessage: "Unconfirmed"
                )
            )
            harness.store.chats[session.key] = chat

            // Mount composer while .inconclusiveAmbiguous Retry button is visible, and hold a strong UIButton ref.
            let voice = try DictationTestHarness(
                permission: .granted, connectionVersion: harness.store.connectionVersion
            )
            defer { voice.cleanup() }
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            try await TranscriptTestHost.waitUntil {
                hosted.isButtonEnabled(accessibilityLabel: "Retry unconfirmed message")
            }
            let staleRetryButton = try #require(
                findButton(labeled: "Retry unconfirmed message", in: hosted.host.view)
            )

            // Late keyed user echo arrives with NO assistant terminal event -> retires queue entry.
            let refreshTask = Task { await harness.store.refreshHistory(session.key) }
            let histReq = try await harness.nextRequest(method: "chat.history")
            let keyedUser =
                #"{"role":"user","id":"u-echo-only","idempotencyKey":"\#(draftID.uuidString):user","#
                + #""content":[{"type":"text","text":"Delivered without terminal yet"}]}"#
            harness.replyJSON(
                id: histReq.id, payload: #"{"messages":[\#(keyedUser)],"hasMore":false,"deltaCursor":"d1"}"#
            )
            await refreshTask.value
            #expect(harness.store.chat(session.key).restorableDrafts.isEmpty)
            #expect(!harness.store.chat(session.key).matchesCompletedRun(draftID.uuidString))
            #expect(!harness.store.chat(session.key).hasProvenTerminal(for: draftID.uuidString))

            // Firing the stale UI Retry action AND direct store retry must NOT admit or dispatch chat.send.
            staleRetryButton.sendActions(for: .primaryActionTriggered)
            if case .alreadyDelivered = harness.store.admitInconclusiveRecoveryRetry(
                draftID: draftID, to: session.key
            ) {
                // Expected.
            } else {
                Issue.record("Expected stale recovery retry to be ignored as alreadyDelivered")
            }
            try await Task.sleep(for: .milliseconds(30))
            #expect(harness.store.chat(session.key).localTurns.isEmpty)
            #expect(!harness.store.chat(session.key).sending)
            #expect(harness.store.chat(session.key).restorableDrafts.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func dedicatedRecoveryRetryUsesLiveQueuedImmutablePayloadAndPreservesQueueOnSyncReject() async throws {
        try await StoreHarness.withConnected { harness in
            let sessionKey = "s-live-queued"
            let draftID = UUID()
            let liveImage = DraftImage(data: Self.samplePNGData(), origin: .file)
            var chat = harness.store.chat(sessionKey)
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: draftID, text: "Live queued payload", images: [liveImage],
                    kind: .inconclusiveAmbiguous, errorMessage: "Unconfirmed"
                )
            )
            harness.store.chats[sessionKey] = chat

            // Synchronous rejection (probing) must keep the live queued entry intact.
            harness.store.setProbing(true)
            if case .rejected = harness.store.admitInconclusiveRecoveryRetry(draftID: draftID, to: sessionKey) {
                #expect(harness.store.chat(sessionKey).restorableDrafts.map(\.draftID) == [draftID])
            } else {
                Issue.record("Expected synchronous rejection while probing")
            }
            harness.store.setProbing(false)

            // Valid retry admits the exact live queued payload & original UUID and dispatches cleanly.
            let admitted: AdmittedSend
            switch harness.store.admitInconclusiveRecoveryRetry(draftID: draftID, to: sessionKey) {
            case .admitted(let send): admitted = send
            default:
                Issue.record("Expected admitted live queued retry")
                return
            }
            #expect(admitted.draftID == draftID && admitted.text == "Live queued payload")
            #expect(admitted.images == [liveImage] && admitted.recoveryKind == .inconclusiveAmbiguous)

            let sendTask = Task { try await harness.store.executeAdmittedSend(admitted) }
            let sendReq = try await harness.nextRequest(method: "chat.send")
            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"r-recovered"}"#)
            #expect(try await sendTask.value == .accepted)
            #expect(harness.store.chat(sessionKey).restorableDrafts.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func keyedUserEchoArrivingDuringRetryPreparationSuppressesRedundantSend() async throws {
        try await StoreHarness.withConnected { harness in
            let sessionKey = "s-retry-echo"
            let draftID = UUID()
            let image = DraftImage(data: Self.samplePNGData(), origin: .paste)
            var chat = harness.store.chat(sessionKey)
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: draftID, text: "Retry photo prompt", images: [image],
                    kind: .inconclusiveAmbiguous, errorMessage: "Unconfirmed"
                )
            )
            harness.store.chats[sessionKey] = chat

            let admitted: AdmittedSend
            switch harness.store.admitInconclusiveRecoveryRetry(draftID: draftID, to: sessionKey) {
            case .admitted(let send): admitted = send
            default:
                Issue.record("Expected admitted inconclusive retry")
                return
            }

            // Keyed user echo arrives before dispatch without an assistant terminal.
            var updated = harness.store.chat(sessionKey)
            updated.applyHistory(
                ChatHistory(
                    messages: [
                        ChatMessage(
                            role: "user", id: "u-echo", content: [.text("Retry photo prompt")],
                            idempotencyKey: "\(draftID.uuidString):user"
                        )
                    ],
                    kind: nil, deltaCursor: nil, olderCursor: nil, hasMore: false,
                    windowReset: nil, nextOffset: nil, inFlightRun: nil
                )
            )
            harness.store.chats[sessionKey] = updated

            var dispatchedSends = 0
            let watcher = Task {
                if let unexpected = try? await harness.nextRequest(method: "chat.send") {
                    dispatchedSends += 1
                    harness.replyJSON(id: unexpected.id, payload: #"{"runId":"r-spurious"}"#)
                }
            }
            defer { watcher.cancel() }

            let outcome = try await harness.store.executeAdmittedSend(admitted)
            watcher.cancel()
            #expect(outcome == .accepted)
            #expect(dispatchedSends == 0)
            #expect(harness.store.chat(sessionKey).run == nil)
            #expect(harness.store.chat(sessionKey).restorableDrafts.isEmpty)
            #expect(!harness.store.chat(sessionKey).sending)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func auxiliaryTailRetiresQueuedInconclusiveRecoveryDuringOtherActiveRun() async throws {
        try await StoreHarness.withConnected { harness in
            let sessionKey = "s-aux-tail-retire"
            let draftID = UUID()
            var chat = harness.store.chat(sessionKey)
            chat.deltaCursor = "d1"
            chat.run = StreamingReply(id: "r-other")
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: draftID, text: "Queued ambiguous prompt", images: [],
                    kind: .inconclusiveAmbiguous, errorMessage: "Unconfirmed"
                )
            )
            harness.store.chats[sessionKey] = chat

            let refreshTask = Task { await harness.store.refreshHistory(sessionKey) }
            let deltaReq = try await harness.nextRequest(method: "chat.history")
            #expect(deltaReq.cursor == "d1")
            harness.replyJSON(id: deltaReq.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d2"}"#)

            let tailReq = try await harness.nextRequest(method: "chat.history")
            #expect(tailReq.cursor == nil)
            let keyedUser =
                #"{"role":"user","id":"u-aux-echo","idempotencyKey":"\#(draftID.uuidString):user","#
                + #""content":[{"type":"text","text":"Queued ambiguous prompt"}]}"#
            harness.replyJSON(id: tailReq.id, payload: #"{"messages":[\#(keyedUser)],"hasMore":false}"#)
            await refreshTask.value

            let after = harness.store.chat(sessionKey)
            #expect(after.restorableDrafts.isEmpty)
            #expect(after.messages.contains { $0.idempotencyKey == "\(draftID.uuidString):user" })
            if case .alreadyDelivered = harness.store.admitInconclusiveRecoveryRetry(
                draftID: draftID, to: sessionKey
            ) {
                // Expected.
            } else {
                Issue.record("Expected stale inconclusive retry to return alreadyDelivered")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func auxiliaryTailEchoArrivingDuringAdmittedRetrySuppressesSend() async throws {
        try await StoreHarness.withConnected { harness in
            let sessionKey = "s-aux-plus-retry"
            let draftID = UUID()
            var emptyAborted = StreamingReply(id: "r-aborted")
            emptyAborted.endState = .aborted
            var chat = harness.store.chat(sessionKey)
            chat.deltaCursor = "d1"
            chat.finishedReplies = [PendingReply(reply: emptyAborted)]
            chat.enqueueRestorableDraft(
                RestorableDraft(
                    draftID: draftID, text: "Photo retry",
                    images: [DraftImage(data: Self.samplePNGData(), origin: .paste)],
                    kind: .inconclusiveAmbiguous, errorMessage: "Unconfirmed"
                )
            )
            harness.store.chats[sessionKey] = chat

            // Refresh starts while the recovery is queued (captures positive-evidence keys), then retry is admitted.
            let refreshTask = Task { await harness.store.refreshHistory(sessionKey) }
            let deltaReq = try await harness.nextRequest(method: "chat.history")
            let admitted: AdmittedSend
            switch harness.store.admitInconclusiveRecoveryRetry(draftID: draftID, to: sessionKey) {
            case .admitted(let send): admitted = send
            default:
                Issue.record("Expected admitted retry")
                return
            }

            harness.replyJSON(id: deltaReq.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d2"}"#)
            let tailReq = try await harness.nextRequest(method: "chat.history")
            let keyedUser =
                #"{"role":"user","id":"u-combo","idempotencyKey":"\#(draftID.uuidString):user","#
                + #""content":[{"type":"text","text":"Photo retry"}]}"#
            harness.replyJSON(id: tailReq.id, payload: #"{"messages":[\#(keyedUser)],"hasMore":false}"#)
            await refreshTask.value

            var dispatchedSends = 0
            let watcher = Task {
                if let unexpected = try? await harness.nextRequest(method: "chat.send") {
                    dispatchedSends += 1
                    harness.replyJSON(id: unexpected.id, payload: #"{"runId":"r-spurious"}"#)
                }
            }
            defer { watcher.cancel() }

            let outcome = try await harness.store.executeAdmittedSend(admitted)
            watcher.cancel()
            #expect(outcome == .accepted && dispatchedSends == 0)
            #expect(harness.store.chat(sessionKey).run == nil && !harness.store.chat(sessionKey).sending)
            #expect(harness.store.chat(sessionKey).restorableDrafts.isEmpty)
        }
    }

    private func findButton(labeled label: String, in view: UIView) -> CircularMenuUIButton? {
        if let button = view as? CircularMenuUIButton, button.accessibilityLabel == label { return button }
        return view.subviews.lazy.compactMap { findButton(labeled: label, in: $0) }.first
    }

    private static func samplePNGData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData {
            UIColor.systemBlue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }
}
