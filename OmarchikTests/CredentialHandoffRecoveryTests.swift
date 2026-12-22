import Foundation
import Synchronization
import Testing

@testable import Omarchik

struct CredentialHandoffRecoveryTests {
    @Test(.timeLimit(.minutes(1))) @MainActor func settingsDraftNeverPairsNewTokenWithOldGateway() async throws {
        let suite = "omarchik.draft.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: root) }

        let gate = AsyncGate()
        let firstSocket = ProbeSocket()
        let secondSocket = ProbeSocket()
        let pool = Mutex([firstSocket, secondSocket])
        let gateway = GatewayClient(credentials: TestCredentials()) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        let store = ChatStore(
            gateway: gateway,
            diagnostics: SilentDiagnostics(),
            cache: OfflineChatCache(root: root),
            purgeCache: { endpoint in
                if endpoint.url.host == "a.example.com" { await gate.wait() }
            },
            defaults: defaults
        )
        defer {
            await gateway.stop()
            firstSocket.close()
            secondSocket.close()
        }

        var draft = SettingsCredentialsDraft(address: "wss://a.example.com", token: "REDACTED_TOKEN_A")
        let first = draft.beginSubmission()
        let firstConnect = Task {
            try await store.connect(address: first.address, token: first.token)
            draft.completeSubmission(first, resolvedAddress: store.endpoint?.url.absoluteString)
        }
        await gate.waitUntilEntered()
        draft.address = "wss://b.example.com"
        draft.token = "REDACTED_TOKEN_B"
        await gate.release()
        try await firstConnect.value

        #expect(draft.address == "wss://b.example.com")
        #expect(draft.token == "REDACTED_TOKEN_B")

        let second = draft.beginSubmission()
        try await store.connect(address: second.address, token: second.token)
        draft.completeSubmission(second, resolvedAddress: store.endpoint?.url.absoluteString)
        #expect(store.endpoint?.url.absoluteString == "wss://b.example.com")
        #expect(await gateway.bootstrapToken == "REDACTED_TOKEN_B")
        #expect(draft.address == "wss://b.example.com")
        #expect(draft.token.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func crossOriginMarkerFailureKeepsPreviousCacheAndIncognitoSweep() async throws {
        let suite = "omarchik.crossorigin.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: root) }

        let endpointA = try GatewayEndpoint("wss://a.example.com")
        let endpointB = try GatewayEndpoint("wss://b.example.com")
        defaults.set(endpointA.url.absoluteString, forKey: "gateway.url")

        let cache = OfflineChatCache(root: root)
        let seededA = try await cache.activate(endpointA, replacingCredentials: false)
        await cache.storeSessions(
            [ChatSession(key: "s-pub", title: "Public"), ChatSession(key: "s-priv", title: "Private")], in: seededA
        )
        let secret = CachedTranscript(
            messages: [ChatMessage(role: "user", id: "m1", content: [.text("secret")])],
            deltaCursor: nil, olderPage: nil
        )
        await cache.storeTranscript(secret, for: "s-priv", in: seededA)

        let credentials = MarkerFailingCredentials()
        let tokenAccount = DeviceIdentity.tokenAccount(origin: endpointA.origin)
        try credentials.save(Data("REDACTED_TOKEN_A".utf8), account: tokenAccount)
        credentials.failSaveAccount(DeviceIdentity.pendingReplacementAccount(origin: endpointB.origin))

        let socketA = ProbeSocket()
        let gateway = GatewayClient(credentials: credentials) { _ in socketA }
        let store = ChatStore(gateway: gateway, diagnostics: SilentDiagnostics(), cache: cache, defaults: defaults)
        let runner = Task { await store.start() }
        defer {
            runner.cancel()
            await gateway.stop()
            socketA.close()
        }

        try await completeHello(on: socketA, store: store)
        _ = try await socketA.nextRequest(method: "sessions.list")
        store.chats["s-pub"] = Chat(run: StreamingReply(id: "run-1"))
        let refreshesBefore = store.scheduledSessionsRefreshCount

        await #expect(throws: GatewayError.credentialsUnavailable) {
            try await store.connect(address: endpointB.url.absoluteString, token: "REDACTED_TOKEN_B")
        }
        #expect(store.endpoint == endpointA && store.connectionState == .connected && store.cacheContext != nil)
        #expect(store.scheduledSessionsRefreshCount > refreshesBefore)
        _ = try await socketA.nextRequest(method: "chat.history")
        #expect(store.chat("s-pub").loading)

        await store.recordIncognitoFlags([ChatSession(key: "s-priv", title: "Private", incognito: true)])
        store.setSessions([ChatSession(key: "s-pub", title: "Public"), ChatSession(key: "s-new", title: "New")])
        await store.persistSessions()

        let reader = OfflineChatCache(root: root)
        let freshContext = try await reader.activate(endpointA, replacingCredentials: false)
        #expect(await reader.sessions(in: freshContext).map(\.key) == ["s-pub", "s-new"])
        #expect(await reader.transcript(for: "s-priv", in: freshContext) == nil)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func sameOriginMarkerFailureReactivatesCacheAndReplaysIncognito() async throws {
        let suite = "omarchik.sameorigin.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: root) }

