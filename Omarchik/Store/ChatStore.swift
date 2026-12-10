import Foundation
import Observation

@MainActor
@Observable
final class ChatStore {
    private(set) var connectionState: ConnectionState = .disconnected
    private(set) var endpoint: GatewayEndpoint?
    private(set) var policy = GatewayPolicy.fallback
    private(set) var sessions: [ChatSession] = []
    private(set) var selectedKey: String?
    private(set) var loadingSessions = false
    private(set) var creatingSession = false
    private(set) var sessionsError: String?
    private(set) var nextSessionsOffset: Int?
    private(set) var needsSetup = false

    @ObservationIgnored private let gateway: GatewayClient
    @ObservationIgnored private let diagnostics: any DiagnosticsSink
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var connectionVersion = UUID()
    @ObservationIgnored private var listVersion = UUID()
    @ObservationIgnored private var creationID = UUID()
    @ObservationIgnored private var wasBackgrounded = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private var chats: [String: Chat] = [:]
    private let endpointKey = "gateway.url"

    init(gateway: GatewayClient, diagnostics: any DiagnosticsSink, defaults: UserDefaults = .standard) {
        self.gateway = gateway
        self.diagnostics = diagnostics
        self.defaults = defaults
        endpoint = defaults.string(forKey: endpointKey).flatMap { try? GatewayEndpoint($0) }
    }

    func start() async {
        let updates = await gateway.updates()
        diagnostics.record(.lifecycle(.launch))
        if let endpoint {
            do {
                if try await gateway.hasDeviceToken(for: endpoint) {
                    await gateway.connect(to: endpoint)
                } else {
                    needsSetup = true
                }
            } catch {
                connectionState = .failed(error.localizedDescription)
                needsSetup = true
            }
        } else {
            needsSetup = true
        }
        for await observation in updates {
            if observation.endpoint == endpoint || endpoint == nil {
                handle(observation.update)
            }
        }
    }

    func connect(address: String, token: String) async throws {
        let next = try GatewayEndpoint(address)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty {
            guard try await gateway.hasDeviceToken(for: next) else { throw GatewayError.authentication }
        }
        if endpoint != next { resetChats() }
        endpoint = next
        connectionState = .connecting
        defaults.set(next.url.absoluteString, forKey: endpointKey)
        needsSetup = false
        await gateway.connect(to: next, token: token.isEmpty ? nil : token)
    }

    func retry() async { await gateway.retry() }

    func forget() async throws {
        guard let endpoint else { return }
        connectionState = .disconnected
        resetChats()
        needsSetup = true
        try await gateway.forget(endpoint)
    }

    func foreground() async {
        diagnostics.record(.lifecycle(.foreground))
        let reconnect = wasBackgrounded
        wasBackgrounded = false
        await gateway.foreground(reconnect: reconnect)
    }

    func background() {
        wasBackgrounded = true
        diagnostics.record(.lifecycle(.background))
    }

    func refreshSessions() async { await loadSessions(offset: 0) }

    func loadMoreSessions() async {
        guard !loadingSessions, let offset = nextSessionsOffset else { return }
        await loadSessions(offset: offset)
    }

    private func loadSessions(offset: Int) async {
        guard connectionState == .connected else { return }
        let version = UUID()
        listVersion = version
        loadingSessions = true
        sessionsError = nil
        defer { if listVersion == version { loadingSessions = false } }
        do {
            let result = try await gateway.listSessions(offset: offset)
            guard listVersion == version, !Task.isCancelled else { return }
            let visible = result.sessions.filter { $0.archived != true }
            if offset == 0 {
                sessions = visible
            } else {
                let loaded = Set(sessions.map(\.key))
                sessions.append(contentsOf: visible.filter { !loaded.contains($0.key) })
            }
            nextSessionsOffset = result.nextOffset.flatMap { $0 > offset ? $0 : nil }
        } catch {
            if listVersion == version, !Task.isCancelled { sessionsError = error.localizedDescription }
        }
    }

