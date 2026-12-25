import SwiftUI

struct ChatView: View {
    let session: ChatSession
    let store: ChatStore
    let diagnostics: any DiagnosticsSink

    @State private var presentedImage: PresentedChatImage?
    @State private var uiState = ChatTranscriptUIState()
    @State private var measuredComposerHeight: CGFloat?

    var body: some View {
        let chat = store.chat(session.key)
        let scopeKey = "\(store.connectionVersion.uuidString)::\(session.key)"
        let isConnected = store.connectionState == .connected
        let sessionSendIntent = store.pendingLocalSendIntent.flatMap {
            $0.sessionKey == session.key ? $0 : nil
        }

        ChatTranscriptScrollView(
            scopeKey: scopeKey,
            chat: chat,
            isConnected: isConnected,
            hasMeasuredComposerInset: measuredComposerHeight != nil,
            composerInset: measuredComposerHeight ?? 60,
            pendingLocalSendIntent: sessionSendIntent,
            uiState: uiState,
            loadImage: { source, messageID, variant in
                try await store.image(source, sessionKey: session.key, messageID: messageID, variant: variant)
            },
            onOpenImage: { presentedImage = $0 },
            onLoadEarlier: { Task { await store.loadOlderMessages(session.key) } },
            refresh: { await store.refreshChat(session.key) },
            onConsumeLocalSendIntent: { store.consumeLocalSendIntent($0) }
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatComposerView(session: session, store: store, diagnostics: diagnostics)
                .id(session.key)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    let rounded = (height * 2).rounded() / 2
                    if measuredComposerHeight.map({ abs($0 - rounded) >= 0.5 }) ?? true {
                        measuredComposerHeight = rounded
                    }
                }
        }
        .navigationTitle(session.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            let showsStatusPill = store.connectionBannerState != .hidden
            ToolbarItem(placement: .topBarTrailing) {
                if showsStatusPill {
                    ConnectionStatusPill(state: store.connectionBannerState)
                }
            }
            .sharedBackgroundVisibility(showsStatusPill ? .automatic : .hidden)
        }
        .task(id: session.key) { await store.open(session.key) }
        .onDisappear { store.close(session.key) }
        .fullScreenCover(item: $presentedImage) { FullScreenChatImage(image: $0) }
    }
}
