import Foundation
import Observation

@MainActor
@Observable
final class ChatMarkdownPresentation {
    private(set) var elements: [ChatMarkdownElement] = []
    private(set) var displayedSource: ChatMarkdownSource?

    @ObservationIgnored private var latestSource: ChatMarkdownSource?
    @ObservationIgnored private var lineage = 0
    @ObservationIgnored private var deferredFirstPrefix = false

    @ObservationIgnored private var requested: ChatMarkdownSource?
    @ObservationIgnored private var worker: Task<Void, Never>?
    private let parse: @Sendable (ChatMarkdownSource) async -> [ChatMarkdownElement]

    init(
        parse: @escaping @Sendable (ChatMarkdownSource) async -> [ChatMarkdownElement] = {
            await ChatMarkdownParser.shared.parse($0)
        }
    ) {
        self.parse = parse
    }

    func elements(for source: ChatMarkdownSource) -> [ChatMarkdownElement]? {
        guard let displayedSource, source.extends(displayedSource) else { return nil }
        return !elements.isEmpty || source == displayedSource ? elements : nil
    }

    func submit(_ source: ChatMarkdownSource) {
        if let latestSource, !source.extends(latestSource) {
            lineage += 1
            deferredFirstPrefix = false
            displayedSource = nil
            elements = []
        }
        latestSource = source
        requested = source
        guard worker == nil else { return }
        worker = Task { [weak self] in await self?.render() }
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        requested = nil
    }

    private func render() async {
        while !Task.isCancelled, let source = requested {
            let revision = lineage
            requested = nil
            let parsed = await parse(source)
            guard !Task.isCancelled else { return }
            if revision == lineage { publish(parsed, for: source) }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
        }
        if !Task.isCancelled { worker = nil }
    }

    private func publish(_ parsed: [ChatMarkdownElement], for source: ChatMarkdownSource) {
        // Give the latest source one chance to win, then publish compatible progress.
        if requested != nil, displayedSource == nil, !deferredFirstPrefix {
            deferredFirstPrefix = true
            return
        }
        elements = parsed
        displayedSource = source
    }

}
