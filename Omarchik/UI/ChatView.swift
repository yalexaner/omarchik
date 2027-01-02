import SwiftUI
import UIKit

private struct SelectableTextItem: Identifiable {
    let id = UUID()
    let text: String
}

struct ChatView: View {
    let session: ChatSession
    let store: ChatStore
    let diagnostics: any DiagnosticsSink
    private let voiceManager: VoiceDictationManager
    private let transcriptUIManager: ChatTranscriptUIStateManager?
    private let onOpenSettings: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presentedImage: PresentedChatImage?
    @State private var selectableText: SelectableTextItem?
    @State private var fallbackUIState = ChatTranscriptUIState()
    @State private var measuredComposerHeight: CGFloat?

    init(
        session: ChatSession,
        store: ChatStore,
        diagnostics: any DiagnosticsSink,
        voiceManager: VoiceDictationManager? = nil,
        transcriptUIManager: ChatTranscriptUIStateManager? = nil,
        onOpenSettings: @escaping @MainActor () -> Void = {}
    ) {
        self.session = session
        self.store = store
        self.diagnostics = diagnostics
        self.voiceManager =
            voiceManager
            ?? VoiceDictationManager.makeInert(
                initialConnectionVersion: store.connectionVersion
            )
        self.transcriptUIManager = transcriptUIManager
        self.onOpenSettings = onOpenSettings
    }

    var body: some View {
        let liveSession = store.sessions.first { $0.key == session.key } ?? session
        let chat = store.chat(session.key)
        let scopeKey = "\(store.connectionVersion.uuidString)::\(session.key)"
        let isConnected = store.connectionState == .connected
        let sessionSendIntent = store.pendingLocalSendIntent.flatMap {
            $0.sessionKey == session.key ? $0 : nil
        }
        let sessionKey = session.key
        let isIncognito = store.isIncognito(sessionKey)
        let uiState: ChatTranscriptUIState =
            if let transcriptUIManager, !isIncognito {
                transcriptUIManager.uiState(for: sessionKey, connectionVersion: store.connectionVersion)
            } else {
                fallbackUIState
            }
        let voiceController = voiceManager.controller(
            for: sessionKey, connectionVersion: store.connectionVersion
        ) { [weak store] in
            store?.isIncognito(sessionKey) ?? true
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
            onSelectText: { selectableText = SelectableTextItem(text: $0) },
            onLoadEarlier: { Task { await store.loadOlderMessages(session.key) } },
            refresh: { await store.refreshChat(session.key) },
            onConsumeLocalSendIntent: { store.consumeLocalSendIntent($0) }
        )
        .id(ObjectIdentifier(uiState))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatComposerView(
                session: session,
                store: store,
                diagnostics: diagnostics,
                voiceController: voiceController,
                onOpenSettings: onOpenSettings
            )
            .id(scopeKey)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                let rounded = (height * 2).rounded() / 2
                if measuredComposerHeight.map({ abs($0 - rounded) >= 0.5 }) ?? true {
                    measuredComposerHeight = rounded
                }
            }
        }
        .navigationTitle(liveSession.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(liveSession.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(reduceMotion ? .identity : .opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: liveSession.name)
            }
            let showsStatusPill = store.connectionBannerState != .hidden
            ToolbarItem(placement: .topBarTrailing) {
                if showsStatusPill {
                    ConnectionStatusPill(state: store.connectionBannerState)
                }
            }
            .sharedBackgroundVisibility(showsStatusPill ? .automatic : .hidden)
        }
        .task(id: session.key) { await store.open(session.key) }
        .onAppear {
            transcriptUIManager?.markActive(sessionKey: session.key, connectionVersion: store.connectionVersion)
        }
        .onDisappear {
            let incognito = store.isIncognito(session.key)
            store.close(session.key)
            transcriptUIManager?.markInactive(
                sessionKey: session.key, connectionVersion: store.connectionVersion, isIncognito: incognito
            )
            if incognito { fallbackUIState.reset() }
        }
        .fullScreenCover(item: $presentedImage) { FullScreenChatImage(image: $0) }
        .sheet(item: $selectableText) { SelectTextSheet(text: $0.text) }
    }
}

private struct SelectTextSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("Select Text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Copy") { UIPasteboard.general.string = text }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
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
