import SwiftUI
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    @MainActor
    private final class DisclosureProbeModel: ObservableObject {
        @Published var expanded = false
    }

    @MainActor
    private final class ProbeBox {
        weak var disclosureView: UIView?
        weak var childView: UIView?
        weak var proseView: UIView?
    }

    private struct ViewSpy: UIViewRepresentable {
        let capture: (UIView) -> Void
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            capture(view)
            return view
        }
        func updateUIView(_ uiView: UIView, context: Context) { capture(uiView) }
    }

    private struct DisclosureProbeHarness: View {
        @ObservedObject var model: DisclosureProbeModel
        let box: ProbeBox

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 20)
                    CollapsibleDisclosure(isExpanded: model.expanded, topSpacing: 10) {
                        Color.clear.frame(height: 140)
                            .background(ViewSpy { box.childView = $0 })
                    }
                    .background(ViewSpy { box.disclosureView = $0 })
                }
                Color.clear.frame(height: 40)
                    .background(ViewSpy { box.proseView = $0 })
            }
            .frame(width: 300, alignment: .topLeading)
        }
    }

    private struct FrameTrace {
        let heights: [CGFloat]
        let clipHeights: [CGFloat]
        let gaps: [CGFloat]
        let childHeights: [CGFloat]
        let clipMismatches: Int
    }

    @MainActor
    private struct MountedProbe {
        let model = DisclosureProbeModel()
        let box = ProbeBox()
        let host: UIHostingController<DisclosureProbeHarness>
        let container = UIViewController()
        let window: UIWindow?

        init() {
            host = UIHostingController(rootView: DisclosureProbeHarness(model: model, box: box))
            host.safeAreaRegions = []
            host.sizingOptions = .intrinsicContentSize
            container.addChild(host)
            container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
            host.view.translatesAutoresizingMaskIntoConstraints = false
            container.view.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.topAnchor.constraint(equalTo: container.view.topAnchor),
                host.view.leadingAnchor.constraint(equalTo: container.view.leadingAnchor),
                host.view.widthAnchor.constraint(equalToConstant: 300)
            ])
            host.didMove(toParent: container)
            window = TranscriptTestHost.attachToWindow(container, frame: CGRect(x: 0, y: 0, width: 320, height: 400))
            container.view.layoutIfNeeded()
            CATransaction.flush()
        }

        func measuredHeight() -> CGFloat {
            host.sizeThatFits(in: CGSize(width: 300, height: 1_000)).height
        }

        func currentPresentationHeight() throws -> CGFloat {
            CATransaction.flush()
            let disc = try #require(box.disclosureView)
            let rootLayer = host.view.layer.presentation() ?? host.view.layer
            let discLayer = disc.layer.presentation() ?? disc.layer
            return discLayer.convert(discLayer.bounds, to: rootLayer).height
        }

        func animateAndSample(
            expanded: Bool, expectedFit: CGFloat, duration: TimeInterval = 0.5, steps: Int = 36
        ) async throws -> FrameTrace {
            withAnimation(.spring(duration: duration, bounce: 0)) { model.expanded = expanded }
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            #expect(abs(measuredHeight() - expectedFit) <= 0.5)
            return try await sampleTrace(steps: steps)
        }

        func sampleTrace(steps: Int) async throws -> FrameTrace {
            let disc = try #require(box.disclosureView)
            let prose = try #require(box.proseView)
            var (heights, clipHeights): ([CGFloat], [CGFloat]) = ([], [])
            var (gaps, childHeights): ([CGFloat], [CGFloat]) = ([], [])
            var clipMismatches = 0
            for _ in 0..<steps {
                CATransaction.flush()
                let rootLayer = host.view.layer.presentation() ?? host.view.layer
                let discLayer = disc.layer.presentation() ?? disc.layer
                let proseLayer = prose.layer.presentation() ?? prose.layer
                let discRect = discLayer.convert(discLayer.bounds, to: rootLayer)
                let proseRect = proseLayer.convert(proseLayer.bounds, to: rootLayer)
                heights.append(discRect.height)
                gaps.append(proseRect.minY - discRect.maxY)
                if let child = box.childView {
                    let childLayer = child.layer.presentation() ?? child.layer
                    childHeights.append(childLayer.bounds.height)
                    if let clipLayer = nearestClipLayer(of: child.layer) {
                        let clipHeight = (clipLayer.presentation() ?? clipLayer).bounds.height
                        clipHeights.append(clipHeight)
                        if abs(clipHeight - discRect.height) > 1.0 { clipMismatches += 1 }
                    }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return FrameTrace(
                heights: heights, clipHeights: clipHeights, gaps: gaps,
                childHeights: childHeights, clipMismatches: clipMismatches)
        }

        private func nearestClipLayer(of layer: CALayer) -> CALayer? {
            var cursor = layer.superlayer
            while let current = cursor, current !== host.view.layer {
                if current.masksToBounds { return current }
                cursor = current.superlayer
            }
            return nil
        }

        func tearDown() {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            window?.isHidden = true
            window?.rootViewController = nil
        }
    }

    @Test @MainActor func disclosureClipsProgressivelyAcrossExpandCollapseAndReversal() async throws {
        let probe = MountedProbe()
        defer { probe.tearDown() }
        #expect(abs(probe.measuredHeight() - 70) <= 0.5 && probe.box.childView == nil)

        let exp = try await probe.animateAndSample(expanded: true, expectedFit: 220)
        assertProgressiveTrace(exp, label: "expand")
        try await TranscriptTestHost.waitUntil(timeout: .seconds(1)) {
            ((try? probe.currentPresentationHeight()) ?? 0) >= 148
        }

        let col = try await probe.animateAndSample(expanded: false, expectedFit: 70)
        assertProgressiveTrace(col, label: "collapse")
        try await TranscriptTestHost.waitUntil(timeout: .seconds(1)) { probe.box.childView == nil }
        #expect(abs(probe.measuredHeight() - 70) <= 0.5)

        _ = try await probe.animateAndSample(expanded: true, expectedFit: 220)
        try await TranscriptTestHost.waitUntil(timeout: .seconds(1)) {
            ((try? probe.currentPresentationHeight()) ?? 0) >= 148
        }
        withAnimation(.spring(duration: 0.5, bounce: 0)) { probe.model.expanded = false }
        probe.host.view.setNeedsLayout()
        probe.host.view.layoutIfNeeded()
        CATransaction.flush()
        try await TranscriptTestHost.waitUntil(timeout: .seconds(1)) {
            ((try? probe.currentPresentationHeight()) ?? 150) < 135
        }
        let rev = try await probe.animateAndSample(expanded: true, expectedFit: 220)
        assertProgressiveTrace(rev, label: "reversal")
        #expect(probe.box.childView != nil)
    }

    private func assertProgressiveTrace(_ trace: FrameTrace, label: String) {
        let hasIntermediateHeight = trace.heights.contains { $0 > 5 && $0 < 145 }
        let hasIntermediateClip = trace.clipHeights.contains { $0 > 5 && $0 < 145 }
        let nonOverlapping = trace.gaps.allSatisfy { $0 >= 9.0 }
        let unSquishedChild = !trace.childHeights.isEmpty && trace.childHeights.allSatisfy { abs($0 - 140) <= 1.0 }
        let clipMatchesContainer = !trace.clipHeights.isEmpty && trace.clipMismatches == 0
        let summary =
            "\(label): h=\(trace.heights.map { Int($0.rounded()) }) "
            + "clip=\(trace.clipHeights.map { Int($0.rounded()) }) "
            + "gap=\(trace.gaps.map { Int($0.rounded()) })"
        #expect(hasIntermediateHeight && hasIntermediateClip, "\(summary)")
        #expect(nonOverlapping && unSquishedChild && clipMatchesContainer, "\(summary)")
    }
}
