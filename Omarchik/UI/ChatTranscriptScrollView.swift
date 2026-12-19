import SwiftUI

struct ChatTranscriptScrollView<Content: View>: View {
    let hasMessages: Bool
    let refresh: @Sendable () async -> Void
    @ViewBuilder let content: Content

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var tailFollow = ChatTailFollow()
    @State private var tailScrollTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            content

        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .scrollDismissesKeyboard(.interactively)
        .refreshable(action: refresh)
        .onScrollGeometryChange(for: ChatTailFollow.Viewport.self) {
            viewport($0)
        } action: { previous, current in
            if tailFollow.update(from: previous, to: current) { scheduleTailScroll() }
        }
        .onScrollPhaseChange { _, phase, context in
            let userScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
            if userScrolling {
                tailFollow.beginInteraction(at: viewport(context.geometry))
                tailScrollTask?.cancel()
                tailScrollTask = nil
            } else {
                tailFollow.endInteraction(at: viewport(context.geometry))
                if phase == .idle { scheduleTailScroll() }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if tailFollow.showReturnButton, hasMessages {
                Button("Scroll to Bottom", systemImage: "arrow.down") { returnToTail() }
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .padding(16)
            }
        }
        .onDisappear {
            tailScrollTask?.cancel()
            tailScrollTask = nil
        }
    }

    private func viewport(_ geometry: ScrollGeometry) -> ChatTailFollow.Viewport {
        ChatTailFollow.Viewport(
            offset: geometry.contentOffset.y,
            height: geometry.containerSize.height,
            contentHeight: geometry.contentSize.height,
            bottomInset: geometry.contentInsets.bottom
        )
    }

    private func scheduleTailScroll() {
        guard tailFollow.canScroll, tailScrollTask == nil else { return }
        tailScrollTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
            tailScrollTask = nil
            guard tailFollow.canScroll else { return }
            position.scrollTo(edge: .bottom)
        }
    }

    private func returnToTail() {
        tailFollow.returnToTail()
        let animation: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.25)
        withAnimation(animation) { position.scrollTo(edge: .bottom) }
    }
}

struct ChatTailFollow {
    struct Viewport: Equatable {
        let offset: CGFloat
        let height: CGFloat
        let contentHeight: CGFloat
        let bottomInset: CGFloat

        var distanceFromTail: CGFloat { max(0, contentHeight + bottomInset - offset - height) }

        func resized(from previous: Self) -> Bool {
            height != previous.height || contentHeight != previous.contentHeight || bottomInset != previous.bottomInset
        }
    }

    private var followsTail = true
    private var distance: CGFloat = 0
    var isUserScrolling = false
    private var lastInteractionViewport: Viewport?
    private var interactionTravel: CGFloat = 0

    var canScroll: Bool { followsTail && !isUserScrolling && distance > 1 }
    var showReturnButton: Bool { !followsTail && distance > 1 }

    mutating func update(from previous: Viewport, to current: Viewport) -> Bool {
        distance = current.distanceFromTail
        let resized = current.resized(from: previous)
        if isUserScrolling {
            lastInteractionViewport = current
            // Dismissing the keyboard can move a bottom-anchored offset up as the viewport grows.
            let resizeShift = current.bottomInset - previous.bottomInset - (current.height - previous.height)
            let offset = current.offset - previous.offset
            let contentShrink = min(0, current.contentHeight - previous.contentHeight)
            let upward = min(0, offset - min(0, resizeShift) - contentShrink)
            let towardTail = max(0, offset - max(0, resizeShift))
            let forwardTravel = contentShrink == 0 ? towardTail : 0
            interactionTravel = min(0, interactionTravel + upward + forwardTravel)
            if interactionTravel < -0.5, distance > 1 { followsTail = false }
            if distance <= 1, !resized || towardTail > 0 {
                followsTail = true
                interactionTravel = 0
            }
        }
        return resized && canScroll
    }

    mutating func beginInteraction(at viewport: Viewport) {
        guard !isUserScrolling else { return }
        isUserScrolling = true
        interactionTravel = 0
        lastInteractionViewport = viewport
    }

    mutating func endInteraction(at viewport: Viewport) {
        if let previous = lastInteractionViewport, previous != viewport {
            _ = update(from: previous, to: viewport)
        }
        lastInteractionViewport = nil
        interactionTravel = 0
        isUserScrolling = false
    }

    mutating func returnToTail() {
        followsTail = true
        interactionTravel = 0
    }
}
