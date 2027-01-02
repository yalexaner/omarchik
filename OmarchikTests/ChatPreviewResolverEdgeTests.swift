import Foundation
import Testing

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct ChatPreviewResolverEdgeTests {
    @Test(.timeLimit(.minutes(1)))
    func unconfirmedOutgoingLocalTurnNeverReachesStoredSessionsOrOfflineCache() async throws {
        try await StoreHarness.withConnected { harness in
            let context = try #require(harness.store.cacheContext)
            let key = "s-unconfirmed"
            try await seedOlderSession(key: key, preview: "Old reply", timestamp: 1_000, in: harness)

            // Start an in-flight history refresh, then stage an unconfirmed outgoing chat.send.
            let histTask = Task { await harness.store.refreshHistory(key) }
            let histReq = try await harness.nextRequest(method: "chat.history")
            let sendTask = Task {
                try? await harness.store.send(text: "Unconfirmed secret", images: [], id: UUID(), to: key)
            }
            let sendReq = try await harness.nextRequest(method: "chat.send")

            let oldRow =
                #"{"role":"assistant","id":"a-old","content":[{"type":"text","text":"Old reply"}],"#
                + #""recordTimestampMs":1000,"stopReason":"stop"}"#
            harness.replyJSON(id: histReq.id, payload: #"{"messages":[\#(oldRow)]}"#)
            await histTask.value

            #expect(harness.store.sessions.first { $0.key == key }?.lastMessagePreview == "Old reply")
            let cachedAfterHistory = await harness.cache.sessions(in: context)
            #expect(cachedAfterHistory.first { $0.key == key }?.lastMessagePreview == "Old reply")

            // A sessions.list refresh while chat.send is still held must also exclude the unconfirmed turn.
            try await seedOlderSession(key: key, preview: "Old reply", timestamp: 1_000, in: harness)
            #expect(harness.store.sessions.first { $0.key == key }?.lastMessagePreview == "Old reply")
            let cachedAfterList = await harness.cache.sessions(in: context)
            #expect(cachedAfterList.first { $0.key == key }?.lastMessagePreview == "Old reply")

            // Rejecting the held chat.send leaves zero unconfirmed prompt in sessions or disk cache.
            harness.replyError(id: sendReq.id, code: "REJECTED")
            _ = await sendTask.value
            #expect(harness.store.sessions.first { $0.key == key }?.lastMessagePreview == "Old reply")
            let cachedAfterReject = await harness.cache.sessions(in: context)
            #expect(cachedAfterReject.first { $0.key == key }?.lastMessagePreview == "Old reply")
        }
    }

    @Test func olderRetainedPendingReplyNeverReplacesNewerCommittedOrTimestampedServerPreview() {
        let userB = ChatMessage(role: "user", id: "uB", content: [.text("B")], idempotencyKey: "rB:user")
        let finalB = ChatMessage(
            role: "assistant", id: "aB", content: [.text("Done B")],
            runId: "rB", recordTimestampMs: 2_000, stopReason: "stop"
        )
        let session = ChatSession(key: "s-order", lastMessagePreview: "Done B", lastInteractionAt: 2_000)

        for pendingTimestamp: Double? in [1_500, nil] {
            var replyA = StreamingReply(id: "rA")
            replyA.text = "Delayed A"
            replyA.finalMessage = ChatMessage(
                role: "assistant", id: "aA", content: [.text("Delayed A")],
                runId: "rA", recordTimestampMs: pendingTimestamp, stopReason: "stop"
            )
            replyA.endState = .final
            let pendingA = PendingReply(reply: replyA, anchorMessageID: "trimmed-uA", successorRunIDs: ["rB"])
            var chat = Chat(messages: [userB, finalB], finishedReplies: [pendingA], hasCompletedInitialLoad: true)
            // Combine with an unconfirmed localTurn to verify item 1 + item 5 together.
            chat.upsertLocalTurn(LocalUserTurn(draftID: "d-inflight", text: "Unconfirmed secret", imagePreviews: []))

            let summary = ChatPreviewResolver.summary(for: chat)
            #expect(summary.resolvedPreview == "Done B" && !summary.hasPendingLocalActivity)
            let incoming = ChatPreviewResolver.resolveIncomingSession(
                session,
                context: .init(
                    previousSession: nil, previousProvenance: nil, loadedSummary: summary, cachedSummary: nil
                )
            )
            #expect(incoming.session.lastMessagePreview == "Done B")
            let historyUpdate = ChatPreviewResolver.resolveHistoryUpdate(
                session: session,
                currentProvenance: .server(rawPreview: "Done B", effectiveTs: 2_000),
                summary: summary
            )
            #expect(historyUpdate == nil)
        }
    }

    @Test func genuinelyNewestUntimestampedPendingReplyPreservesTimestampedServerPreview() {
        let oldMsg = ChatMessage(
            role: "assistant", id: "a1", content: [.text("Old reply")],
            runId: "r1", recordTimestampMs: 1_000, stopReason: "stop"
        )
        let serverSession = ChatSession(key: "s-new", lastMessagePreview: "Server reply", lastInteractionAt: 2_000)

        var untimestampedReply = StreamingReply(id: "r-un")
        untimestampedReply.text = "Untimestamped pending"
        untimestampedReply.endState = .final
        let untimestampedChat = Chat(
            messages: [oldMsg], finishedReplies: [PendingReply(reply: untimestampedReply)],
            hasCompletedInitialLoad: true
        )
        let summary = ChatPreviewResolver.summary(for: untimestampedChat)
        #expect(summary.resolvedPreview == "Untimestamped pending")
        #expect(summary.latestTimestampMs == nil && summary.hasPendingLocalActivity)

        let keptIncoming = ChatPreviewResolver.resolveIncomingSession(
            serverSession,
            context: .init(previousSession: nil, previousProvenance: nil, loadedSummary: summary, cachedSummary: nil)
        )
        #expect(keptIncoming.session.lastMessagePreview == "Server reply")
        #expect(
            ChatPreviewResolver.resolveHistoryUpdate(
                session: serverSession,
                currentProvenance: .server(rawPreview: "Server reply", effectiveTs: 2_000),
                summary: summary
            ) == nil
        )

        // When both timestamps are nil, local history sync advances to the genuinely newest pending reply.
        let untimestampedServer = ChatSession(key: "s-new", lastMessagePreview: "Old server")
        let advanced = ChatPreviewResolver.resolveHistoryUpdate(
            session: untimestampedServer,
            currentProvenance: .server(rawPreview: "Old server", effectiveTs: nil),
            summary: summary
        )
        #expect(advanced?.session.lastMessagePreview == "Untimestamped pending")
    }

    @Test func genuinelyNewestTimestampedPendingReplyAdvancesIncomingAndHistoryPreviews() {
        let oldMsg = ChatMessage(
            role: "assistant", id: "a1", content: [.text("Old reply")],
            runId: "r1", recordTimestampMs: 1_000, stopReason: "stop"
        )
        let serverSession = ChatSession(key: "s-new", lastMessagePreview: "Server reply", lastInteractionAt: 2_000)

        var newerReply = StreamingReply(id: "r-new")
        newerReply.text = "Newest reply"
        newerReply.finalMessage = ChatMessage(
            role: "assistant", id: "a-new", content: [.text("Newest reply")],
            runId: "r-new", recordTimestampMs: 3_000, stopReason: "stop"
        )
        newerReply.endState = .final
        let newerChat = Chat(
            messages: [oldMsg], finishedReplies: [PendingReply(reply: newerReply)], hasCompletedInitialLoad: true
        )
        let summary = ChatPreviewResolver.summary(for: newerChat)
        #expect(summary.resolvedPreview == "Newest reply" && summary.latestTimestampMs == 3_000)

        let advancedIncoming = ChatPreviewResolver.resolveIncomingSession(
            serverSession,
            context: .init(previousSession: nil, previousProvenance: nil, loadedSummary: summary, cachedSummary: nil)
        )
        #expect(advancedIncoming.session.lastMessagePreview == "Newest reply")
        let advancedHistory = ChatPreviewResolver.resolveHistoryUpdate(
            session: serverSession,
            currentProvenance: .server(rawPreview: "Server reply", effectiveTs: 2_000),
            summary: summary
        )
        #expect(advancedHistory?.session.lastMessagePreview == "Newest reply")
    }

    private func seedOlderSession(
        key: String, preview: String, timestamp: Int, in harness: StoreHarness
    ) async throws {
        let listTask = Task { await harness.store.refreshSessions() }
        let listReq = try await harness.nextRequest(method: "sessions.list")
        let row =
            #"{"key":"\#(key)","lastMessagePreview":"\#(preview)","lastInteractionAt":\#(timestamp)}"#
        harness.currentSocket.replyJSON(id: listReq.id, payload: #"{"sessions":[\#(row)]}"#)
        await listTask.value
    }
}
