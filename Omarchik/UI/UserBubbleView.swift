import UIKit

@MainActor
final class UserBubbleView: UIView, UIContextMenuInteractionDelegate {
    private nonisolated static let horizontalPadding: CGFloat = 14
    private nonisolated static let verticalPadding: CGFloat = 10
    private nonisolated static let cornerRadius: CGFloat = 22
    private nonisolated static let chevronSpacing: CGFloat = 4
    private nonisolated static let maxWidthFraction: CGFloat = 0.75

    struct Metrics: Equatable {
        let textWidth: CGFloat
        let collapsedTextHeight: CGFloat
        let fullTextHeight: CGFloat
        let chevronSize: CGSize
        let isTruncated: Bool
        let isCollapsible: Bool

        var bubbleWidth: CGFloat { textWidth + UserBubbleView.horizontalPadding * 2 }
        func textHeight(expanded: Bool) -> CGFloat { expanded ? fullTextHeight : collapsedTextHeight }
        func bubbleHeight(expanded: Bool) -> CGFloat {
            let chevronExtra = isCollapsible ? (UserBubbleView.chevronSpacing + chevronSize.height) : 0
            return UserBubbleView.verticalPadding * 2 + textHeight(expanded: expanded) + chevronExtra
        }
    }

    let textClipView = UIView()
    let collapsedLabel = UILabel()
    let expandedLabel = UILabel()
    let chevronView = UIImageView()

    private(set) var text = ""
    private(set) var isExpanded = false
    private(set) var isCollapsible = false
    private(set) var lastMeasuredRowWidth: CGFloat = 0
    private(set) var lastMetrics: Metrics?
    private var lastContentSizeCategory: UIContentSizeCategory?

