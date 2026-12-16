import SwiftUI
import UIKit

struct PresentedChatImage: Identifiable {
    let id = UUID()
    let preview: Data
    var loadOriginal: (() async throws -> Data)?
}

struct FullScreenChatImage: View {
    let image: PresentedChatImage
    @Environment(\.dismiss) private var dismiss
    @State private var displayed: CGImage?
    @State private var loading = false
    @State private var originalUnavailable = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let displayed {
                ZoomableChatImage(image: displayed).accessibilityLabel("Full-screen attachment")
            } else {
                ContentUnavailableView("Image unavailable", systemImage: "photo")
            }
            VStack(alignment: .trailing, spacing: 10) {
                Button("Close Image", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                if loading {
                    ProgressView().accessibilityLabel("Loading full image")
                } else if originalUnavailable {
                    Text("Showing preview").font(.caption)
                }
            }
            .padding()
        }
        .preferredColorScheme(.dark)
        .task(id: image.id) {
            displayed = ImageAttachments.thumbnail(image.preview, pixels: 3_072)
            guard let loadOriginal = image.loadOriginal else { return }
            loading = true
            defer { loading = false }
            do {
                let bytes = try await loadOriginal()
                guard !Task.isCancelled else { return }
                if let original = ImageAttachments.thumbnail(bytes, pixels: 3_072) {
                    displayed = original
                } else {
                    originalUnavailable = displayed != nil
                }
            } catch {
                if !Task.isCancelled { originalUnavailable = displayed != nil }
            }
        }
    }
}

private struct ZoomableChatImage: UIViewRepresentable {
    let image: CGImage

    func makeUIView(context: Context) -> ChatImageScrollView { ChatImageScrollView() }

    func updateUIView(_ view: ChatImageScrollView, context: Context) { view.show(image) }
}

final class ChatImageScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var viewport: CGSize = .zero

    init() {
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ image: CGImage) {
        if imageView.image?.cgImage !== image { imageView.image = UIImage(cgImage: image) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard viewport != bounds.size, !bounds.isEmpty else { return }
        viewport = bounds.size
        setZoomScale(1, animated: false)
        imageView.frame = CGRect(origin: .zero, size: viewport)
        contentSize = viewport
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
}
