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
    var pendingLocalSendIntent: LocalSendIntent?

    var connectionBannerState: ConnectionBannerState {
        if connectionState == .connected { return .hidden }
        if connectionState == .connecting, reconnectGraceActive { return .reconnecting }
        return .offline(connectionState.label)
    }

    @ObservationIgnored let gateway: GatewayClient
    @ObservationIgnored let diagnostics: any DiagnosticsSink
    @ObservationIgnored let cache: OfflineChatCache
    @ObservationIgnored let purgeCache: @Sendable (GatewayEndpoint) async throws -> Void
    @ObservationIgnored let readCachedTranscript:
        @Sendable (String, OfflineChatCache.Context) async -> CachedTranscript?
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let reconnectGraceDuration: Duration
    @ObservationIgnored let graceSleeper: @Sendable (Duration) async throws -> Void
    @ObservationIgnored var cacheContext: OfflineChatCache.Context?
    @ObservationIgnored var connectionVersion = UUID()
    @ObservationIgnored var credentialAttempt: UUID?
    @ObservationIgnored var graceToken = UUID()
    @ObservationIgnored var listVersion = UUID()
    @ObservationIgnored private var creationID = UUID()
    @ObservationIgnored var hasConnectedThisSession = false
    @ObservationIgnored var isSceneActive = true
    @ObservationIgnored var graceTask: Task<Void, Never>?
    @ObservationIgnored private var sceneRevision = 0
    @ObservationIgnored var backgroundEpoch = 0
    @ObservationIgnored var activatedForegroundEpoch = 0
    @ObservationIgnored var servedForegroundEpoch = 0
    @ObservationIgnored var linkEpoch = 0
    @ObservationIgnored var openGeneration = 0
    @ObservationIgnored var refreshTasks: [String: RefreshTask] = [:]
    @ObservationIgnored var pendingRefreshIntents: [String: RefreshIntent] = [:]
    @ObservationIgnored var trailingFinalRefreshedRuns: [String] = []
    @ObservationIgnored var refreshedNoticeKeys: [String] = []
    @ObservationIgnored var scheduledSessionsRefreshCount = 0
    @ObservationIgnored var incognitoKeys: Set<String> = []
    @ObservationIgnored var onConnectionScopeReset: ((UUID) -> Void)?
    @ObservationIgnored var onIncognitoSessionsRecorded: ((Set<String>) -> Void)?
    @ObservationIgnored var replacingCredentials = false
    @ObservationIgnored var suppressedProbingState: Bool?
    @ObservationIgnored var installingCredentials = false
    @ObservationIgnored var hasLoadedServerSessions = false
    @ObservationIgnored var previewProvenance: [String: ChatPreviewSource] = [:]
    var chats: [String: Chat] = [:]
    private let endpointKey = "gateway.url"

    init(
        gateway: GatewayClient,
        diagnostics: any DiagnosticsSink,
        cache: OfflineChatCache = OfflineChatCache(),
        purgeCache: (@Sendable (GatewayEndpoint) async throws -> Void)? = nil,
        readCachedTranscript: (@Sendable (String, OfflineChatCache.Context) async -> CachedTranscript?)? = nil,
        defaults: UserDefaults = .standard,
        reconnectGraceDuration: Duration = .seconds(3),
        graceSleeper: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.gateway = gateway
        self.diagnostics = diagnostics
        self.cache = cache
        self.purgeCache = purgeCache ?? { try await cache.forget($0) }
        self.readCachedTranscript =
            readCachedTranscript ?? { key, context in
                await cache.transcript(for: key, in: context)
            }
        self.defaults = defaults
        self.reconnectGraceDuration = reconnectGraceDuration
        self.graceSleeper = graceSleeper
        endpoint = defaults.string(forKey: endpointKey).flatMap { try? GatewayEndpoint($0) }
    }

    func start() async {
        let updates = await gateway.updates()
        await gateway.setAuthRejectionRecorder { [weak self] endpoint, attempt, scopeMismatch in
            await self?.recordAuthRejection(for: endpoint, attempt: attempt, scopeMismatch: scopeMismatch)
        }
        diagnostics.record(.lifecycle(.launch))
        if let endpoint {
            let version = connectionVersion
            if isScopeUpgradeRequired(for: endpoint) {
                connectionState = .scopeUpgradeRequired
                needsSetup = true
            } else {
                do {
                    if try await gateway.hasDeviceToken(for: endpoint) {
                        if self.endpoint == endpoint, connectionVersion == version {
                            try? await activateCache(for: endpoint, replacingCredentials: false, version: version)
                        }
                        let canConnect = !Task.isCancelled && !replacingCredentials && !installingCredentials
                        if canConnect, self.endpoint == endpoint, connectionVersion == version {
                            let attempt = UUID()
                            credentialAttempt = attempt
                            await gateway.connect(to: endpoint, attemptID: attempt)
                        }
                    } else if self.endpoint == endpoint, connectionVersion == version {
                        needsSetup = true
                    }
                } catch {
                    if self.endpoint == endpoint, connectionVersion == version {
                        connectionState = .failed(error.localizedDescription)
                        needsSetup = true
                    }
                }
            }
        } else {
            needsSetup = true
        }
        for await observation in updates {
            handleObservation(observation)
        }
    }

    func handleObservation(_ observation: GatewayObservation) {
        guard !replacingCredentials else { return recordSuppressedObservation(observation) }
        if case .connection(.connected, _) = observation.update {
            guard observation.endpoint == endpoint, observation.attemptID == credentialAttempt else { return }
            handle(observation.update, endpoint: observation.endpoint, attempt: observation.attemptID)
            return
        }
        let attemptMatches = observation.attemptID == nil || observation.attemptID == credentialAttempt
        if attemptMatches, observation.endpoint == endpoint || endpoint == nil {
            handle(observation.update, endpoint: observation.endpoint, attempt: observation.attemptID)
        }
    }

    func connect(address: String, token: String) async throws {
        guard !installingCredentials else { throw GatewayError.disconnected }
        let next = try GatewayEndpoint(address)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacing = !token.isEmpty
        installingCredentials = true
        defer { installingCredentials = false }
        try await validateConnectCredentials(for: next, replacing: replacing)
        let switching = replacing || endpoint != next
        let sameOrigin = endpoint?.origin == next.origin
        if replacing, !sameOrigin { try await purgeBeforeConnect(next) }
        if switching { setReplacingCredentials(true) }
        defer { if switching { setReplacingCredentials(false) } }
        if replacing, sameOrigin { try await purgeBeforeConnect(next, disconnectCurrent: true) }
        if replacing { try await beginReplacementOrRecover(next) }
        if switching {
            await gateway.clearConnection(preservingReplacementState: replacing)
            resetChats()
        }
        let version = connectionVersion
        endpoint = next
        connectionState = .connecting
        defaults.set(next.url.absoluteString, forKey: endpointKey)
        if !replacing {
            needsSetup = false
            try? await activateCache(for: next, replacingCredentials: false, version: version)
        }
        guard endpoint == next, connectionVersion == version else { return }
        let attempt = UUID()
        credentialAttempt = attempt
        setReplacingCredentials(false)
        await gateway.connect(to: next, token: replacing ? token : nil, attemptID: attempt)
    }

    func retry() async {
        guard !replacingCredentials, !installingCredentials else { return }
        await gateway.retry()
    }

    func forget() async throws {
        guard !installingCredentials else { throw GatewayError.disconnected }
        guard let endpoint else { return }
        installingCredentials = true
        defer { installingCredentials = false }
        let result = await gateway.forgetCredentials(endpoint)
        guard result.tokenRemoved else {
            if let error = result.error { throw error }
            return
        }
        clearScopeUpgradeRequired(for: endpoint)
        credentialAttempt = UUID()
        connectionState = .disconnected
        resetChats()
        needsSetup = true
        var cacheError: (any Error)?
        do {
            try await cache.forget(endpoint)
        } catch {
            cacheError = error
        }
        if let error = result.error ?? cacheError { throw error }
    }

    @discardableResult
    func sceneChanged(isActive: Bool) -> Task<Void, Never> {
        isSceneActive = isActive
        sceneRevision += 1
        let revision = sceneRevision
        if isActive {
            activatedForegroundEpoch = backgroundEpoch
            if connectionState == .connecting, reconnectGraceActive, graceTask == nil {
                startReconnectGrace()
            } else if connectionState == .connected, reconnectGraceActive {
                endReconnectGrace()
            }
            diagnostics.record(.lifecycle(.foreground))
        } else {
            backgroundEpoch += 1
            pauseReconnectGrace()
            diagnostics.record(.lifecycle(.background))
        }
        return Task { await gateway.setSceneActive(isActive, revision: revision) }
    }

    func refreshSessions() async { await loadSessions(offset: 0) }
    func loadMoreSessions() async {
        guard !loadingSessions, let offset = nextSessionsOffset else { return }
        await loadSessions(offset: offset)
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
            await recordIncognitoFlags([session])
            guard connectionVersion == version else { return nil }
            if !sessions.contains(where: { $0.key == session.key }) { sessions.insert(session, at: 0) }
            if loadingSessions {
                listVersion = UUID()
                loadingSessions = false
                scheduleRefresh(nil, includeSessions: true)
            }
            await persistSessions(version: version)
            guard connectionVersion == version else { return nil }
            return session
        } catch {
            if connectionVersion == version { creationError = error.localizedDescription }
            return nil
        }
    }

    func chat(_ key: String) -> Chat { chats[key] ?? Chat() }
    func refreshChat(_ key: String) async { await coalescedRefresh(key) }

    func image(
        _ source: String, sessionKey: String, messageID: String, variant: GatewayImageVariant = .thumbnail
    ) async throws -> Data {
        let version = connectionVersion
        if variant == .thumbnail, !isIncognito(sessionKey), let context = cacheContext {
            let cached = await cache.thumbnail(
                source: source, sessionKey: sessionKey, messageID: messageID, in: context
            )
            try Task.checkCancellation()
            guard connectionVersion == version else { throw GatewayError.disconnected }
            if cacheContext == context, let cached, !isIncognito(sessionKey) { return cached }
        }
        let bytes = try await gateway.historyImage(
            source, sessionKey: sessionKey, messageID: messageID, variant: variant
        )
        try Task.checkCancellation()
        guard connectionVersion == version else { throw GatewayError.disconnected }
        if variant == .thumbnail, let activeContext = cacheContext, !isIncognito(sessionKey) {
            await cache.storeThumbnail(
                bytes, source: source, sessionKey: sessionKey, messageID: messageID, in: activeContext
            )
            try Task.checkCancellation()
            guard connectionVersion == version else { throw GatewayError.disconnected }
        }
        return bytes
    }

    func resetChats() {
        connectionVersion = UUID()
        openGeneration += 1
        pendingLocalSendIntent = nil
        cacheContext = nil
        listVersion = UUID()
        creationID = UUID()
        for entry in refreshTasks.values { entry.task.cancel() }
        refreshTasks.removeAll()
        pendingRefreshIntents.removeAll()
        trailingFinalRefreshedRuns.removeAll()
        refreshedNoticeKeys.removeAll()
        incognitoKeys.removeAll()
        hasLoadedServerSessions = false
        previewProvenance.removeAll()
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
        onConnectionScopeReset?(connectionVersion)
    }

    func setSessions(_ items: [ChatSession]) { sessions = items }
    func setSelectedKey(_ key: String?) { selectedKey = key }
    func setConnectionState(_ state: ConnectionState, policy: GatewayPolicy) {
        connectionState = state
        self.policy = policy
    }
    func setProbing(_ active: Bool) { isProbing = active }
    func setReconnectGrace(_ active: Bool) { reconnectGraceActive = active }
    func requireSetup() { needsSetup = true }
    func clearNeedsSetup() { needsSetup = false }
    func setSessionsError(_ message: String?) { sessionsError = message }
    func setSessionList(_ visible: [ChatSession], offset: Int, nextOffset: Int?) {
        let loaded = Set(sessions.map(\.key))
        if offset == 0 { hasLoadedServerSessions = true }
        sessions = offset == 0 ? visible : sessions + visible.filter { !loaded.contains($0.key) }
        nextSessionsOffset = nextOffset.flatMap { $0 > offset ? $0 : nil }
    }
    func setLoadingSessions(_ loading: Bool) {
        loadingSessions = loading
        guard loading else { return }
        sessionsError = nil
        creationError = nil
    }
}
