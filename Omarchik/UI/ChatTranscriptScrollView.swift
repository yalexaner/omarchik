import SwiftUI
import UIKit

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
    var onSelectText: (String) -> Void = { _ in }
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
                onSelectText: onSelectText,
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
@MainActor
struct TranscriptEmptyStateView: View {
    let isLoading: Bool
    let historyError: String?
    let onRetry: () -> Void

    var body: some View {
        if isLoading {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 32)
        } else if let historyError {
            ContentUnavailableView {
                Label("Couldn’t load the conversation", systemImage: "exclamationmark.bubble")
            } description: {
                Text(historyError)
            } actions: {
                Button("Try Again", action: onRetry)
            }
        } else {
            ContentUnavailableView("Start the conversation", systemImage: "text.bubble")
        }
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

    func animateRowResize(rowID: CellID, mutation: @escaping @MainActor () -> Void) {
        guard !isTornDown, !isApplyingSnapshot, let listView = collectionView, listView.window != nil else {
            mutation()
            return
        }
        if reduceMotion {
            mutation()
        } else {
            withAnimation(.snappy(duration: 0.24)) {
                mutation()
            }
        }
        guard let indexPath = dataSource?.indexPath(for: rowID) else { return }
        if let cell = listView.cellForItem(at: indexPath) {
            cell.contentView.setNeedsLayout()
            cell.contentView.layoutIfNeeded()
            cell.invalidateIntrinsicContentSize()
        }
        if reduceMotion {
            UIView.performWithoutAnimation {
                listView.performBatchUpdates(nil)
            }
            updateReturnButtonVisibility()
        } else {
            UIView.animate(
                withDuration: 0.24,
                delay: 0,
                usingSpringWithDamping: 0.92,
                initialSpringVelocity: 0,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                listView.performBatchUpdates(nil)
            } completion: { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.updateReturnButtonVisibility()
                }
            }
        }
    }
}
