import SwiftUI

struct VerticalRevealLayout: Layout {
    var progress: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let full = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let clamped = max(0, min(1, progress))
        return CGSize(width: full.width, height: full.height * clamped)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let width = bounds.width > 0 ? bounds.width : proposal.width
        let full = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
        subview.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: width ?? full.width, height: full.height)
        )
    }
}

struct CollapsibleDisclosure<Content: View>: View {
    let isExpanded: Bool
    var topSpacing: CGFloat = 0
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keepMounted: Bool

    init(isExpanded: Bool, topSpacing: CGFloat = 0, @ViewBuilder content: @escaping () -> Content) {
        self.isExpanded = isExpanded
        self.topSpacing = topSpacing
        self.content = content
        _keepMounted = State(initialValue: isExpanded)
    }

    private var shouldMountContent: Bool {
        isExpanded || (keepMounted && !reduceMotion)
    }

    var body: some View {
        VerticalRevealLayout(progress: isExpanded ? 1 : 0) {
            if shouldMountContent {
                content()
                    .padding(.top, topSpacing)
                    .transition(.identity)
            }
        }
        .clipped()
        .opacity(isExpanded ? 1 : 0)
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
        .onChange(of: isExpanded) { _, expanded in
            if expanded {
                keepMounted = true
            } else if reduceMotion {
                keepMounted = false
            }
        }
        .onDisappear {
            if !isExpanded { keepMounted = false }
        }
        .task(id: isExpanded) {
            if isExpanded {
                keepMounted = true
                return
            }
            guard keepMounted else { return }
            if reduceMotion {
                keepMounted = false
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                return
            }
            guard !Task.isCancelled, !isExpanded else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                keepMounted = false
            }
        }
    }
}
