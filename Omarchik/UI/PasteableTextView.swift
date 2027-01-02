import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct VoiceSelectionRequest: Equatable, Sendable {
    let token: Int
    let selectionUTF16: NSRange
}

@MainActor
final class VoiceSelectionTokenTracker {
    private(set) var lastAppliedToken = 0

    func shouldApply(_ request: VoiceSelectionRequest) -> Bool {
        guard request.token > lastAppliedToken else { return false }
        lastAppliedToken = request.token
        return true
    }
}

struct PasteableTextView: UIViewRepresentable {
    static let minHeight: CGFloat = 44
    static let maxHeight: CGFloat = 240

    @Binding var text: String
    let acceptsEdits: Bool
    let maximumImages: Int
    var resignFocusToken: Int = 0
    var selectionRequest: VoiceSelectionRequest?
    var selectionTracker: VoiceSelectionTokenTracker?
    var onSelectionChange: ((NSRange) -> Void)?
    let onPasteStart: () -> Int
    let onImages: (Int, [Data], Bool, Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ImagePasteTextView {
        let view = ImagePasteTextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.textColor = .label
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        view.pasteConfiguration = UIPasteConfiguration(
            acceptableTypeIdentifiers: [UTType.image.identifier, UTType.plainText.identifier]
        )
        view.accessibilityLabel = "Message"
        applyConfiguration(to: view)
        onSelectionChange?(view.selectedRange)
        return view
    }

    func updateUIView(_ view: ImagePasteTextView, context: Context) {
        context.coordinator.parent = self
        applyConfiguration(to: view)
    }

    func applyConfiguration(to view: ImagePasteTextView) {
        view.isApplyingConfiguration = true
        defer { view.isApplyingConfiguration = false }
        let shouldResign = view.lastResignFocusToken.map { $0 != resignFocusToken } ?? false
        view.lastResignFocusToken = resignFocusToken
        if view.text != text {
            view.text = text
            view.invalidateIntrinsicContentSize()
        }
        view.updatePlaceholderInsets()
        view.updatePlaceholderVisibility()
        view.isEditable = true
        view.acceptsEdits = acceptsEdits
        view.maximumImages = maximumImages
        view.onPasteStart = onPasteStart
        view.onImages = onImages
        if let selectionRequest, shouldApplySelection(selectionRequest, on: view) {
            let clamped = clampSelection(selectionRequest.selectionUTF16, length: (view.text as NSString).length)
            view.selectedRange = clamped
            view.scrollRangeToVisible(clamped)
        }
        if shouldResign, view.isFirstResponder { view.resignFirstResponder() }
    }

    private func shouldApplySelection(_ request: VoiceSelectionRequest, on view: ImagePasteTextView) -> Bool {
        if let selectionTracker {
            let apply = selectionTracker.shouldApply(request)
            if apply { view.lastAppliedSelectionToken = request.token }
            return apply
        }
        guard request.token > (view.lastAppliedSelectionToken ?? 0) else { return false }
        view.lastAppliedSelectionToken = request.token
        return true
    }

    private func clampSelection(_ range: NSRange, length: Int) -> NSRange {
        guard range.location != NSNotFound else { return NSRange(location: length, length: 0) }
        let start = min(max(0, range.location), length)
        let clampedLength = min(max(0, range.length), length - start)
        return NSRange(location: start, length: clampedLength)
    }

    static func fittedHeight(for uiView: ImagePasteTextView, width: CGFloat) -> CGFloat {
        let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return min(max(minHeight, measured.height), maxHeight)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ImagePasteTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return CGSize(width: width, height: Self.fittedHeight(for: uiView, width: width))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PasteableTextView
        init(_ parent: PasteableTextView) { self.parent = parent }

        func textView(
            _ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String
        ) -> Bool {
            parent.acceptsEdits
        }

        func textViewDidChange(_ textView: UITextView) {
            let pasteView = textView as? ImagePasteTextView
            guard parent.acceptsEdits else {
                if textView.text != parent.text {
                    textView.text = parent.text
                    textView.invalidateIntrinsicContentSize()
                }
                pasteView?.updatePlaceholderVisibility()
                return
            }
            parent.text = textView.text ?? ""
            pasteView?.updatePlaceholderVisibility()
            textView.invalidateIntrinsicContentSize()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard (textView as? ImagePasteTextView)?.isApplyingConfiguration != true else { return }
            parent.onSelectionChange?(textView.selectedRange)
        }
    }
}

final class ImagePasteTextView: UITextView {
    private struct PlaceholderConstraints {
        let top: NSLayoutConstraint
        let leading: NSLayoutConstraint
        let trailing: NSLayoutConstraint
    }