        let endpointA = try GatewayEndpoint("wss://a.example.com")
        defaults.set(endpointA.url.absoluteString, forKey: "gateway.url")
        let cache = OfflineChatCache(root: root)
        let credentials = MarkerFailingCredentials()
        let tokenAccountA = DeviceIdentity.tokenAccount(origin: endpointA.origin)
        try credentials.save(Data("REDACTED_TOKEN_A".utf8), account: tokenAccountA)
        credentials.failSaveAccount(DeviceIdentity.pendingReplacementAccount(origin: endpointA.origin))

        let socketA = ProbeSocket()
        let reconnectSocket = ProbeSocket()
        let pool = Mutex([socketA, reconnectSocket])
        let gateway = GatewayClient(credentials: credentials) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        let store = ChatStore(gateway: gateway, diagnostics: SilentDiagnostics(), cache: cache, defaults: defaults)
        let runner = Task { await store.start() }
        defer {
            runner.cancel()
            await gateway.stop()
            socketA.close()
            reconnectSocket.close()
        }

        try await completeHello(on: socketA, store: store)
        await store.recordIncognitoFlags([ChatSession(key: "s-priv", title: "Private", incognito: true)])

        await #expect(throws: GatewayError.credentialsUnavailable) {
            try await store.connect(address: endpointA.url.absoluteString, token: "REDACTED_TOKEN_NEW")
        }
        #expect(store.cacheContext != nil)
        store.setSessions([ChatSession(key: "s-pub", title: "Public"), ChatSession(key: "s-priv", title: "Private")])
        await store.persistSessions()

        let reader = OfflineChatCache(root: root)
        let freshContext = try await reader.activate(endpointA, replacingCredentials: false)
        #expect(await reader.sessions(in: freshContext).map(\.key) == ["s-pub"])
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func replacementRecoveryPreservesActiveProbeAndAppliesSuppressedProbingUpdate() async throws {
        let suite = "omarchik.probing.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: root) }

        let endpointA = try GatewayEndpoint("wss://a.example.com")
        let endpointB = try GatewayEndpoint("wss://b.example.com")
        defaults.set(endpointA.url.absoluteString, forKey: "gateway.url")

        let credentials = MarkerFailingCredentials()
        try credentials.save(
            Data("REDACTED_TOKEN_A".utf8), account: DeviceIdentity.tokenAccount(origin: endpointA.origin)
        )
        credentials.failSaveAccount(DeviceIdentity.pendingReplacementAccount(origin: endpointB.origin))

        let socketA = ProbeSocket()
        let gateway = GatewayClient(credentials: credentials) { _ in socketA }
        let store = ChatStore(
            gateway: gateway, diagnostics: SilentDiagnostics(), cache: OfflineChatCache(root: root), defaults: defaults
        )
        let runner = Task { await store.start() }
        defer {
            runner.cancel()
            await gateway.stop()
            socketA.close()
        }

        try await completeHello(on: socketA, store: store)
        store.setProbing(true)
        await #expect(throws: GatewayError.credentialsUnavailable) {
            try await store.connect(address: endpointB.url.absoluteString, token: "REDACTED_TOKEN_B")
        }
        #expect(store.connectionState == .connected && store.isProbing)

        store.setReplacingCredentials(true)
        store.handleObservation(
            GatewayObservation(endpoint: endpointA, update: .probing(false), attemptID: store.credentialAttempt)
        )
        #expect(store.isProbing)
        await #expect(throws: GatewayError.credentialsUnavailable) {
            try await store.beginReplacementOrRecover(endpointB)
        }
        #expect(store.connectionState == .connected && !store.isProbing)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func failedPreHelloRevertSurfacesKeychainErrorAndRecoversOnTokenlessConnect() async throws {
        let suite = "omarchik.revertfail.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: root) }

        let endpoint = try GatewayEndpoint("wss://revert.example.com")
        let tokenAccount = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        let markerAccount = DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin)
        let credentials = MarkerFailingCredentials()
        try credentials.save(Data("REDACTED_SAVED_TOKEN".utf8), account: tokenAccount)
        credentials.setFailRemoveAccount(markerAccount, fail: true)

        let sockets = (0..<4).map { _ in ProbeSocket() }
        let pool = Mutex(sockets)
        let gateway = GatewayClient(credentials: credentials) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        let store = ChatStore(
            gateway: gateway, diagnostics: SilentDiagnostics(), cache: OfflineChatCache(root: root), defaults: defaults
        )
        let runner = Task { await store.start() }
        defer {
            runner.cancel()
            await gateway.stop()
            for socket in sockets { socket.close() }
        }

        try await waitOnMain { store.needsSetup }
        try await rejectBootstrap(on: sockets[0], store: store, endpoint: endpoint, token: "REDACTED_BAD_TOKEN")
        let keyErr = GatewayError.credentialsUnavailable.localizedDescription
        try await waitOnMain { store.connectionState == .failed(keyErr) }
        #expect(try await gateway.hasDeviceToken(for: endpoint) == false)
        #expect(credentials.read(tokenAccount) == Data("REDACTED_SAVED_TOKEN".utf8))
        #expect(credentials.read(markerAccount) != nil)
        await #expect(throws: GatewayError.credentialsUnavailable) {
            try await store.connect(address: endpoint.url.absoluteString, token: "")
        }
        #expect(!sockets[1].isOpened)

        // Passive reads stay side-effect free after recovery until explicit tokenless Connect.
        credentials.setFailRemoveAccount(markerAccount, fail: false)
        #expect(try await gateway.hasDeviceToken(for: endpoint) == false)
        #expect(credentials.read(markerAccount) != nil)
        try await store.connect(address: endpoint.url.absoluteString, token: "")
        try await completeHello(on: sockets[1], store: store)
        #expect(await gateway.bootstrapToken == nil && credentials.read(markerAccount) == nil)

        try await verifySupersedingHoldClearsRetry(
            sockets: Array(sockets[2...3]), store: store, credentials: credentials,
            endpoint: endpoint, markerAccount: markerAccount
        )
    }

    @MainActor private func verifySupersedingHoldClearsRetry(
        sockets: [ProbeSocket], store: ChatStore, credentials: MarkerFailingCredentials,
        endpoint: GatewayEndpoint, markerAccount: String
    ) async throws {
        credentials.setFailRemoveAccount(markerAccount, fail: true)
        try await rejectBootstrap(on: sockets[0], store: store, endpoint: endpoint, token: "REDACTED_BAD_2")
        let keyErr = GatewayError.credentialsUnavailable.localizedDescription
        try await waitOnMain { store.connectionState == .failed(keyErr) }

        try await store.connect(address: endpoint.url.absoluteString, token: "REDACTED_SUPERSEDING")
        sockets[1].emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n4","ts":4}}"#)
        let superReq = try await sockets[1].nextRequest(method: "connect")
        credentials.setFailRemoveAccount(markerAccount, fail: false)
        sockets[1].emit(#"{"type":"res","id":"\#(superReq.id)","ok":false,"error":{"code":"AUTH_INVALID"}}"#)
        let authErr = GatewayError.authentication.localizedDescription
        try await waitOnMain { store.connectionState == .failed(authErr) }
        #expect(credentials.read(markerAccount) != nil)
        await #expect(throws: GatewayError.authentication) {
            try await store.connect(address: endpoint.url.absoluteString, token: "")
        }
    }

    @MainActor private func rejectBootstrap(
        on socket: ProbeSocket, store: ChatStore, endpoint: GatewayEndpoint, token: String
    ) async throws {
        try await store.connect(address: endpoint.url.absoluteString, token: token)
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":1}}"#)
        let req = try await socket.nextRequest(method: "connect")
        socket.emit(#"{"type":"res","id":"\#(req.id)","ok":false,"error":{"code":"AUTH_INVALID"}}"#)
    }

    @MainActor private func completeHello(on socket: ProbeSocket, store: ChatStore) async throws {
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n1","ts":1}}"#)
        let connect = try await socket.nextRequest(method: "connect")
        let hello =
            #"{"type":"hello-ok","protocol":4,"policy":{"maxPayload":10485760,"#
            + #""maxBufferedBytes":33554432,"tickIntervalMs":30000}}"#
        socket.replyJSON(id: connect.id, payload: hello)
        try await waitOnMain { store.connectionState == .connected && store.cacheContext != nil }
    }

    @MainActor private func waitOnMain(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor AsyncGate {
    private var entered = false
    private var released = false
    private var enteredContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        for continuation in enteredContinuations { continuation.resume() }
        enteredContinuations.removeAll()
        if released { return }
        await withCheckedContinuation { releaseContinuations.append($0) }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredContinuations.append($0) }
    }

    func release() {
        released = true
        for continuation in releaseContinuations { continuation.resume() }
        releaseContinuations.removeAll()
    }
}

private final class MarkerFailingCredentials: CredentialStore {
    private struct State {
        var items: [String: Data] = [:]
        var failSave: Set<String> = []
        var failRemove: Set<String> = []
    }

    private let state = Mutex(State())

    func failSaveAccount(_ account: String) {
        _ = state.withLock { $0.failSave.insert(account) }
    }

    func setFailRemoveAccount(_ account: String, fail: Bool) {
        state.withLock {
            if fail { $0.failRemove.insert(account) } else { $0.failRemove.remove(account) }
        }
    }

    func prepareInstall() {}
    func read(_ account: String) -> Data? { state.withLock { $0.items[account] } }

    func save(_ data: Data, account: String) throws {
        try state.withLock {
            if $0.failSave.contains(account) { throw GatewayError.credentialsUnavailable }
            $0.items[account] = data
        }
    }

    func remove(_ account: String) throws {
        try state.withLock {
            if $0.failRemove.contains(account) { throw GatewayError.credentialsUnavailable }
            $0.items.removeValue(forKey: account)
        }
    }
}
