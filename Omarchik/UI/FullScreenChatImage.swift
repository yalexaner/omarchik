import Observation
import SwiftUI
import UIKit

struct PresentedChatImage: Identifiable {
    let id = UUID()
    let images: [ChatImageAttachment]
    let initialIndex: Int
    let previews: [Int: Data]
    let fetch: ChatImageFetch?

    var initialSelection: Int {
        images.contains { $0.id == initialIndex } ? initialIndex : images.first?.id ?? 0
    }

    func preview(for attachment: ChatImageAttachment) -> Data? {
        previews[attachment.id] ?? attachment.embedded
    }
}

struct FullScreenChatImage: View {
    let image: PresentedChatImage
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Int
    @State private var page = ChatGalleryPage()

    init(image: PresentedChatImage) {
        self.image = image
        _selection = State(initialValue: image.initialSelection)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            TabView(selection: $selection) {
                ForEach(image.images) { attachment in
                    imagePage(attachment)
                        .tag(attachment.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: image.images.count > 1 ? .always : .never))
            VStack(alignment: .trailing, spacing: 10) {
                Button("Close Image", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                if page.index == selection {
                    switch page.status {
                    case .loading:
                        ProgressView().accessibilityLabel("Loading full image")
                    case .previewOnly:
                        Text("Showing preview").font(.caption)
                    default:
                        EmptyView()
                    }
                }
            }
            .padding()
        }
        .preferredColorScheme(.dark)
        .task(id: selection) {
            await page.load(index: selection, in: image)
        }
    }

    @ViewBuilder private func imagePage(_ attachment: ChatImageAttachment) -> some View {
        let isSelected = selection == attachment.id
        if isSelected, page.isUnavailable(at: attachment.id) {
            unavailable
        } else if isSelected, page.index == attachment.id, let displayed = page.displayed {
            ZoomableChatImage(image: displayed).accessibilityLabel("Full-screen attachment")
        } else if let preview = image.preview(for: attachment) {
            Thumbnail(data: preview, pixels: 512)
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !isSelected || !attachment.canOpen {
            unavailable
        } else {
            Color.clear
        }
    }

    private var unavailable: some View {
        ContentUnavailableView("Image unavailable", systemImage: "photo")
    }

}

@MainActor
@Observable
final class ChatGalleryPage {
    enum Status: Equatable { case loading, ready, previewOnly, unavailable }

    private(set) var index: Int?
    private(set) var displayed: CGImage?
    private(set) var status = Status.unavailable
    @ObservationIgnored private var currentLoad = UUID()

    func isUnavailable(at index: Int) -> Bool { self.index == index && status == .unavailable }

    func load(index: Int, in gallery: PresentedChatImage) async {
        let load = UUID()
        currentLoad = load
        self.index = index
        displayed = nil
        guard let attachment = gallery.images.first(where: { $0.id == index }), attachment.canOpen else {
            status = .unavailable
            return
        }
        status = .loading
        let preview: Data?
        if let available = gallery.preview(for: attachment) {
            preview = available
        } else {
            preview = try? await attachment.remoteData(.thumbnail, using: gallery.fetch)
        }
        guard isCurrent(load) else { return }
        let decodedPreview = await decode(preview)
        guard isCurrent(load) else { return }
        displayed = decodedPreview

        if case .remote = attachment.content, gallery.fetch != nil {
            let original = try? await attachment.remoteData(.original, using: gallery.fetch)
            guard isCurrent(load) else { return }
            let decodedOriginal = await decode(original)
            guard isCurrent(load) else { return }
            if let decodedOriginal {
                displayed = decodedOriginal
                status = .ready
            } else {
                status = displayed == nil ? .unavailable : .previewOnly
            }
        } else {
            status = displayed == nil ? .unavailable : .ready
        }
    }

    private func isCurrent(_ load: UUID) -> Bool { currentLoad == load && !Task.isCancelled }

    private func decode(_ data: Data?) async -> CGImage? {
        guard let data else { return nil }
        return await ChatThumbnailCache.shared.image(data, pixels: 3_072)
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
        panGestureRecognizer.isEnabled = false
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

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        panGestureRecognizer.isEnabled = zoomScale > minimumZoomScale + 0.01
    }
}
