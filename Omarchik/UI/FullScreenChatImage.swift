import SwiftUI
import UIKit

struct PresentedChatImage: Identifiable {
    let id = UUID()
    let images: [ChatImageAttachment]
    let initialIndex: Int
    let previews: [Int: Data]
    let decodedPreviews: [Int: CGImage]
    let previewDigests: [Int: String]
    let fetch: ChatImageFetch?

    init(
        images: [ChatImageAttachment],
        initialIndex: Int,
        previews: [Int: Data],
        decodedPreviews: [Int: CGImage] = [:],
        previewDigests: [Int: String] = [:],
        fetch: ChatImageFetch?
    ) {
        self.images = images
        self.initialIndex = initialIndex
        self.previews = previews
        self.decodedPreviews = decodedPreviews
        self.previewDigests = previewDigests
        self.fetch = fetch
    }

    var initialSelection: Int {
        images.contains { $0.id == initialIndex } ? initialIndex : images.first?.id ?? 0
    }

    func preview(for attachment: ChatImageAttachment) -> Data? {
        previews[attachment.id] ?? attachment.embedded
    }

    func initialPreview(for attachment: ChatImageAttachment) -> CGImage? {
        if let decoded = decodedPreviews[attachment.id] { return decoded }
        if let digest = previewDigests[attachment.id] {
            return ChatThumbnailCache.shared.cachedImage(digest: digest, pixels: ChatGalleryPage.previewPixels)
        }
        return nil
    }
}

struct FullScreenChatImage: View {
    let image: PresentedChatImage
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selection: Int
    @State private var controller: ChatGalleryController
    @State private var zoomedPages: Set<Int> = []
    @State private var dismissDragY: CGFloat = 0
    @State private var isDraggingDismiss = false

    init(image: PresentedChatImage) {
        self.image = image
        _selection = State(initialValue: image.initialSelection)
        _controller = State(initialValue: ChatGalleryController(gallery: image))
    }

    private var activePage: ChatGalleryPage {
        controller.page(for: selection)
    }

    private var isActivePageZoomed: Bool {
        zoomedPages.contains(selection)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
                .opacity(GalleryDismissGestureMath.backgroundOpacity(for: dismissDragY))
                .ignoresSafeArea()
            TabView(selection: $selection) {
                ForEach(image.images) { attachment in
                    imagePage(attachment)
                        .tag(attachment.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: image.images.count > 1 ? .always : .never))
            .offset(y: dismissDragY)
            .scaleEffect(GalleryDismissGestureMath.scale(for: dismissDragY))
            .simultaneousGesture(verticalDismissGesture)

            VStack(alignment: .trailing, spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Close Image")
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)

                if activePage.index == selection {
                    switch activePage.status {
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
        .onChange(of: selection) { _, _ in
            isDraggingDismiss = false
            dismissDragY = 0
        }
        .task(id: selection) {
            await controller.activate(selection: selection)
        }
    }

    private var verticalDismissGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                guard !isActivePageZoomed else { return }
                if !isDraggingDismiss {
                    guard GalleryDismissGestureMath.shouldLockVerticalDismiss(translation: value.translation) else {
                        return
                    }
                    isDraggingDismiss = true
                }
                dismissDragY = value.translation.height
            }
            .onEnded { value in
                guard isDraggingDismiss else { return }
                isDraggingDismiss = false
                if GalleryDismissGestureMath.shouldDismiss(
                    translationY: value.translation.height, velocityY: value.velocity.height
                ) {
                    dismiss()
                } else if reduceMotion {
                    dismissDragY = 0
                } else {
                    withAnimation(.spring(duration: 0.25, bounce: 0)) { dismissDragY = 0 }
                }
            }
    }

    @ViewBuilder private func imagePage(_ attachment: ChatImageAttachment) -> some View {
        let page = controller.page(for: attachment.id)
        let isSelected = selection == attachment.id
        if !attachment.canOpen || page.isUnavailable(at: attachment.id) {
            unavailable
        } else {
            ZoomableChatImage(
                image: page.displayed,
                isSelected: isSelected,
                onZoomChanged: { zoomed in
                    if zoomed {
                        zoomedPages.insert(attachment.id)
                    } else {
                        zoomedPages.remove(attachment.id)
                    }
                }
            )
            .accessibilityLabel("Full-screen attachment")
        }
    }

    private var unavailable: some View {
        ContentUnavailableView("Image unavailable", systemImage: "photo")
    }
}

private struct ZoomableChatImage: UIViewRepresentable {
    let image: CGImage?
    let isSelected: Bool
    let onZoomChanged: (Bool) -> Void

