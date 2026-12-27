import Foundation
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    @Test @MainActor func didChangeBeforeBoundsExpansionAndKeyboardOpenAttachPreserveAnchor() async throws {
        let mountedHost = TranscriptTestHost.make(initialHeight: 394)
        defer { mountedHost.tearDown() }
        mountedHost.controller.updateWindowKeyboardTracking()
        #expect(
            mountedHost.controller.keyboardState.isLayoutShortened
                && !mountedHost.controller.keyboardState.canRetireSpacer)
        #expect((mountedHost.controller.keyboardState.restingBoundsHeight ?? 0) >= 699)

        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat()
        host.apply(chat: chat, resting: 60)
        try await host.awaitFullySettled()
        host.openKeyboard()

        let reply = (1...14).map { "Short reply line \($0) filling keyboard viewport." }.joined(separator: "\n")
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two early didChange", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        chat.messages.append(
            ChatMessage(role: "assistant", id: "a2", content: [.text(reply)], runId: "d2", stopReason: "stop"))
        host.apply(chat: chat, resting: 60, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        let offsetBeforeHide = listView.contentOffset.y

        host.postWillChange(from: 306, to: 0)
        #expect(controller.footerSpacerHeight > 100)
        host.postDidChange(to: 0)
        try await host.awaitFullySettled()
        #expect(controller.keyboardState.isLayoutShortened && controller.spacerAnchor?.rowID == turn2.presentationID)
        #expect(controller.footerSpacerHeight > 100 && (controller.keyboardState.restingBoundsHeight ?? 0) >= 699)

        host.setHeight(700)
        #expect(abs(listView.contentOffset.y - offsetBeforeHide) <= 1.0)
        try await host.awaitFullySettled()
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID && controller.footerSpacerHeight > 100)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func transientlyTallLivePreambleClearPreservesTurnTwoAnchorOffset() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat()
        host.apply(chat: chat, resting: 60)
        try await host.awaitFullySettled()
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two multi-tool prompt", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        var run = StreamingReply(id: "d2")
        let tallPreamble = (1...24).map { "Temporary tool preamble line \($0) growing tall." }.joined(separator: "\n")
        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 1, text: tallPreamble))
        chat.run = run
        host.apply(chat: chat, resting: 60, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        let turnID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil { markdown.displayedSource?.text == tallPreamble }
        try await host.awaitFullySettled()

        host.postWillChange(from: 306, to: 0)
        host.setHeight(700)
        host.postDidChange(to: 0)
        try await host.awaitFullySettled()
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 2, text: "", replace: true))
        chat.run = run
        host.apply(chat: chat, resting: 60)
        try await host.awaitFullySettled()
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        let shortFinal = ChatMessage(
            role: "assistant", id: "a2", content: [.text("Short final.")], runId: "d2", stopReason: "stop")
        run.apply(TranscriptTestHost.makeFinalEvent("d2", seq: 3, message: shortFinal))
        chat.run = nil
        chat.messages.append(shortFinal)
        host.apply(chat: chat, resting: 60)
        try await TranscriptTestHost.waitUntil {
            markdown.displayedSource?.text == "Short final." && markdown.displayedIsSettled
        }
        try await host.awaitFullySettled()
        listView.layoutIfNeeded()
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func coalescedTallLiveClearAndShortFinalPreservesTurnTwoAnchorOffset() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat()
        host.apply(chat: chat, resting: 60)
        try await host.awaitFullySettled()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two direct short final", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        var run = StreamingReply(id: "d2")
        let tallPreamble = (1...24).map { "Tall live preamble line \($0) filling resting viewport." }.joined(
            separator: "\n")
        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 1, text: tallPreamble))
        chat.run = run
        host.apply(chat: chat, resting: 60, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        let turnID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return markdown.displayedSource?.text == tallPreamble
                && (try? TranscriptTestHost.rowHeight(rowID: turnID, in: controller)) ?? 0 > 350
        }
        try await host.awaitFullySettled()
        let tallHeight = try TranscriptTestHost.rowHeight(rowID: turnID, in: controller)
        let tallTopOffset = try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)
        #expect(tallHeight > 350 && abs(tallTopOffset - 12) <= 1.0)

        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 2, text: "", replace: true))
        let shortFinal = ChatMessage(
            role: "assistant", id: "a2", content: [.text("Short final.")], runId: "d2", stopReason: "stop")
        run.apply(TranscriptTestHost.makeFinalEvent("d2", seq: 3, message: shortFinal))
        chat.run = nil
        chat.messages.append(shortFinal)
        host.apply(chat: chat, resting: 60)
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID)

        try await TranscriptTestHost.waitUntil {
            markdown.displayedSource?.text == "Short final." && markdown.displayedIsSettled
        }
        try await host.awaitFullySettled()
        listView.layoutIfNeeded()
        #expect((try TranscriptTestHost.rowHeight(rowID: turnID, in: controller)) < tallHeight - 200)
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID && controller.footerSpacerHeight > 100)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }
}
