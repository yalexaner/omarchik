import SwiftUI

enum AppMetadata {
    static let displayName = "Omarchik"
    static let gatewayProtocolVersion = 4
}

struct RootView: View {
    let store: ChatStore
    let diagnostics: DiagnosticsFileWriter
    let voicePreferences: VoicePreferencesStore
    let voiceManager: VoiceDictationManager
    var transcriptUIManager = ChatTranscriptUIStateManager()
    @State private var settings = false
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            sessionList
                .overlay {
                    if store.sessions.isEmpty { emptyState }
                }
                .navigationTitle("Chats")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Settings", systemImage: "gearshape") { settings = true }
                            .labelStyle(.iconOnly)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        if showsToolbarStatusPill {
                            ConnectionStatusPill(state: store.connectionBannerState)
                        }
                    }
                    .sharedBackgroundVisibility(showsToolbarStatusPill ? .automatic : .hidden)
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("New Chat", systemImage: "plus") { createChat() }
                            .labelStyle(.iconOnly)
                            .disabled(store.connectionState != .connected || store.isProbing || store.creatingSession)
                    }
                }
                .navigationDestination(for: String.self) { key in
                    let session = store.sessions.first { $0.key == key } ?? ChatSession(key: key)
                    ChatView(
                        session: session,
                        store: store,
                        diagnostics: diagnostics,
                        voiceManager: voiceManager,
                        transcriptUIManager: transcriptUIManager,
                        onOpenSettings: { settings = true }
                    )
                }
        }
        .sheet(isPresented: $settings) {
            SettingsSheet(store: store, diagnostics: diagnostics, voicePreferences: voicePreferences)
        }
        .onChange(of: store.needsSetup, initial: true) { _, needed in
            if needed {
                path.removeAll()
                settings = true
            }
        }
        .onChange(of: store.endpoint) { _, _ in path.removeAll() }
    }

    private var sessionList: some View {
        List {
            if !store.sessions.isEmpty {
                if let error = store.creationError ?? store.sessionsError {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
                ForEach(store.sessions) { session in
                    NavigationLink(value: session.key) { SessionRow(session: session) }
                }
                if store.nextSessionsOffset != nil {
                    Button("Load More Chats") { Task { await store.loadMoreSessions() } }
                        .disabled(store.loadingSessions || store.connectionState != .connected)
                }
            }
        }
        .listStyle(.plain)
        .refreshable { await store.refreshSessions() }
    }

    @ViewBuilder private var emptyState: some View {
        if store.connectionState == .connecting {
            ProgressView("Connecting…")
        } else if store.connectionState != .connected {
            ContentUnavailableView {
                Label(AppMetadata.displayName, systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text("Connect to your OpenClaw Gateway to start chatting.")
            } actions: {
                Button("Connect") { settings = true }
                    .buttonStyle(.borderedProminent)
            }
        } else if store.loadingSessions {
            ProgressView("Loading chats…")
        } else if let problem = store.creationError {
            ContentUnavailableView {
                Label("Couldn’t create chat", systemImage: "exclamationmark.bubble")
            } description: {
                Text(problem)
            } actions: {
                Button("Try Again") { createChat() }
                    .disabled(store.creatingSession)
            }
        } else if let problem = store.sessionsError {
            ContentUnavailableView {
                Label("Couldn’t load chats", systemImage: "exclamationmark.bubble")
            } description: {
                Text(problem)
            } actions: {
                Button("Try Again") { Task { await store.refreshSessions() } }
            }
        } else if store.nextSessionsOffset != nil {
            ContentUnavailableView {
                Label("No chats on this page", systemImage: "bubble.left.and.bubble.right")
            } actions: {
                Button("Load More Chats") { Task { await store.loadMoreSessions() } }
            }
        } else {
            ContentUnavailableView {
                Label("No chats yet", systemImage: "bubble.left.and.bubble.right")
            } actions: {
                Button("Refresh") { Task { await store.refreshSessions() } }
            }
        }
    }

    private var showsToolbarStatusPill: Bool {
        store.connectionBannerState != .hidden && !(store.sessions.isEmpty && store.connectionState == .connecting)
    }

    private func createChat() {
        Task {
            if let session = await store.createSession() { path.append(session.key) }
        }
    }
}

private struct SessionRow: View {
    let session: ChatSession

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "bubble.left")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 38, height: 38)
                .background(.tint.opacity(0.10), in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(session.name)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let date = session.date {
                        TimelineView(.everyMinute) { context in
                            Text(SessionTimestamp.label(for: date, now: context.date))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                }
                if let preview = session.lastMessagePreview, !preview.isEmpty {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
