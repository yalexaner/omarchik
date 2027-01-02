import SwiftUI
import UIKit

@MainActor
struct UserImageStripHostView: View {
    let images: [ChatImageAttachment]
    let isConnected: Bool
    let loadImage: ChatImageFetch?
    let onOpenImage: ((PresentedChatImage) -> Void)?
    let stateKey: String
    let uiState: ChatTranscriptUIState
    let onHeightChange: (CGFloat) -> Void
    @State private var lastHeight: CGFloat?

    var body: some View {
        ChatImageStripView(
            images: images, isConnected: isConnected, loadImage: loadImage,
            onOpenImage: onOpenImage, stateKey: stateKey, uiState: uiState
        )
        .frame(maxWidth: .infinity, alignment: .trailing)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: { newHeight in
            guard lastHeight.map({ abs(newHeight - $0) >= 0.5 }) ?? true else { return }
            lastHeight = newHeight
            onHeightChange(newHeight)
        }
    }
}

@MainActor
final class TranscriptUserCell: UICollectionViewCell, TranscriptManagedCell {
    private static let imageToBubbleSpacing: CGFloat = 4

    let bubbleView = UserBubbleView()
    private(set) var imageHostingController: UIHostingController<UserImageStripHostView>?
    private(set) var cellID: TranscriptCellID?
    private(set) var rowID = ""
    private(set) var configuredMessage: ChatMessage?
    private(set) var configuredIsConnected = true
    private(set) var isExpanded = false

    private var consolidatedText = ""
    private var images: [ChatImageAttachment] = []
    private var deferringToggleVisualLayout = false
    private weak var ownerController: ChatTranscriptViewController?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        clipsToBounds = false
        contentView.clipsToBounds = false
        isAccessibilityElement = false
        contentView.addSubview(bubbleView)
        bubbleView.onMetricsDidChange = { [weak self] in self?.notifyPassiveHeightChange() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        layer.removeAllAnimations()
        contentView.layer.removeAllAnimations()
        bubbleView.resetAnimationsForReuse()
        detachHostingController()
        (rowID, configuredMessage, configuredIsConnected, isExpanded) = ("", nil, true, false)
        (consolidatedText, images, deferringToggleVisualLayout, ownerController) = ("", [], false, nil)
    }

    func configure(
        cellID: TranscriptCellID, message: ChatMessage,
        isConnected: Bool, isExpanded: Bool, in controller: ChatTranscriptViewController
    ) {
        guard case .row(_, let rowID) = cellID else { return }
        (self.cellID, self.rowID, ownerController) = (cellID, rowID, controller)
        clipsToBounds = false
        contentView.clipsToBounds = false
        applyContent(message: message, isConnected: isConnected, isExpanded: isExpanded, in: controller)
    }

    @discardableResult
    func updateIfNeeded(
        cellID: TranscriptCellID, message: ChatMessage,
        isConnected: Bool, isExpanded: Bool, in controller: ChatTranscriptViewController
    ) -> Bool {
        guard self.cellID == cellID, case .row(_, let rowID) = cellID, self.rowID == rowID else { return false }
        if configuredMessage == message, configuredIsConnected == isConnected, self.isExpanded == isExpanded {
            return false
        }
        ownerController = controller
        applyContent(message: message, isConnected: isConnected, isExpanded: isExpanded, in: controller)
        return true
    }