    var onToggle: (() -> Void)?
    var onSelectText: ((String) -> Void)?
    var onMetricsDidChange: (() -> Void)?
    private lazy var tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))

    static let bubbleFillColor = UIColor { traits in
        let foreground = UIColor.secondaryLabel.resolvedColor(with: traits)
        let background = UIColor.systemBackground.resolvedColor(with: traits)
        var fgRed: CGFloat = 0
        var fgGreen: CGFloat = 0
        var fgBlue: CGFloat = 0
        var fgAlpha: CGFloat = 0
        var bgRed: CGFloat = 0
        var bgGreen: CGFloat = 0
        var bgBlue: CGFloat = 0
        var bgAlpha: CGFloat = 0
        guard foreground.getRed(&fgRed, green: &fgGreen, blue: &fgBlue, alpha: &fgAlpha),
            background.getRed(&bgRed, green: &bgGreen, blue: &bgBlue, alpha: &bgAlpha)
        else { return background }
        let alpha = fgAlpha * 0.14
        let inverse = 1 - alpha
        return UIColor(
            red: fgRed * alpha + bgRed * inverse,
            green: fgGreen * alpha + bgGreen * inverse,
            blue: fgBlue * alpha + bgBlue * inverse,
            alpha: 1
        )
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Self.bubbleFillColor
        layer.cornerRadius = Self.cornerRadius
        layer.cornerCurve = .continuous
        clipsToBounds = true

        textClipView.backgroundColor = .clear
        textClipView.clipsToBounds = true
        textClipView.isUserInteractionEnabled = false
        textClipView.isAccessibilityElement = false
        textClipView.accessibilityElementsHidden = true
        addSubview(textClipView)

        configureLabel(collapsedLabel, numberOfLines: 4, lineBreakMode: .byTruncatingTail)
        configureLabel(expandedLabel, numberOfLines: 0, lineBreakMode: .byWordWrapping)
        textClipView.addSubview(collapsedLabel)
        textClipView.addSubview(expandedLabel)

        chevronView.tintColor = .secondaryLabel
        chevronView.contentMode = .center
        chevronView.isUserInteractionEnabled = false
        chevronView.isAccessibilityElement = false
        chevronView.accessibilityElementsHidden = true
        addSubview(chevronView)

        isAccessibilityElement = true
        addGestureRecognizer(tapGesture)
        addInteraction(UIContextMenuInteraction(delegate: self))
        applyFonts()
        let traits: [UITrait] = [UITraitPreferredContentSizeCategory.self, UITraitLayoutDirection.self]
        registerForTraitChanges(traits) { (self: UserBubbleView, _) in self.handleTraitChange() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(text: String, isExpanded: Bool, onToggle: (() -> Void)?, onSelectText: ((String) -> Void)?) {
        let textChanged = self.text != text
        (self.text, self.isExpanded, self.onToggle, self.onSelectText) = (text, isExpanded, onToggle, onSelectText)
        if textChanged {
            collapsedLabel.text = text
            expandedLabel.text = text
            lastMetrics = nil
        }
        applyFontsIfNeeded()
        if lastMeasuredRowWidth > 0 { _ = metrics(forRowWidth: lastMeasuredRowWidth, isExpanded: isExpanded) }
        updateAccessibility()
    }

    func setExpandedState(_ expanded: Bool) {
        isExpanded = expanded
        if lastMeasuredRowWidth > 0 { _ = metrics(forRowWidth: lastMeasuredRowWidth, isExpanded: expanded) }
        updateAccessibility()
    }

    func metrics(forRowWidth rowWidth: CGFloat, isExpanded: Bool) -> Metrics {
        let effectiveRowWidth = max(1, rowWidth)
        applyFontsIfNeeded()
        if let cached = lastMetrics, abs(lastMeasuredRowWidth - effectiveRowWidth) < 0.5 {
            if cached.isCollapsible == (cached.isTruncated || isExpanded) {
                isCollapsible = cached.isCollapsible
                return cached
            }
        }
        let maxWidth = floor(effectiveRowWidth * Self.maxWidthFraction)
        let maxTextWidth = max(1, maxWidth - Self.horizontalPadding * 2)
        let limit = CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude)
        let collapsedSize = collapsedLabel.sizeThatFits(limit)
        let fullSize = expandedLabel.sizeThatFits(limit)
        let isTruncated = fullSize.height > collapsedSize.height + 1
        let collapsible = isTruncated || isExpanded
        let rawChevron = chevronView.image?.size ?? .zero
        let chevronSize = CGSize(width: ceil(rawChevron.width), height: ceil(rawChevron.height))
        let measuredTextWidth: CGFloat =
            collapsible
            ? max(chevronSize.width, ceil(min(maxTextWidth, max(collapsedSize.width, fullSize.width))))
            : ceil(min(maxTextWidth, fullSize.width))
        let computed = Metrics(
            textWidth: max(1, measuredTextWidth),
            collapsedTextHeight: max(1, ceil(collapsedSize.height)),
            fullTextHeight: max(1, ceil(fullSize.height)),
            chevronSize: chevronSize, isTruncated: isTruncated, isCollapsible: collapsible
        )
        lastMeasuredRowWidth = effectiveRowWidth
        lastMetrics = computed
        isCollapsible = collapsible
        updateAccessibility()
        return computed
    }

    func measuredSize(forRowWidth rowWidth: CGFloat, isExpanded: Bool) -> CGSize {
        let computed = metrics(forRowWidth: rowWidth, isExpanded: isExpanded)
        return CGSize(width: computed.bubbleWidth, height: computed.bubbleHeight(expanded: isExpanded))
    }

    func applyLayout(forRowWidth rowWidth: CGFloat, isExpanded: Bool) {
        self.isExpanded = isExpanded
        let computed = metrics(forRowWidth: rowWidth, isExpanded: isExpanded)
        let targetTextHeight = computed.textHeight(expanded: isExpanded)
        textClipView.frame = CGRect(
            x: Self.horizontalPadding, y: Self.verticalPadding, width: computed.textWidth, height: targetTextHeight
        )
        let collapsedFrame = CGRect(x: 0, y: 0, width: computed.textWidth, height: computed.collapsedTextHeight)
        let expandedFrame = CGRect(x: 0, y: 0, width: computed.textWidth, height: computed.fullTextHeight)
        if collapsedLabel.frame != collapsedFrame { collapsedLabel.frame = collapsedFrame }
        if expandedLabel.frame != expandedFrame { expandedLabel.frame = expandedFrame }

        let showCollapsed = computed.isCollapsible && !isExpanded
        collapsedLabel.alpha = showCollapsed ? 1 : 0
        expandedLabel.alpha = showCollapsed ? 0 : 1

        chevronView.isHidden = !computed.isCollapsible
        if computed.isCollapsible {
            let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let chevronX =
                isRTL
                ? Self.horizontalPadding + computed.chevronSize.width / 2
                : computed.bubbleWidth - Self.horizontalPadding - computed.chevronSize.width / 2
            let chevronY =
                Self.verticalPadding + targetTextHeight + Self.chevronSpacing + computed.chevronSize.height / 2
            chevronView.bounds = CGRect(origin: .zero, size: computed.chevronSize)
            chevronView.center = CGPoint(x: chevronX, y: chevronY)
            chevronView.transform = isExpanded ? CGAffineTransform(rotationAngle: .pi) : .identity
        } else {
            chevronView.transform = .identity
        }
        updateAccessibility()
    }

    func triggerToggle() {
        guard isCollapsible else { return }
        onToggle?()
    }

    func resetAnimationsForReuse() {
        for view in [self, textClipView, collapsedLabel, expandedLabel, chevronView] {
            view.layer.removeAllAnimations()
        }
    }

    override func accessibilityActivate() -> Bool {
        guard isCollapsible else { return false }
        onToggle?()
        return true
    }

    @objc private func handleTap() { triggerToggle() }

    private func configureLabel(_ label: UILabel, numberOfLines: Int, lineBreakMode: NSLineBreakMode) {
        label.backgroundColor = .clear
        label.textColor = .label
        label.numberOfLines = numberOfLines
        label.lineBreakMode = lineBreakMode
        label.textAlignment = .natural
        label.isUserInteractionEnabled = false
        label.isAccessibilityElement = false
        label.accessibilityElementsHidden = true
    }

    private func applyFontsIfNeeded() {
        guard lastContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        applyFonts()
    }

    private func applyFonts() {
        lastContentSizeCategory = traitCollection.preferredContentSizeCategory
        let bodyFont = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        collapsedLabel.font = bodyFont
        expandedLabel.font = bodyFont
        let caption2 = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection)
        let chevronFont = UIFont.systemFont(ofSize: caption2.pointSize, weight: .semibold)
        chevronView.image = UIImage(
            systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(font: chevronFont)
        )
        lastMetrics = nil
    }

    private func handleTraitChange() {
        applyFonts()
        if lastMeasuredRowWidth > 0 { applyLayout(forRowWidth: lastMeasuredRowWidth, isExpanded: isExpanded) }
        onMetricsDidChange?()
    }

    private func updateAccessibility() {
        tapGesture.isEnabled = isCollapsible
        isAccessibilityElement = !isHidden && !text.isEmpty
        accessibilityLabel = text
        accessibilityTraits = isCollapsible ? [.button] : []
        accessibilityHint = isCollapsible ? (isExpanded ? "Double tap to collapse" : "Double tap to expand") : nil
        accessibilityCustomActions =
            isCollapsible
            ? [
                UIAccessibilityCustomAction(name: isExpanded ? "Collapse" : "Expand") { [weak self] _ in
                    guard let self, self.isCollapsible else { return false }
                    self.onToggle?()
                    return true
                }
            ]
            : nil
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard !text.isEmpty else { return nil }
        let copiedText = text
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var actions = [
                UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = copiedText
                }
            ]
            if let onSelectText = self?.onSelectText {
                actions.append(
                    UIAction(title: "Select Text", image: UIImage(systemName: "text.cursor")) { _ in
                        onSelectText(copiedText)
                    }
                )
            }
            return UIMenu(children: actions)
        }
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? { roundedPreview() }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? { roundedPreview() }

    private func roundedPreview() -> UITargetedPreview? {
        guard window != nil, !bounds.isEmpty else { return nil }
        let radius = min(Self.cornerRadius, min(bounds.width, bounds.height) / 2)
        let path = UIBezierPath(roundedRect: bounds, cornerRadius: radius)
        let params = UIPreviewParameters()
        params.visiblePath = path
        params.shadowPath = path
        params.backgroundColor = Self.bubbleFillColor
        return UITargetedPreview(view: self, parameters: params)
    }
}
