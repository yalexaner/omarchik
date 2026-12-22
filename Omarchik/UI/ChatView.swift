import SwiftUI

struct ChatView: View {
    let session: ChatSession
    let store: ChatStore
    let diagnostics: any DiagnosticsSink

    @State private var presentedImage: PresentedChatImage?

    var body: some View {
        let chat = store.chat(session.key)
        let timeline = ChatTimelineBuilder.build(
            messages: chat.messages,
            activeRun: chat.run,
            finishedReplies: chat.finishedReplies,
            localTurns: chat.localTurns,
            localTurnIdentities: chat.localTurnIdentities
        )
        ChatTranscriptScrollView(hasMessages: !timeline.isEmpty) {
            await store.refreshChat(session.key)
        } content: {
            LazyVStack(alignment: .leading, spacing: 18) {
                if chat.olderPage != nil {
                    Button("Load Earlier Messages") { Task { await store.loadOlderMessages(session.key) } }
                        .disabled(chat.loading)
                        .frame(maxWidth: .infinity)
                }
                if timeline.isEmpty { emptyTranscript(chat) }
                ForEach(timeline) { item in
                    timelineRow(item)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatComposerView(session: session, store: store, diagnostics: diagnostics).id(session.key)
        }
        .navigationTitle(session.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.connectionBannerState != .hidden {
                ToolbarItem(placement: .topBarTrailing) {
                    ConnectionStatusPill(state: store.connectionBannerState)
                }
            }
        }
        .task(id: session.key) { await store.open(session.key) }
        .onDisappear { store.close(session.key) }
        .fullScreenCover(item: $presentedImage) { FullScreenChatImage(image: $0) }
    }

    @ViewBuilder private func emptyTranscript(_ chat: Chat) -> some View {
        if chat.loading {
            ProgressView().frame(maxWidth: .infinity)
        } else if let problem = chat.historyError {
            ContentUnavailableView {
                Label("Couldn’t load the conversation", systemImage: "exclamationmark.bubble")
            } description: {
                Text(problem)
            } actions: {
                Button("Try Again") { Task { await store.refreshChat(session.key) } }
            }
        } else {
            ContentUnavailableView("Start the conversation", systemImage: "text.bubble")
        }
    }

    @ViewBuilder private func timelineRow(_ item: ChatTimelineItem) -> some View {
        let connected = store.connectionState == .connected
        let imageLoader: ChatImageFetch = { source, messageID, variant in
            try await store.image(source, sessionKey: session.key, messageID: messageID, variant: variant)
        }
        switch item {
        case .user(_, let message):
            UserMessageView(
                message: message, isConnected: connected,
                loadImage: imageLoader, onOpenImage: { presentedImage = $0 }
            )
        case .assistantTurn(let turn):
            AssistantTurnView(
                turn: turn, isConnected: connected,
                loadImage: imageLoader, onOpenImage: { presentedImage = $0 }
            )
        case .standalone(_, let message):
            StandaloneMessageView(
                message: message, isConnected: connected,
                loadImage: imageLoader, onOpenImage: { presentedImage = $0 }
            )
        }
    }
}
