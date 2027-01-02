import SwiftUI

@main
struct OmarchikApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var store: ChatStore
    @State private var voicePreferences: VoicePreferencesStore
    private let diagnostics: DiagnosticsFileWriter
    private let voiceManager: VoiceDictationManager
    private let transcriptUIManager: ChatTranscriptUIStateManager

    init() {
        VoiceAudioRecorder.cleanupOrphanedRecordings()
        let diagnostics = DiagnosticsFileWriter()
        let store = ChatStore(gateway: GatewayClient(diagnostics: diagnostics), diagnostics: diagnostics)
        let voicePreferences = VoicePreferencesStore()
        let voiceClient = GeminiTranscribeClient(diagnostics: diagnostics)
        let voiceManager = VoiceDictationManager(
            preferences: voicePreferences,
            transcriptionClient: voiceClient,
            diagnostics: diagnostics,
            initialConnectionVersion: store.connectionVersion
        )
        let transcriptUIManager = ChatTranscriptUIStateManager(initialConnectionVersion: store.connectionVersion)
        store.onConnectionScopeReset = { [voiceManager, transcriptUIManager] version in
            voiceManager.resetConnectionScope(to: version)
            transcriptUIManager.resetConnectionScope(to: version)
        }
        store.onIncognitoSessionsRecorded = { [voiceManager, transcriptUIManager] keys in
            voiceManager.recordIncognitoSessions(keys)
            transcriptUIManager.recordIncognitoSessions(keys)
        }
        self.diagnostics = diagnostics
        self.voiceManager = voiceManager
        self.transcriptUIManager = transcriptUIManager
        _store = State(initialValue: store)
        _voicePreferences = State(initialValue: voicePreferences)
    }

    var body: some Scene {
        WindowGroup {
            RootView(
                store: store,
                diagnostics: diagnostics,
                voicePreferences: voicePreferences,
                voiceManager: voiceManager,
                transcriptUIManager: transcriptUIManager
            )
            .task { await store.start() }
            .onChange(of: phase) { _, phase in
                switch phase {
                case .active:
                    store.sceneChanged(isActive: true)
                    voiceManager.handleScenePhase(.active)
                case .inactive:
                    voiceManager.handleScenePhase(.inactive)
                case .background:
                    store.sceneChanged(isActive: false)
                    voiceManager.handleScenePhase(.background)
                @unknown default:
                    voiceManager.handleScenePhase(.inactive)
                }
            }
        }
    }
}
