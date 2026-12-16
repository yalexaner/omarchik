import SwiftUI

struct MessageRow: View {
    let role: String
    let blocks: [ChatBlock]
    var isConnected = true
    var loadImage: ((String) async throws -> Data)?

    var body: some View {
        let isUser = role == "user"
        VStack(alignment: .leading, spacing: 7) {
            Text(isUser ? "You" : role == "assistant" ? "Assistant" : "Tool")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let text):
                    Text(text).textSelection(.enabled)
                case .thinking(let text):
                    Text(text).font(.callout.italic()).foregroundStyle(.secondary).textSelection(.enabled)
                case .tool(_, _, let name, _):
                    Label(name, systemImage: "wrench").font(.callout).foregroundStyle(.secondary)
                case .image(let bytes):
                    Thumbnail(data: bytes, pixels: 512)
                        .scaledToFit()
                        .frame(maxWidth: 250, maxHeight: 220)
                        .clipShape(.rect(cornerRadius: 10))
                case .remoteImage(let source):
                    HistoricalImage(source: source, isConnected: isConnected, fetch: loadImage)
                case .unavailableImage:
                    Label("Image attachment", systemImage: "photo").foregroundStyle(.secondary)
                case .unknown:
                    EmptyView()
                }
            }
        }
        .padding(12)
        .background(
            isUser ? AnyShapeStyle(.tint.opacity(0.10)) : AnyShapeStyle(.quaternary), in: .rect(cornerRadius: 16)
        )
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }
}

struct HistoricalImage: View {
    private struct LoadKey: Equatable { let source: String, isConnected: Bool, attempt: Int }

    let source: String
    let isConnected: Bool
    let fetch: ((String) async throws -> Data)?
    @State private var bytes: Data?
    @State private var loadedSource: String?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            if let bytes {
                Thumbnail(data: bytes, pixels: 512)
                    .scaledToFit()
                    .frame(maxWidth: 250, maxHeight: 220)
                    .clipShape(.rect(cornerRadius: 10))
            } else if failed, isConnected, fetch != nil {
                Button("Retry image", systemImage: "arrow.clockwise") { attempt += 1 }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            } else {
                Label("Image attachment", systemImage: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: LoadKey(source: source, isConnected: isConnected, attempt: attempt)) {
            if loadedSource != source {
                (bytes, loadedSource, failed) = (nil, nil, false)
            }
            guard bytes == nil, isConnected, let fetch else { return }
            failed = false
            do {
                bytes = try await fetch(source)
                loadedSource = source
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

struct Thumbnail: View {
    let data: Data
    let pixels: Int
    @State private var preview: CGImage?

    var body: some View {
        Group {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().accessibilityLabel("Attached image")
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: data) { preview = ImageAttachments.thumbnail(data, pixels: pixels) }
    }
}
