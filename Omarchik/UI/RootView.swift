import SwiftUI

enum AppMetadata {
    static let displayName = "Omarchik"
    static let gatewayProtocolVersion = 4
}

struct RootView: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView(
                AppMetadata.displayName,
                systemImage: "bubble.left.and.text.bubble.right",
                description: Text("Connect to an OpenClaw Gateway to start chatting.")
            )
            .navigationTitle(AppMetadata.displayName)
        }
    }
}

#Preview {
    RootView()
}
