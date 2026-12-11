import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PasteableTextView: UIViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    let maximumImages: Int
    let onPasteStart: () -> Int
    let onImages: (Int, [Data], Bool, Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ImagePasteTextView {
        let view = ImagePasteTextView()
        view.delegate = context.coordinator
        view.isEditable = isEditable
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
        view.maximumImages = maximumImages
        view.onPasteStart = onPasteStart
        view.onImages = onImages
        return view
    }

    func updateUIView(_ view: ImagePasteTextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text }
        view.isEditable = isEditable
        view.maximumImages = maximumImages
        view.onPasteStart = onPasteStart
        view.onImages = onImages
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ImagePasteTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let maxHeight = CGFloat(132)
        return CGSize(width: width, height: min(max(44, measured.height), maxHeight))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PasteableTextView
        init(_ parent: PasteableTextView) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
            textView.invalidateIntrinsicContentSize()
        }
    }
}

final class ImagePasteTextView: UITextView {
    var maximumImages = 8
    var onPasteStart: (() -> Int)?
    var onImages: ((Int, [Data], Bool, Int) -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return isEditable }
        return super.canPerformAction(action, withSender: sender)
    }

    override var keyCommands: [UIKeyCommand]? {
        let paste = UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(paste(_:)))
        return [paste] + (super.keyCommands ?? [])
    }

    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        let providers = UIPasteboard.general.itemProviders
        if providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) {
            paste(itemProviders: providers)
        } else {
            super.paste(sender)
        }
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard isEditable else { return }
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
