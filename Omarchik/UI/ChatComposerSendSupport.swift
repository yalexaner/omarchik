import Foundation
import SwiftUI
import UIKit

struct ComposerActionMenuSpec {
    let title: String
    let systemImage: String
    let isEnabled: Bool
    var usesCircularPreview = true
    let action: @MainActor () -> Bool
}

final class CircularMenuUIButton: UIButton {
    var usesCircularMenuPreview = false

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        circularTargetedPreview()
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        circularTargetedPreview()
    }

    private func circularTargetedPreview() -> UITargetedPreview? {
        guard usesCircularMenuPreview, window != nil, !bounds.isEmpty else { return nil }
        let params = UIPreviewParameters()
        params.backgroundColor = .clear
        params.visiblePath = UIBezierPath(ovalIn: bounds)
        return UITargetedPreview(view: self, parameters: params)
    }
}

private struct ComposerActionMenuSignature: Equatable {
    let title: String
    let systemImage: String
    let isEnabled: Bool
    let usesCircularPreview: Bool
}

struct ComposerActionButton: UIViewRepresentable {
    let label: String
    let isEnabled: Bool
    var menuSpec: ComposerActionMenuSpec?
    let action: @MainActor () -> Void

    final class Coordinator: NSObject {
        var action: @MainActor () -> Void
        var menuAction: (@MainActor () -> Bool)?
        private var lastMenuSignature: ComposerActionMenuSignature?

        init(action: @escaping @MainActor () -> Void) { self.action = action }

        @MainActor @objc func handleTap() { action() }

        @MainActor
        func applyMenu(_ spec: ComposerActionMenuSpec?, to button: CircularMenuUIButton) {
            menuAction = spec?.action
            let signature = spec.map {
                ComposerActionMenuSignature(
                    title: $0.title, systemImage: $0.systemImage,
                    isEnabled: $0.isEnabled, usesCircularPreview: $0.usesCircularPreview
                )
            }
            guard signature != lastMenuSignature else { return }
            lastMenuSignature = signature
            button.usesCircularMenuPreview = spec?.usesCircularPreview ?? false
            button.showsMenuAsPrimaryAction = false
            guard let spec else {
                button.menu = nil
                button.accessibilityCustomActions = nil
                return
            }
            let menuItem = UIAction(
                title: spec.title,
                image: UIImage(systemName: spec.systemImage),
                attributes: spec.isEnabled ? [] : [.disabled]
            ) { [weak self] _ in
                _ = self?.menuAction?()
            }
            button.menu = UIMenu(children: [menuItem])
            if spec.isEnabled {
                button.accessibilityCustomActions = [
                    UIAccessibilityCustomAction(name: spec.title) { [weak self] _ in
                        self?.menuAction?() ?? false
                    }
                ]
            } else {
                button.accessibilityCustomActions = nil
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeUIView(context: Context) -> CircularMenuUIButton {
        let button = CircularMenuUIButton(frame: .zero)
        button.backgroundColor = .clear
        button.addTarget(context.coordinator, action: #selector(Coordinator.handleTap), for: .primaryActionTriggered)
        button.accessibilityLabel = label
        button.isEnabled = isEnabled
        context.coordinator.applyMenu(menuSpec, to: button)
        return button
    }

    func updateUIView(_ button: CircularMenuUIButton, context: Context) {
        context.coordinator.action = action
        button.accessibilityLabel = label
        button.isEnabled = isEnabled
        context.coordinator.applyMenu(menuSpec, to: button)
    }
}

struct ChatComposerPresentation: Equatable, Sendable {
    static let maximumDraftImages = 8

    let connectionState: ConnectionState
    var isProbing = false
    var reconnectGraceActive = false
    var text = ""
    var imageCount = 0
    var hasActiveDictation = false
    var hasRestorableDrafts = false

    var shouldShowComposer: Bool {
        connectionState == .connected || reconnectGraceActive || !text.isEmpty || imageCount > 0
            || hasActiveDictation || hasRestorableDrafts
    }

    func canSend(sending: Bool = false, importing: Bool = false, pendingPastes: Int = 0) -> Bool {
        guard connectionState == .connected, !isProbing, !sending, !importing, pendingPastes == 0,
            imageCount <= Self.maximumDraftImages
        else {
            return false
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || imageCount > 0
    }

    func canStop(stopping: Bool = false) -> Bool {
        connectionState == .connected && !isProbing && !stopping
    }
}

enum ChatComposerDraftMerge {
    enum Result: Equatable {
        case merged(text: String, images: [DraftImage], selectionUTF16: NSRange?)
        case imageLimitExceeded
    }

    static func merge(
        _ draft: RestorableDraft, into currentText: String, images currentImages: [DraftImage],
        selectionUTF16: NSRange?, maxImages: Int = ChatComposerPresentation.maximumDraftImages
    ) -> Result {
        guard draft.images.count + currentImages.count <= maxImages else { return .imageLimitExceeded }
        let mergedImages = draft.images + currentImages
        let mergedText: String
        let nextSelection: NSRange?
        if draft.text.isEmpty {
            mergedText = currentText
            nextSelection = selectionUTF16
        } else if currentText.isEmpty {
            mergedText = draft.text
            nextSelection = NSRange(location: (draft.text as NSString).length, length: 0)
        } else {
            mergedText = draft.text + "\n" + currentText
            let shift = (draft.text as NSString).length + 1
            if let selectionUTF16, selectionUTF16.location != NSNotFound {
                nextSelection = NSRange(location: selectionUTF16.location + shift, length: selectionUTF16.length)
            } else {
                nextSelection = NSRange(location: (mergedText as NSString).length, length: 0)
            }
        }
        return .merged(text: mergedText, images: mergedImages, selectionUTF16: nextSelection)
    }
}

struct RestorableDraftBar: View {
    let draft: RestorableDraft
    let canRetry: Bool
    let onPrimaryAction: @MainActor () -> Void
    let onDiscard: @MainActor () -> Void

    var body: some View {
        let isInconclusive = draft.kind == .inconclusiveAmbiguous
        let actionEnabled = isInconclusive ? canRetry : true
        let actionTitle = isInconclusive ? "Retry" : "Restore"
        let actionAccessibilityLabel = isInconclusive ? "Retry unconfirmed message" : "Restore unsent message"
        let discardLabel = isInconclusive ? "Discard unconfirmed message" : "Discard unsent message"

        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(isInconclusive ? "Delivery couldn’t be confirmed" : "Unsent draft saved")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(isInconclusive ? .orange : .secondary)
                    .lineLimit(1)
                Text(previewSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(actionTitle)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(actionEnabled ? Color.white : Color.secondary)
                .accessibilityHidden(true)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .overlay {
                    ComposerActionButton(
                        label: actionAccessibilityLabel, isEnabled: actionEnabled, action: onPrimaryAction
                    )
                }
                .contentShape(.capsule)
                .glassEffect(
                    actionEnabled ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                    in: .capsule
                )
                .disabled(!actionEnabled)
            Button(action: onDiscard) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(.circle)
            }
            .accessibilityLabel(discardLabel)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
    }

    private var previewSummary: String {
        let singleLine =
            draft.text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let imagePart: String? =
            switch draft.images.count {
            case 0: nil
            case 1: "1 image"
            default: "\(draft.images.count) images"
            }
        switch (singleLine.isEmpty, imagePart) {
        case (false, let img?): return "\(singleLine) · \(img)"
        case (false, nil): return singleLine
        case (true, let img?): return img
        case (true, nil): return "Empty draft"
        }
    }
}
