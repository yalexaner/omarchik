import Foundation
import Testing

@testable import Omarchik

struct TranscriptViewportAndImageStateTests {
    @Test func viewportPastLastRowCatchesTwelvePointBottomPaddingGap() {
        // Section bottom padding is 12 pt: realContentEndY = 1000, last row ends at 988.
        let inPadding = TranscriptViewport(
            offsetY: 995, boundsHeight: 600, topInset: 0, bottomInset: 0,
            contentHeight: 1_595, footerSpacerHeight: 595
        )
        #expect(inPadding.realContentEndY == 1_000)
        #expect(inPadding.distanceFromRealBottom == 0)
        #expect(inPadding.isPastLastRow(lastRowMaxY: 988, hasVisibleRealRow: false))
        #expect(inPadding.isPastLastRow(lastRowMaxY: 988, hasVisibleRealRow: true))

        let showingRow = TranscriptViewport(
            offsetY: 980, boundsHeight: 600, topInset: 0, bottomInset: 0,
            contentHeight: 1_595, footerSpacerHeight: 595
        )
        #expect(!showingRow.isPastLastRow(lastRowMaxY: 988, hasVisibleRealRow: true))
    }

    @MainActor
    @Test func multiImageOptimisticSendAndEchoNeverRetainsEmbeddedDataOnOrOffscreen() {
        let state = ChatTranscriptUIState()
        let (draftA, draftB) = (Data("RAW_IMAGE_A".utf8), Data("RAW_IMAGE_B".utf8))
        var chat = Chat()
        chat.upsertLocalTurn(LocalUserTurn(draftID: "d1", text: "Photos", imagePreviews: [draftA, draftB]))
        let rowID = state.syncTimeline(scopeKey: "c1::s1", chat: chat, isConnected: true)[0]
        let stripKey = ChatTranscriptUIState.scopedKey(rowID: rowID, child: "user")
        let embedded = [
            ChatImageAttachment(id: 0, content: .embedded(draftA)),
            ChatImageAttachment(id: 1, content: .embedded(draftB))
        ]
        let previews = state.imagePreviews(for: stripKey, images: embedded)
        #expect(previews.isEmpty && !state.hasImagePreviewEntry(for: stripKey))
        #expect(previews.preview(for: embedded[0]) == draftA)

        let echo = ChatMessage(
            role: "user", id: "u-echo",
            content: [.remoteImage("img-a"), .remoteImage("img-b"), .text("Photos")], idempotencyKey: "d1:user"
        )
        chat.messages = [echo]
        chat.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: nil)
        #expect(state.syncTimeline(scopeKey: "c1::s1", chat: chat, isConnected: true) == [rowID])
        #expect(!state.hasImagePreviewEntry(for: stripKey))
        if case .user(_, let echoed) = state.box(for: rowID)?.item {
            #expect(
                echoed.content.allSatisfy {
                    if case .image = $0 { return false }
                    return true
                })
        } else {
            Issue.record("Expected echoed user row")
        }
    }
}
