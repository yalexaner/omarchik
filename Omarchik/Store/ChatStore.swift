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
    private(set) var creationError: String?
    private(set) var nextSessionsOffset: Int?
    private(set) var needsSetup = false
    private(set) var isProbing = false
    private(set) var reconnectGraceActive = false

    var connectionBannerState: ConnectionBannerState {
        if connectionState == .connected { return .hidden }
        if connectionState == .connecting, reconnectGraceActive { return .reconnecting }
        return .offline(connectionState.label)
    }

    @ObservationIgnored let gateway: GatewayClient
    @ObservationIgnored let diagnostics: any DiagnosticsSink
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let reconnectGraceDuration: Duration
    @ObservationIgnored var connectionVersion = UUID()
    @ObservationIgnored private var listVersion = UUID()
    @ObservationIgnored private var creationID = UUID()
    @ObservationIgnored var hasConnectedThisSession = false
    @ObservationIgnored var graceTask: Task<Void, Never>?
    @ObservationIgnored var backgroundEpoch = 0
    @ObservationIgnored var activatedForegroundEpoch = 0
    @ObservationIgnored var servedForegroundEpoch = 0
    @ObservationIgnored var linkEpoch = 0
    @ObservationIgnored var refreshTasks: [String: RefreshTask] = [:]
    @ObservationIgnored var pendingRefreshIntents: [String: RefreshIntent] = [:]
    @ObservationIgnored var scheduledSessionsRefreshCount = 0
    var chats: [String: Chat] = [:]
    private let endpointKey = "gateway.url"

    init(
        gateway: GatewayClient,
        diagnostics: any DiagnosticsSink,
        defaults: UserDefaults = .standard,
        reconnectGraceDuration: Duration = .seconds(3)
    ) {
        self.gateway = gateway
        self.diagnostics = diagnostics
        self.defaults = defaults
        self.reconnectGraceDuration = reconnectGraceDuration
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
        try await gateway.forget(endpoint)
        connectionState = .disconnected
        resetChats()
        needsSetup = true
    }

    func foreground() async {
        activatedForegroundEpoch = backgroundEpoch
        diagnostics.record(.lifecycle(.foreground))
        await gateway.foreground()
    }

    func background() {
        backgroundEpoch += 1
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
        creationError = nil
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
        guard connectionState == .connected, !isProbing, !creatingSession else { return nil }
        let version = connectionVersion
        creatingSession = true
        creationError = nil
        defer { if connectionVersion == version { creatingSession = false } }
        do {
            let result = try await gateway.createSession(id: creationID)
            guard connectionVersion == version else { return nil }
            creationID = UUID()
            let session = result.entry ?? ChatSession(key: result.key)
            if !sessions.contains(where: { $0.key == session.key }) { sessions.insert(session, at: 0) }
            if loadingSessions {
                listVersion = UUID()
                loadingSessions = false
                scheduleRefresh(nil, includeSessions: true)
            }
            return session
        } catch {
            if connectionVersion == version { creationError = error.localizedDescription }
            return nil
        }
    }

    func open(_ key: String) async {
        guard selectedKey != key else { return }
        selectedKey = key
        diagnostics.record(.session(key))
        await coalescedRefresh(key)
    }

    func close(_ key: String) {
        if selectedKey == key { selectedKey = nil }
    }

    func chat(_ key: String) -> Chat { chats[key] ?? Chat() }

    func refreshChat(_ key: String) async { await coalescedRefresh(key) }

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
            let page = Chat.visible(history.messages ?? [])
            let loadedIDs = Set(current.messages.compactMap(\.id))
            current.messages.insert(contentsOf: page.filter { $0.id.map { !loadedIDs.contains($0) } ?? true }, at: 0)
            current.reconcileFinishedReplies()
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
        guard connectionState == .connected, !isProbing else { throw GatewayError.disconnected }
        var chat = chat(key)
        guard chat.run == nil, !chat.sending else { throw GatewayError.rejected }
        let version = connectionVersion
        chat.error = nil
        chat.sending = true
        chats[key] = chat
        var sendFinished = false
        defer { if !sendFinished { finishSend(key, version: version, refresh: false) } }

        let policy = self.policy
        let diagnostics = self.diagnostics
        let attachments = try await Task.detached(priority: .userInitiated) {
            try ImageAttachments.encode(images, message: text, policy: policy, diagnostics: diagnostics)
        }.value
        try Task.checkCancellation()
        guard connectionVersion == version, connectionState == .connected, !isProbing else {
            throw GatewayError.disconnected
        }

        let runID = id.uuidString
        if let createdRun = try beginRun(runID, in: key) {
            do {
                let response = try await gateway.send(
                    OutgoingMessage(id: id, text: text, attachments: attachments), to: key)
                guard connectionVersion == version else { return }
                if let confirmedID = response.runId {
                    confirmSendRunID(confirmedID, for: runID, in: key)
                }
            } catch {
                if connectionVersion == version, createdRun {
                    clearUnstartedRun(runID, in: key)
                }
                throw error
            }
        }
        sendFinished = true
        finishSend(key, version: version, refresh: true)
    }

    private func confirmSendRunID(_ confirmedID: String, for runID: String, in key: String) {
        if let run = chats[key]?.run, run.id == runID || run.logicalID == runID {
            chats[key]?.run?.id = confirmedID
        } else if chats[key]?.matchesCompletedRun(runID) == true {
            chats[key]?.recordCompletedAlias(confirmedID, for: runID)
        }
    }

    private func clearUnstartedRun(_ runID: String, in key: String) {
        if let run = chats[key]?.run, run.id == runID || run.logicalID == runID, run.sequence < 0 {
            chats[key]?.run = nil
        }
    }

    private func finishSend(_ key: String, version: UUID, refresh: Bool) {
        guard connectionVersion == version else { return }
        let needsReconcile =
            (chats[key]?.deferredReconcile == true) || (chats[key]?.sawConflictingEventDuringSend == true)
        chats[key]?.deferredReconcile = false
        chats[key]?.sawConflictingEventDuringSend = false
        chats[key]?.sending = false
        if refresh || needsReconcile { scheduleRefresh(key, reconcileRun: needsReconcile) }
    }

    private func beginRun(_ runID: String, in key: String) throws -> Bool? {
        if let existing = chats[key]?.run {
            guard existing.id == runID || existing.logicalID == runID else { throw GatewayError.rejected }
            return false
        }
        if chats[key]?.matchesCompletedRun(runID) == true { return nil }
        chats[key]?.run = StreamingReply(id: runID, logicalID: runID)
        return true
    }

    func image(_ source: String, sessionKey: String, messageID: String) async throws -> Data {
        try await gateway.historyImage(source, sessionKey: sessionKey, messageID: messageID)
    }

    func abort(session key: String) async {
        guard connectionState == .connected, !isProbing,
            let run = chats[key]?.run, chats[key]?.stopping == false
        else { return }
        let version = connectionVersion
        chats[key]?.stopping = true
        defer { if connectionVersion == version { chats[key]?.stopping = false } }
        do {
            let result = try await gateway.abort(session: key, runID: run.id, sessionScoped: run.sessionAbortable)
            guard connectionVersion == version else { return }
            chats[key]?.abortError = nil
            chats[key]?.abortErrorRunID = nil
            if !result.aborted { scheduleRefresh(key, reconcileRun: true) }
        } catch {
            let matchesRun = chats[key]?.run.map { $0.id == run.id || $0.logicalID == run.id } == true
            if connectionVersion == version, matchesRun {
                chats[key]?.abortError = error.localizedDescription
                chats[key]?.abortErrorRunID = run.id
            }
        }
    }

    private func resetChats() {
        connectionVersion = UUID()
        listVersion = UUID()
        creationID = UUID()
        for entry in refreshTasks.values { entry.task.cancel() }
        refreshTasks.removeAll()
        pendingRefreshIntents.removeAll()
        endReconnectGrace()
        hasConnectedThisSession = false
        isProbing = false
        backgroundEpoch = 0
        activatedForegroundEpoch = 0
        servedForegroundEpoch = 0
        selectedKey = nil
        sessions = []
        chats = [:]
        loadingSessions = false
        creatingSession = false
        sessionsError = nil
        creationError = nil
        nextSessionsOffset = nil
    }

    func setConnectionState(_ state: ConnectionState, policy: GatewayPolicy) {
        connectionState = state
        self.policy = policy
    }

    func setProbing(_ active: Bool) {
        isProbing = active
    }

    func startReconnectGrace() {
        graceTask?.cancel()
        reconnectGraceActive = true
        let version = connectionVersion
        let duration = reconnectGraceDuration
        graceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard let self, self.connectionVersion == version else { return }
            self.reconnectGraceActive = false
            self.graceTask = nil
        }
    }

    func endReconnectGrace() {
        graceTask?.cancel()
        graceTask = nil
        reconnectGraceActive = false
    }
}
