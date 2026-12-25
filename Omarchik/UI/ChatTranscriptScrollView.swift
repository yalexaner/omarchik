import SwiftUI

struct ChatTranscriptScrollView: View {
    let scopeKey: String
    let chat: Chat
    let isConnected: Bool
    let hasMeasuredComposerInset: Bool
    let composerInset: CGFloat
    let pendingLocalSendIntent: LocalSendIntent?
    let uiState: ChatTranscriptUIState
    let loadImage: ChatImageFetch
    let onOpenImage: (PresentedChatImage) -> Void
    let onLoadEarlier: () -> Void
    let refresh: @Sendable () async -> Void
    let onConsumeLocalSendIntent: (UUID) -> Void

    @State private var showReturnButton = false
    @State private var jumpToBottomNonce = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasMessages: Bool {
        !chat.messages.isEmpty || chat.run != nil || !chat.finishedReplies.isEmpty || !chat.localTurns.isEmpty
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ChatTranscriptCollectionView(
                scopeKey: scopeKey,
                chat: chat,
                isConnected: isConnected,
                hasMeasuredComposerInset: hasMeasuredComposerInset,
                composerInset: composerInset,
                jumpToBottomNonce: jumpToBottomNonce,
                pendingLocalSendIntent: pendingLocalSendIntent,
                reduceMotion: reduceMotion,
                uiState: uiState,
                loadImage: loadImage,
                onOpenImage: onOpenImage,
                onLoadEarlier: onLoadEarlier,
                onRefresh: refresh,
                onConsumeLocalSendIntent: onConsumeLocalSendIntent,
                onReturnButtonVisibilityChange: { visible in
                    if showReturnButton != visible { showReturnButton = visible }
                }
            )
            .ignoresSafeArea(.container, edges: .vertical)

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
                .accessibilityLabel("Scroll to bottom")
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .padding(.bottom, 12)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showReturnButton)
    }
}

extension ChatTranscriptViewController {
    func registerScrollIntents(from config: ChatTranscriptCollectionView) {
        onConsumeLocalSendIntent = config.onConsumeLocalSendIntent
        if config.jumpToBottomNonce != lastJumpNonce {
            lastJumpNonce = config.jumpToBottomNonce
            cancelQueuedSendIntent()
            pendingJump = PendingJump(
                nonce: config.jumpToBottomNonce, scopeKey: config.scopeKey,
                interactionGeneration: scrollState.userInteractionGeneration
            )
        }
        recordIncomingSendIntent(config.pendingLocalSendIntent, scopeKey: config.scopeKey)
    }
}
