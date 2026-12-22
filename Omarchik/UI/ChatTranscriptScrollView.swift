import SwiftUI

struct ChatTranscriptScrollView: View {
    let scopeKey: String
    let chat: Chat
    let isConnected: Bool
    let hasMeasuredComposerInset: Bool
    let composerInset: CGFloat
    let uiState: ChatTranscriptUIState
    let loadImage: ChatImageFetch
    let onOpenImage: (PresentedChatImage) -> Void
    let onLoadEarlier: () -> Void
    let refresh: @Sendable () async -> Void

    @State private var showReturnButton = false
    @State private var jumpToBottomNonce = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasMessages: Bool {
        !chat.messages.isEmpty || chat.run != nil || !chat.finishedReplies.isEmpty || !chat.localTurns.isEmpty
    }

    var body: some View {
        ChatTranscriptCollectionView(
            scopeKey: scopeKey,
            chat: chat,
            isConnected: isConnected,
            hasMeasuredComposerInset: hasMeasuredComposerInset,
            composerInset: composerInset,
            jumpToBottomNonce: jumpToBottomNonce,
            reduceMotion: reduceMotion,
            uiState: uiState,
            loadImage: loadImage,
            onOpenImage: onOpenImage,
            onLoadEarlier: onLoadEarlier,
            onRefresh: refresh,
            onReturnButtonVisibilityChange: { visible in
                if showReturnButton != visible { showReturnButton = visible }
            }
        )
        .ignoresSafeArea(.container, edges: .vertical)
        .overlay(alignment: .bottom) {
            if showReturnButton, hasMessages {
                Button {
                    jumpToBottomNonce += 1
                } label: {
                    HStack(spacing: 6) {
                        Text("Scroll to bottom")
                        Image(systemName: "chevron.down")
                            .accessibilityHidden(true)
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .padding(.bottom, composerInset + 12)
            }
        }
    }
}