    func prepareForToggle(isExpanded: Bool, deferVisualLayout: Bool = false) {
        self.isExpanded = isExpanded
        deferringToggleVisualLayout = deferVisualLayout
        bubbleView.setExpandedState(isExpanded)
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func commitToggleVisualLayout() {
        deferringToggleVisualLayout = false
        setNeedsLayout()
        layoutIfNeeded()
    }

    func textBubbleTopOffset(forWidth width: CGFloat) -> CGFloat {
        let stripHeight = measuredImageStripHeight(forWidth: width)
        return stripHeight > 0 ? stripHeight + Self.imageToBubbleSpacing : 0
    }

    func measuredHeight(forWidth width: CGFloat) -> CGFloat { measuredSize(forWidth: width).height }

    func attachIfNeeded(to parent: UIViewController) {
        guard let imageHostingController else { return }
        attachImageHost(imageHostingController, to: parent)
    }

    func detachHostingController() {
        cellID = nil
        detachImageHostOnly()
    }

    func prepareForLayoutFlush() {
        if bounds.width > 0, abs(contentView.bounds.width - bounds.width) > 0.5 {
            contentView.bounds.size.width = bounds.width
        }
        imageHostingController?.view.invalidateIntrinsicContentSize()
        imageHostingController?.view.setNeedsLayout()
        imageHostingController?.view.layoutIfNeeded()
        setNeedsLayout()
        layoutIfNeeded()
    }

    func needsLayoutHeightUpdate(currentHeight: CGFloat, width: CGFloat) -> Bool {
        width > 0 && abs(measuredSize(forWidth: width).height - currentHeight) >= 0.5
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !deferringToggleVisualLayout else { return }
        let width = contentView.bounds.width
        guard width > 0 else { return }
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        var bubbleTopY: CGFloat = 0
        if let imageHost = imageHostingController {
            let stripHeight = measuredImageStripHeight(forWidth: width)
            imageHost.view.frame = CGRect(x: 0, y: 0, width: width, height: stripHeight)
            if stripHeight > 0 { bubbleTopY = stripHeight + Self.imageToBubbleSpacing }
        }
        if consolidatedText.isEmpty {
            bubbleView.isHidden = true
            bubbleView.isAccessibilityElement = false
        } else {
            bubbleView.isHidden = false
            let bubbleSize = bubbleView.measuredSize(forRowWidth: width, isExpanded: isExpanded)
            let bubbleX = isRTL ? 0 : max(0, width - bubbleSize.width)
            bubbleView.frame = CGRect(x: bubbleX, y: bubbleTopY, width: bubbleSize.width, height: bubbleSize.height)
            bubbleView.applyLayout(forRowWidth: width, isExpanded: isExpanded)
        }
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize, withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let width = targetSize.width > 0 ? targetSize.width : bounds.width
        guard width > 0 else {
            return super.systemLayoutSizeFitting(
                targetSize, withHorizontalFittingPriority: horizontalFittingPriority,
                verticalFittingPriority: verticalFittingPriority
            )
        }
        return measuredSize(forWidth: width)
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        guard let attributes = layoutAttributes.copy() as? UICollectionViewLayoutAttributes else {
            return layoutAttributes
        }
        let width = attributes.size.width > 0 ? attributes.size.width : bounds.width
        if width > 0 { attributes.frame.size = measuredSize(forWidth: width) }
        return attributes
    }

    private func applyContent(
        message: ChatMessage, isConnected: Bool, isExpanded: Bool, in controller: ChatTranscriptViewController
    ) {
        deferringToggleVisualLayout = false
        (configuredMessage, configuredIsConnected, self.isExpanded) = (message, isConnected, isExpanded)
        let parts = ChatMessageParts(message.content, messageID: message.id)
        images = parts.images
        consolidatedText = parts.otherBlocks.compactMap { block -> String? in
            if case .text(let value) = block, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
            return nil
        }.joined(separator: "\n\n")

        if images.isEmpty {
            detachImageHostOnly()
        } else {
            let rootView = UserImageStripHostView(
                images: images, isConnected: isConnected, loadImage: controller.loadImage,
                onOpenImage: controller.onOpenImage,
                stateKey: ChatTranscriptUIState.scopedKey(rowID: rowID, child: "user-images"),
                uiState: controller.uiState, onHeightChange: { [weak self] _ in self?.notifyPassiveHeightChange() }
            )
            if let existing = imageHostingController {
                attachImageHost(existing, to: controller)
                existing.rootView = rootView
                existing.view.invalidateIntrinsicContentSize()
            } else {
                let host = UIHostingController(rootView: rootView)
                host.safeAreaRegions = []
                host.sizingOptions = .intrinsicContentSize
                host.view.backgroundColor = .clear
                imageHostingController = host
                attachImageHost(host, to: controller)
            }
        }
        let currentCellID = cellID
        let selectHandler: ((String) -> Void)? =
            controller.onSelectText == nil ? nil : { [weak controller] text in controller?.onSelectText?(text) }
        bubbleView.isHidden = consolidatedText.isEmpty
        bubbleView.configure(
            text: consolidatedText, isExpanded: isExpanded,
            onToggle: { [weak controller] in
                guard let currentCellID else { return }
                controller?.animateUserBubbleResize(rowID: currentCellID)
            },
            onSelectText: selectHandler
        )
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private func measuredImageStripHeight(forWidth width: CGFloat) -> CGFloat {
        guard let imageHost = imageHostingController, !images.isEmpty else { return 0 }
        let fitting = imageHost.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        return fitting.height.isFinite ? ceil(max(0, fitting.height)) : 0
    }

    private func measuredSize(forWidth width: CGFloat) -> CGSize {
        let stripHeight = measuredImageStripHeight(forWidth: width)
        let bubbleHeight =
            consolidatedText.isEmpty ? 0 : bubbleView.measuredSize(forRowWidth: width, isExpanded: isExpanded).height
        let total =
            stripHeight > 0 && bubbleHeight > 0
            ? stripHeight + Self.imageToBubbleSpacing + bubbleHeight
            : max(1, stripHeight + bubbleHeight)
        return CGSize(width: width, height: ceil(total))
    }

    private func notifyPassiveHeightChange() {
        let width = bounds.width > 0 ? bounds.width : contentView.bounds.width
        guard width > 0, let cellID else { return }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        ownerController?.enqueuePassiveRowFlush(rowID: cellID, measuredHeight: measuredSize(forWidth: width).height)
    }

    private func attachImageHost(_ host: UIHostingController<UserImageStripHostView>, to parent: UIViewController) {
        let alreadyParented = host.parent === parent
        if !alreadyParented {
            if host.parent != nil {
                host.willMove(toParent: nil)
                host.removeFromParent()
            }
            parent.addChild(host)
        }
        if host.view.superview !== contentView {
            host.view.removeFromSuperview()
            contentView.addSubview(host.view)
        }
        if !alreadyParented { host.didMove(toParent: parent) }
    }

    private func detachImageHostOnly() {
        guard let imageHostingController else { return }
        if imageHostingController.parent != nil { imageHostingController.willMove(toParent: nil) }
        imageHostingController.viewIfLoaded?.removeFromSuperview()
        if imageHostingController.parent != nil { imageHostingController.removeFromParent() }
        self.imageHostingController = nil
    }
}