    func createSession() async -> ChatSession? {
        guard connectionState == .connected, !creatingSession else { return nil }
        let version = connectionVersion
        creatingSession = true
        sessionsError = nil
        defer { if connectionVersion == version { creatingSession = false } }
        do {
            let result = try await gateway.createSession(id: creationID)
            guard connectionVersion == version else { return nil }
            creationID = UUID()
            let session = result.entry ?? ChatSession(key: result.key)
            if !sessions.contains(where: { $0.key == session.key }) { sessions.insert(session, at: 0) }
            return session
        } catch {
            if connectionVersion == version { sessionsError = error.localizedDescription }
            return nil
        }
    }

    func open(_ key: String) async {
        guard selectedKey != key else { return }
        selectedKey = key
        diagnostics.record(.session(key))
        await refreshHistory(key)
    }

    func close(_ key: String) {
        if selectedKey == key { selectedKey = nil }
    }

    func chat(_ key: String) -> Chat { chats[key] ?? Chat() }

    func refreshChat(_ key: String) async { await refreshHistory(key) }

    func loadOlderMessages(_ key: String) async {
        guard connectionState == .connected, var chat = chats[key], !chat.loading,
            let offset = chat.nextOffset
        else { return }
        let ticket = UUID()
        chat.historyRequest = ticket
        chat.loading = true
        chat.historyError = nil
        chats[key] = chat
        defer { finishHistory(key, ticket: ticket) }
        do {
            let history = try await gateway.history(for: key, offset: offset)
            guard var current = chats[key], current.historyRequest == ticket, !Task.isCancelled else { return }
            let page = visible(history.messages ?? [])
            let loadedIDs = Set(current.messages.compactMap(\.id))
            current.messages.insert(contentsOf: page.filter { $0.id.map { !loadedIDs.contains($0) } ?? true }, at: 0)
            current.nextOffset =
                history.hasMore == true
                ? history.nextOffset ?? (offset + (history.messages ?? []).count) : nil
            if current.nextOffset == offset { current.nextOffset = nil }
            chats[key] = current
        } catch {
            if !Task.isCancelled, chats[key]?.historyRequest == ticket {
                chats[key]?.historyError = error.localizedDescription
            }
        }
    }

    func send(text: String, images: [DraftImage], id: UUID, to key: String) async throws {
        guard connectionState == .connected else { throw GatewayError.disconnected }
        var chat = chat(key)
        guard chat.run == nil, !chat.sending else { throw GatewayError.rejected }
        let version = connectionVersion
        chat.error = nil
        chat.sending = true
        chats[key] = chat
        defer { if connectionVersion == version { chats[key]?.sending = false } }

        let policy = self.policy
        let diagnostics = self.diagnostics
        let attachments = try await Task.detached(priority: .userInitiated) {
            try ImageAttachments.encode(images, message: text, policy: policy, diagnostics: diagnostics)
        }.value
        try Task.checkCancellation()
        guard connectionVersion == version, connectionState == .connected else { throw GatewayError.disconnected }

        let runID = id.uuidString
        chats[key]?.run = StreamingReply(id: runID)
        do {
            let response = try await gateway.send(
                OutgoingMessage(id: id, text: text, attachments: attachments), to: key)
            guard connectionVersion == version else { return }
            if chats[key]?.run?.id == runID, let confirmedID = response.runId { chats[key]?.run?.id = confirmedID }
            await refreshHistory(key, reconcileRun: false)
        } catch {
            if connectionVersion == version, chats[key]?.run?.id == runID { chats[key]?.run = nil }
            throw error
        }
    }

    func image(_ source: String, sessionKey: String, messageID: String) async throws -> Data {
        try await gateway.historyImage(source, sessionKey: sessionKey, messageID: messageID)
    }

    func abort(session key: String) async {
        guard let run = chats[key]?.run, chats[key]?.stopping == false else { return }
        let version = connectionVersion
        chats[key]?.stopping = true
        defer { if connectionVersion == version { chats[key]?.stopping = false } }
        do {
            let result = try await gateway.abort(session: key, runID: run.id, sessionScoped: run.sessionAbortable)
            guard connectionVersion == version else { return }
            if !result.aborted { await refreshHistory(key) }
        } catch {
            if connectionVersion == version { chats[key]?.error = error.localizedDescription }
        }
    }

    private func resetChats() {
        connectionVersion = UUID()
        listVersion = UUID()
        creationID = UUID()
        refreshTask?.cancel()
        selectedKey = nil
        sessions = []
        chats = [:]
        loadingSessions = false
        creatingSession = false
        sessionsError = nil
        nextSessionsOffset = nil
    }

