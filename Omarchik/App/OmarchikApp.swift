import SwiftUI

@main
struct OmarchikApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var store: ChatStore
    private let diagnostics: DiagnosticsFileWriter

    init() {
        let diagnostics = DiagnosticsFileWriter()
        self.diagnostics = diagnostics
        _store = State(
            initialValue: ChatStore(gateway: GatewayClient(diagnostics: diagnostics), diagnostics: diagnostics))
    }

    var body: some Scene {
        WindowGroup {
            RootView(store: store, diagnostics: diagnostics)
                .task { await store.start() }
                .onChange(of: phase) { _, phase in
                    switch phase {
                    case .active: store.sceneChanged(isActive: true)
                    case .background: store.sceneChanged(isActive: false)
                    default: break
                    }
                }
        }
    }
}
