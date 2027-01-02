import SwiftUI

enum HorizontalOverflowGeometry {
    static func canScrollTrailing(
        contentWidth: CGFloat,
        trailingInset: CGFloat,
        containerWidth: CGFloat,
        offsetX: CGFloat
    ) -> Bool {
        guard containerWidth > 0 else { return false }
        let maxOffsetX = contentWidth + trailingInset - containerWidth
        guard maxOffsetX > 2 else { return false }
        return (maxOffsetX - max(0, offsetX)) > 2
    }
}

struct HorizontalOverflowCueModifier: ViewModifier {
    @State private var canScrollTrailing = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { geometry in
                HorizontalOverflowGeometry.canScrollTrailing(
                    contentWidth: geometry.contentSize.width,
                    trailingInset: geometry.contentInsets.trailing,
                    containerWidth: geometry.containerSize.width,
                    offsetX: geometry.contentOffset.x
                )
            } action: { _, next in
                guard canScrollTrailing != next else { return }
                if reduceMotion {
                    canScrollTrailing = next
                } else {
                    withAnimation(.easeOut(duration: 0.15)) { canScrollTrailing = next }
                }
            }
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(
                        colors: [.black, .black.opacity(canScrollTrailing ? 0 : 1)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 24)
                }
            }
            .overlay(alignment: .trailing) {
                LinearGradient(
                    colors: [.clear, Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.07)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 14)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.10))
                        .frame(width: 1)
                }
                .opacity(canScrollTrailing ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

extension View {
    func horizontalOverflowCue() -> some View {
        modifier(HorizontalOverflowCueModifier())
    }
}

private struct MaxWidthCappedLayout: Layout {
    let maxWidth: CGFloat
    let alignment: HorizontalAlignment

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let cap = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        let measured = subview.sizeThatFits(ProposedViewSize(width: cap, height: nil))
        return CGSize(width: min(measured.width, cap), height: measured.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let cap = min(bounds.width, maxWidth)
        let measured = subview.sizeThatFits(ProposedViewSize(width: cap, height: nil))
        let originX: CGFloat
        switch alignment {
        case .center:
            originX = bounds.minX + max(0, bounds.width - measured.width) / 2
        case .trailing:
            originX = bounds.maxX - measured.width
        default:
            originX = bounds.minX
        }
        subview.place(
            at: CGPoint(x: originX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: min(measured.width, cap), height: measured.height)
        )
    }
}

struct ChatMarkdownTableView: View {
    static let maxCellTextWidth: CGFloat = 220

    let table: ChatMarkdownTable
    var typography: ChatMarkdownTypography = .standard

    var body: some View {
        ScrollView(.horizontal) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                row(table.header, header: true)
                ForEach(table.rows) { entry in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    row(entry, header: false)
                }
            }
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 8))
            .clipShape(.rect(cornerRadius: 8))
            .padding(.bottom, 4)
        }
        .horizontalOverflowCue()
    }

    private func row(_ row: ChatMarkdownTable.Row, header: Bool) -> some View {
        GridRow(alignment: .top) {
            ForEach(row.cells) { cell in
                let colAlign = columnAlignment(cell.alignment)
                MaxWidthCappedLayout(maxWidth: Self.maxCellTextWidth, alignment: colAlign) {
                    Text(cell.text)
                        .font(typography.tableCellFont(header: header))
                        .multilineTextAlignment(textAlignment(cell.alignment))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .gridColumnAlignment(colAlign)
            }
        }
        .background(header ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
    }

    private func columnAlignment(_ value: ChatMarkdownTable.Alignment) -> HorizontalAlignment {
        switch value {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }

    private func textAlignment(_ value: ChatMarkdownTable.Alignment) -> TextAlignment {
        switch value {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }
}