    func makeUIView(context: Context) -> ChatImageScrollView {
        let view = ChatImageScrollView()
        view.onZoomChanged = onZoomChanged
        return view
    }

    func updateUIView(_ view: ChatImageScrollView, context: Context) {
        view.onZoomChanged = onZoomChanged
        view.show(image)
        if !isSelected { view.resetZoomIfNeeded() }
    }
}

final class ChatImageScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var viewport: CGSize = .zero
    private var lastFittedImageSize: CGSize = .zero
    private var reportedZoomed = false
    var onZoomChanged: ((Bool) -> Void)?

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

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var displayedImageFrame: CGRect { imageView.frame }

    static func aspectFittedSize(for imageSize: CGSize, in viewport: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, viewport.width > 0, viewport.height > 0 else {
            return viewport
        }
        let scale = min(viewport.width / imageSize.width, viewport.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    func show(_ image: CGImage?) {
        guard let image else {
            if imageView.image != nil {
                imageView.image = nil
                lastFittedImageSize = .zero
                if !bounds.isEmpty { fitImageToViewport(resetZoom: true) }
            }
            return
        }
        guard imageView.image?.cgImage !== image else { return }
        let nextSize = CGSize(width: image.width, height: image.height)
        let hadImage = imageView.image != nil
        let sameAspect =
            hadImage && lastFittedImageSize.height > 0 && nextSize.height > 0
            && abs((lastFittedImageSize.width / lastFittedImageSize.height) - (nextSize.width / nextSize.height))
                < 0.02
        imageView.image = UIImage(cgImage: image)
        guard !bounds.isEmpty else { return }
        if zoomScale <= minimumZoomScale + 0.01 || !sameAspect {
            fitImageToViewport(resetZoom: !sameAspect)
        }
    }

    func resetZoomIfNeeded() {
        guard zoomScale > minimumZoomScale + 0.01 else { return }
        setZoomScale(minimumZoomScale, animated: false)
        panGestureRecognizer.isEnabled = false
        centerImageView()
        notifyZoomChangedIfNeeded()
    }

    func toggleDoubleTapZoom(at pointInImageView: CGPoint, animated: Bool) {
        let shouldAnimate = animated && !UIAccessibility.isReduceMotionEnabled
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: shouldAnimate)
        } else {
            let targetScale = min(2.5, maximumZoomScale)
            let width = bounds.width / targetScale
            let height = bounds.height / targetScale
            let rect = CGRect(
                x: pointInImageView.x - width / 2,
                y: pointInImageView.y - height / 2,
                width: width,
                height: height
            )
            zoom(to: rect, animated: shouldAnimate)
        }
        if !shouldAnimate {
            scrollViewDidZoom(self)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty else { return }
        if viewport != bounds.size {
            viewport = bounds.size
            fitImageToViewport(resetZoom: true)
        } else {
            centerImageView()
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        panGestureRecognizer.isEnabled = zoomScale > minimumZoomScale + 0.01
        centerImageView()
        notifyZoomChangedIfNeeded()
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard imageView.image != nil else { return }
        let point = recognizer.location(in: imageView)
        toggleDoubleTapZoom(at: point, animated: true)
    }

    private func fitImageToViewport(resetZoom: Bool) {
        if resetZoom { setZoomScale(minimumZoomScale, animated: false) }
        let fitted: CGSize
        if let cgImage = imageView.image?.cgImage {
            let pixelSize = CGSize(width: cgImage.width, height: cgImage.height)
            lastFittedImageSize = pixelSize
            fitted = Self.aspectFittedSize(for: pixelSize, in: viewport)
        } else {
            lastFittedImageSize = .zero
            fitted = viewport
        }
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        panGestureRecognizer.isEnabled = zoomScale > minimumZoomScale + 0.01
        centerImageView()
        notifyZoomChangedIfNeeded()
    }

    private func centerImageView() {
        let insetX = max(0, (bounds.width - contentSize.width) / 2)
        let insetY = max(0, (bounds.height - contentSize.height) / 2)
        imageView.center = CGPoint(x: contentSize.width / 2 + insetX, y: contentSize.height / 2 + insetY)
    }

    private func notifyZoomChangedIfNeeded() {
        let zoomed = zoomScale > minimumZoomScale + 0.01
        guard zoomed != reportedZoomed else { return }
        reportedZoomed = zoomed
        onZoomChanged?(zoomed)
    }
}
