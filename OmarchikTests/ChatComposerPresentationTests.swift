import Foundation
import Testing

@testable import Omarchik

struct ChatComposerPresentationTests {
    @Test func composerMountCoversColdOfflineGraceAndNonEmptyDrafts() {
        #expect(ChatComposerPresentation(connectionState: .disconnected).shouldShowComposer == false)
        #expect(ChatComposerPresentation(connectionState: .connecting).shouldShowComposer == false)
        #expect(
            ChatComposerPresentation(connectionState: .connecting, reconnectGraceActive: true).shouldShowComposer
                == true
        )
        #expect(ChatComposerPresentation(connectionState: .disconnected, text: "Draft").shouldShowComposer == true)
        #expect(ChatComposerPresentation(connectionState: .disconnected, imageCount: 1).shouldShowComposer == true)
    }

    @Test func sendAndStopAreGatedOnConnectedNotProbingAndPendingDraftOps() {
        let ready = ChatComposerPresentation(connectionState: .connected, text: "Hi")
        #expect(ready.canSend() == true)
        #expect(ready.canStop() == true)
        #expect(ready.canSend(pendingPastes: 1) == false)
        #expect(ready.canSend(importing: true) == false)
        #expect(ready.canSend(sending: true) == false)

        let probing = ChatComposerPresentation(connectionState: .connected, isProbing: true, text: "Hi")
        #expect(probing.canSend() == false)
        #expect(probing.canStop() == false)

        let offline = ChatComposerPresentation(connectionState: .connecting, text: "Hi")
        #expect(offline.canSend() == false)
        #expect(offline.canStop() == false)
    }

    @Test func whitespaceDraftStaysMountedButOnlyAnAttachmentMakesItSendable() {
        let offline = ChatComposerPresentation(connectionState: .disconnected, text: " \t\n")
        #expect(offline.shouldShowComposer)
        #expect(!offline.canSend())
        let whitespace = ChatComposerPresentation(connectionState: .connected, text: " \t\n")
        #expect(!whitespace.canSend())
        let imageOnly = ChatComposerPresentation(connectionState: .connected, imageCount: 1)
        #expect(imageOnly.canSend())
    }

    @Test func statusPillKeepsLabelsCompactAndConsistent() {
        #expect(ConnectionStatusPill.displayText(for: .hidden) == nil)
        #expect(ConnectionStatusPill.displayText(for: .reconnecting) == "Reconnecting…")
        #expect(ConnectionStatusPill.displayText(for: .offline("Connecting")) == "Connecting…")
        #expect(ConnectionStatusPill.displayText(for: .offline("Pairing Pending")) == "Pairing")
        #expect(ConnectionStatusPill.displayText(for: .offline("Disconnected")) == "Offline")
        #expect(
            ConnectionStatusPill.displayText(
                for: .offline("A very long server error description that must not overflow the toolbar")
            ) == "Offline"
        )
    }
}
