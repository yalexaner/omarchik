import SwiftUI
import UIKit

@MainActor
final class TranscriptRowCell: UICollectionViewCell {
    private(set) var hostingController: UIHostingController<TranscriptHostedRow>?
    private(set) var cellID: TranscriptCellID?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        clipsToBounds = true
        contentView.clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        cellID = nil
    }

    func configure(cellID: TranscriptCellID, rootView: TranscriptHostedRow, parent: UIViewController) {
        self.cellID = cellID
        clipsToBounds = true
        contentView.clipsToBounds = true
        if let hostingController {
            attach(hostingController, to: parent)
            hostingController.rootView = rootView
            hostingController.view.invalidateIntrinsicContentSize()
            return
        }
        let host = UIHostingController(rootView: rootView)
        host.safeAreaRegions = []
        host.sizingOptions = .intrinsicContentSize
        host.view.backgroundColor = .clear
        host.view.clipsToBounds = false
        host.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController = host
        attach(host, to: parent)
    }

    func attachIfNeeded(to parent: UIViewController) {
        guard let hostingController else { return }
        attach(hostingController, to: parent)
    }

    func detachHostingController() {
        cellID = nil
        guard let hostingController else { return }
        if hostingController.parent != nil { hostingController.willMove(toParent: nil) }
        hostingController.viewIfLoaded?.removeFromSuperview()
        if hostingController.parent != nil { hostingController.removeFromParent() }
        self.hostingController = nil
    }

    func prepareForLayoutFlush() {
        guard let hostView = hostingController?.view else { return }
        if bounds.width > 0, abs(contentView.bounds.width - bounds.width) > 0.5 {
            contentView.bounds.size.width = bounds.width
        }
        hostView.invalidateIntrinsicContentSize()
        hostView.setNeedsLayout()
        hostView.layoutIfNeeded()
        contentView.setNeedsLayout()
        contentView.layoutIfNeeded()
    }

    func needsLayoutHeightUpdate(currentHeight: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, let hostingController else { return false }
        let measured = measuredSize(
            forWidth: width, hostingController: hostingController, fallbackHeight: currentHeight)
        return abs(measured.height - currentHeight) >= 0.5
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let width = targetSize.width > 0 ? targetSize.width : bounds.width
        guard width > 0, let hostingController else {
            return super.systemLayoutSizeFitting(
                targetSize,
                withHorizontalFittingPriority: horizontalFittingPriority,
                verticalFittingPriority: verticalFittingPriority
            )
        }
        return measuredSize(forWidth: width, hostingController: hostingController, fallbackHeight: targetSize.height)
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        guard let attributes = layoutAttributes.copy() as? UICollectionViewLayoutAttributes else {
            return layoutAttributes
        }
        let width = attributes.size.width > 0 ? attributes.size.width : bounds.width
        guard width > 0, let hostingController else { return attributes }
        attributes.frame.size = measuredSize(
            forWidth: width, hostingController: hostingController, fallbackHeight: attributes.size.height
        )
        return attributes
    }

    private func measuredSize(
        forWidth width: CGFloat,
        hostingController: UIHostingController<TranscriptHostedRow>,
        fallbackHeight: CGFloat
    ) -> CGSize {
        if abs(contentView.bounds.width - width) > 0.5 {
            contentView.bounds.size.width = width
            contentView.setNeedsLayout()
            contentView.layoutIfNeeded()
        }
        let fitting = hostingController.sizeThatFits(
            in: CGSize(width: width, height: .greatestFiniteMagnitude)
        )
        let naturalHeight = fitting.height.isFinite ? ceil(max(1, fitting.height)) : fallbackHeight
        return CGSize(width: width, height: naturalHeight)
    }

    private func attach(_ host: UIHostingController<TranscriptHostedRow>, to parent: UIViewController) {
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
            NSLayoutConstraint.activate([
                host.view.topAnchor.constraint(equalTo: contentView.topAnchor),
                host.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
            ])
        }
        if !alreadyParented { host.didMove(toParent: parent) }
    }
}

extension ChatTranscriptViewController {
    func collectionView(
        _ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath
    ) {
        guard !isTornDown, let rowCell = cell as? TranscriptRowCell else { return }
        rowCell.attachIfNeeded(to: self)
    }

    func detachHostedRowControllers() {
        for subview in collectionView?.subviews ?? [] {
            (subview as? TranscriptRowCell)?.detachHostingController()
        }
        for child in children where child is UIHostingController<TranscriptHostedRow> {
            child.willMove(toParent: nil)
            child.viewIfLoaded?.removeFromSuperview()
            child.removeFromParent()
        }
    }

    func materializedCell(
        for cellID: CellID, at indexPath: IndexPath, in listView: UICollectionView
    ) -> UICollectionViewCell? {
        if let cell = listView.cellForItem(at: indexPath) { return cell }
        return listView.subviews.compactMap { $0 as? TranscriptRowCell }.first { $0.cellID == cellID }
    }

    @discardableResult
    func flushCellLayout(rowID: CellID, at indexPath: IndexPath, in listView: UICollectionView) -> Bool {
        guard let cell = materializedCell(for: rowID, at: indexPath, in: listView) else { return false }
        if let rowCell = cell as? TranscriptRowCell {
            rowCell.prepareForLayoutFlush()
        } else {
            cell.contentView.setNeedsLayout()
            cell.contentView.layoutIfNeeded()
        }
        cell.contentView.invalidateIntrinsicContentSize()
        cell.invalidateIntrinsicContentSize()
        return true
    }

    func invalidateStaleRowLayouts(at entries: [(CellID, IndexPath)], in listView: UICollectionView) {
        let stalePaths = entries.compactMap { cellID, path -> IndexPath? in
            guard let rowCell = materializedCell(for: cellID, at: path, in: listView) as? TranscriptRowCell,
                let attrs = listView.layoutAttributesForItem(at: path),
                rowCell.needsLayoutHeightUpdate(currentHeight: attrs.size.height, width: attrs.size.width)
            else { return nil }
            return path
        }
        guard !stalePaths.isEmpty else { return }
        let context = UICollectionViewLayoutInvalidationContext()
        context.invalidateItems(at: stalePaths)
        listView.collectionViewLayout.invalidateLayout(with: context)
        listView.layoutIfNeeded()
    }
}