    let placeholderLabel = UILabel()
    private var placeholderConstraints: PlaceholderConstraints?
    var lastResignFocusToken: Int?
    var lastAppliedSelectionToken: Int?
    var isApplyingConfiguration = false
    var acceptsEdits = true
    var maximumImages = 8
    var onPasteStart: (() -> Int)?
    var onImages: ((Int, [Data], Bool, Int) -> Void)?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configurePlaceholder()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var font: UIFont? {
        didSet { placeholderLabel.font = font ?? .preferredFont(forTextStyle: .body) }
    }

    override var textContainerInset: UIEdgeInsets {
        didSet { updatePlaceholderInsets() }
    }

    private func configurePlaceholder() {
        placeholderLabel.text = "Message"
        placeholderLabel.textColor = .secondaryLabel
        placeholderLabel.font = font ?? .preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.numberOfLines = 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)
        let top = placeholderLabel.topAnchor.constraint(
            equalTo: frameLayoutGuide.topAnchor, constant: textContainerInset.top
        )
        let leading = placeholderLabel.leadingAnchor.constraint(
            equalTo: frameLayoutGuide.leadingAnchor,
            constant: textContainerInset.left + textContainer.lineFragmentPadding
        )
        let trailing = placeholderLabel.trailingAnchor.constraint(
            lessThanOrEqualTo: frameLayoutGuide.trailingAnchor,
            constant: -(textContainerInset.right + textContainer.lineFragmentPadding)
        )
        NSLayoutConstraint.activate([top, leading, trailing])
        placeholderConstraints = PlaceholderConstraints(top: top, leading: leading, trailing: trailing)
        updatePlaceholderVisibility()
    }

    func updatePlaceholderInsets() {
        guard let placeholderConstraints else { return }
        placeholderConstraints.top.constant = textContainerInset.top
        placeholderConstraints.leading.constant = textContainerInset.left + textContainer.lineFragmentPadding
        placeholderConstraints.trailing.constant = -(textContainerInset.right + textContainer.lineFragmentPadding)
    }

    func updatePlaceholderVisibility() {
        placeholderLabel.isHidden = !(text ?? "").isEmpty
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return isEditable && acceptsEdits }
        if !acceptsEdits, action == #selector(cut(_:)) || action == #selector(delete(_:)) {
            return false
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override var keyCommands: [UIKeyCommand]? {
        let paste = UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(paste(_:)))
        return [paste] + (super.keyCommands ?? [])
    }

    override func cut(_ sender: Any?) {
        guard isEditable, acceptsEdits else { return }
        super.cut(sender)
    }

    override func delete(_ sender: Any?) {
        guard isEditable, acceptsEdits else { return }
        super.delete(sender)
    }

    override func paste(_ sender: Any?) {
        guard isEditable, acceptsEdits else { return }
        let providers = UIPasteboard.general.itemProviders
        if providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) {
            paste(itemProviders: providers)
        } else {
            super.paste(sender)
        }
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard isEditable, acceptsEdits else { return }
        let images = itemProviders.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        guard !images.isEmpty else {
            super.paste(itemProviders: itemProviders)
            return
        }
        let textProviders = itemProviders.filter {
            !$0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                && $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }
        if !textProviders.isEmpty {
            super.paste(itemProviders: textProviders)
        }
        let generation = onPasteStart?() ?? 0
        let completion = onImages
        let overflowed = images.count > maximumImages
        let providers = Array(images.prefix(maximumImages))
        Task { @MainActor in
            var data: [Data] = []
            for provider in providers {
                if let image = await loadImage(from: provider) { data.append(image) }
            }
            completion?(generation, data, overflowed, providers.count - data.count)
        }
    }

    private func loadImage(from provider: NSItemProvider) async -> Data? {
        let identifier =
            provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .image) == true
            } ?? UTType.image.identifier
        return await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }
}