    private func handle(_ update: GatewayUpdate) {
        switch update {
        case .connection(let state, let policy):
            connectionState = state
            self.policy = policy
            if state == .connected {
                scheduleRefresh(selectedKey, includeSessions: true)
            }
        case .sequenceGap:
            scheduleRefresh(selectedKey)
        case .chat(let event):
            apply(event)
        }
    }

    private func scheduleRefresh(_ key: String?, includeSessions: Bool = false) {
        if let key {
            refreshTask?.cancel()
            refreshTask = Task { [weak self] in await self?.refreshHistory(key) }
        }
        if includeSessions { Task { [weak self] in await self?.refreshSessions() } }
    }

    private func apply(_ event: ChatEvent) {
        let key = event.sessionKey
        guard selectedKey == key || chats[key]?.run != nil else { return }
        var chat = chat(key)
        if chat.lastCompletedRun == event.runId { return }
        if let run = chat.run, run.id != event.runId { return }
        var stream = chat.run ?? StreamingReply(id: event.runId)
        if event.seq <= stream.sequence { return }
        let missing = stream.sequence >= 0 && event.seq - stream.sequence > 1
        stream.apply(event, missingDeltas: missing)
        if stream.isTerminal {
            chat.run = nil
            chat.lastCompletedRun = event.runId
            chat.finishedReply = stream
            if event.state == .error {
                chat.error = event.errorMessage ?? "The assistant couldn’t finish this reply."
            }
        } else {
            chat.run = stream
        }
        chats[key] = chat
        if stream.isTerminal || missing { scheduleRefresh(key, includeSessions: stream.isTerminal) }
    }

    private func refreshHistory(_ key: String, reconcileRun: Bool = true) async {
        guard connectionState == .connected else { return }
        var chat = chat(key)
        let ticket = UUID()
        let runAtRequest = chat.run
        let finishedAtRequest = chat.finishedReply?.id
        chat.historyRequest = ticket
        chat.loading = true
        chats[key] = chat
        defer { finishHistory(key, ticket: ticket) }
        do {
            let history = try await gateway.history(for: key)
            guard var current = chats[key], current.historyRequest == ticket, !Task.isCancelled else { return }
            current.historyError = nil
            applyHistory(history, to: &current, finishedAtRequest: finishedAtRequest)
            if reconcileRun, !current.sending {
                let unchanged = current.run == runAtRequest
                let repairingGap = current.run?.needsSnapshot == true && current.run?.id == history.inFlightRun?.runId
                if unchanged || repairingGap { current.reconcileRun(history.inFlightRun) }
            }
            chats[key] = current
        } catch {
            if !Task.isCancelled, chats[key]?.historyRequest == ticket {
                chats[key]?.historyError = error.localizedDescription
            }
        }
    }

    private func applyHistory(_ history: ChatHistory, to chat: inout Chat, finishedAtRequest: String?) {
        let messages = visible(history.messages ?? [])
        let overlap = messages.first?.id.flatMap { first in
            chat.messages.firstIndex { $0.id == first }
        }
        if let index = overlap, history.windowReset != true {
            chat.messages = Array(chat.messages.prefix(upTo: index)) + messages
            if index == 0 { chat.nextOffset = olderOffset(history) }
        } else {
            chat.messages = messages
            chat.nextOffset = olderOffset(history)
        }
        if let completed = chat.finishedReply, completed.id == finishedAtRequest {
            let committed = messages.contains { message in
                guard message.role != "user" else { return false }
                if message.idempotencyKey == completed.id { return true }
                return completed.finalMessage?.id.map { $0 == message.id } ?? false
            }
            if committed { chat.finishedReply = nil }
        }
    }

    private func finishHistory(_ key: String, ticket: UUID) {
        guard chats[key]?.historyRequest == ticket else { return }
        chats[key]?.loading = false
    }

    private func olderOffset(_ history: ChatHistory) -> Int? {
        guard history.hasMore == true else { return nil }
        let offset = history.nextOffset ?? (history.messages ?? []).count
        return offset > 0 ? offset : nil
    }

    private func visible(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter { message in
            message.role != "system" && message.content.contains { $0 != .unknown && $0 != .text("") }
        }
    }
}
