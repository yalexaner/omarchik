import Foundation
import Synchronization
import Testing

@testable import Omarchik

struct ScopeAndBootstrapAuthTests {
    enum BootstrapHelloFailure: Sendable {
        case missingToken
        case emptyToken
        case saveFailure
        case absentPayload
    }

    @Test func scopeMismatchDecodesFromBothDetailsAndTopLevelCode() throws {
        let payloads = [
            #"{"code":"AUTH_SCOPE_MISMATCH"}"#,
            #"{"code":"AUTH_INVALID","details":{"code":"AUTH_SCOPE_MISMATCH"}}"#,
            #"{"code":"AUTH_SCOPE_MISMATCH","details":{"code":"AUTH_INVALID"}}"#
        ]
        for json in payloads {
            let decoded = try JSONDecoder().decode(ResponseError.self, from: Data(json.utf8))
            let error = decoded.gatewayError
            #expect(error == .scopeMismatch)
            #expect(!decoded.isExplicitAuthInvalid)
            #expect(!error.connectionCanRetry)
            #expect(error.rejectsDeviceCredentials)
        }
        #expect(ConnectionState.scopeUpgradeRequired.diagnosticCode == "scope_upgrade_required")
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [BootstrapHelloFailure.missingToken, .emptyToken, .saveFailure, .absentPayload]
    )
    func bootstrapHelloFailureFailsClosedAndCommitsMarkerPreHello(mode: BootstrapHelloFailure) async throws {
        let endpoint = try GatewayEndpoint("wss://example.com")
        let tokenAccount = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        let credentials = FailingCredentials()
        try credentials.save(Data("REDACTED_STALE_TOKEN".utf8), account: tokenAccount)
        if mode == .saveFailure { credentials.failSaveAccount(tokenAccount) }

        let first = ProbeSocket()
        let secondBootstrap = ProbeSocket()
        let tokenless = ProbeSocket()
        let pool = Mutex([first, secondBootstrap, tokenless])
        let client = GatewayClient(credentials: credentials) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        let freshClient = GatewayClient(credentials: credentials) { _ in ProbeSocket() }
        defer {
            await client.stop()
            first.close()
            secondBootstrap.close()
            tokenless.close()
        }

        await client.connect(to: endpoint, token: "REDACTED_BOOTSTRAP_TOKEN")
        first.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":123}}"#)
        let connect = try await first.nextRequest(method: "connect")
        // Pending marker is committed before hello arrives, visible to a fresh client sharing credentials.
        #expect(try await client.hasDeviceToken(for: endpoint) == false)
        #expect(try await freshClient.hasDeviceToken(for: endpoint) == false)

        emitBootstrapHelloFailure(on: first, id: connect.id, mode: mode)
        let expected: GatewayError = mode == .saveFailure ? .credentialsUnavailable : .invalidResponse
        try await waitUntil { await client.state == .failed(expected.localizedDescription) }
        if mode != .absentPayload { #expect(await client.bootstrapToken == nil) }
        #expect(try await client.hasDeviceToken(for: endpoint) == false)
        #expect(try await freshClient.hasDeviceToken(for: endpoint) == false)

        // A second direct bootstrap that fails AUTH_INVALID must NOT clear the earlier unresolved marker.
        await client.connect(to: endpoint, token: "REDACTED_BAD_SECOND_TOKEN")
        secondBootstrap.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n2","ts":124}}"#)
        let secondConnect = try await secondBootstrap.nextRequest(method: "connect")
        secondBootstrap.emit(#"{"type":"res","id":"\#(secondConnect.id)","ok":false,"error":{"code":"AUTH_INVALID"}}"#)
        try await waitUntil { await client.state == .failed(GatewayError.authentication.localizedDescription) }
        #expect(try await client.hasDeviceToken(for: endpoint) == false)

        // Tokenless reconnect must not fall back to the stale Keychain token.
        await client.connect(to: endpoint, token: nil)
        try await waitUntil { await client.state == .failed(GatewayError.authentication.localizedDescription) }
        #expect(!tokenless.isOpened)
    }

    private func emitBootstrapHelloFailure(on socket: ProbeSocket, id: String, mode: BootstrapHelloFailure) {
        if mode == .absentPayload {
            socket.emit(#"{"type":"res","id":"\#(id)","ok":true}"#)
            return
        }
        let authJSON =
            switch mode {
            case .missingToken, .absentPayload: ""
            case .emptyToken: #","auth":{"deviceToken":""}"#
            case .saveFailure: #","auth":{"deviceToken":"REDACTED_NEW_TOKEN"}"#
            }
        socket.replyJSON(
            id: id,
            payload: """
                {"type":"hello-ok","protocol":4\(authJSON),
                "policy":{"maxPayload":10485760,"maxBufferedBytes":33554432,"tickIntervalMs":30000}}
                """
        )
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func persistedScopeRequirementBlocksColdStart() async throws {
        let suite = "omarchik.coldscope.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: root) }

        let endpoint = try GatewayEndpoint("wss://example.com")
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        defaults.set([OfflineChatCache.digest(endpoint.origin)], forKey: ChatStore.scopeUpgradeOriginsKey)
        let credentials = TestCredentials()
        credentials.save(
            Data("REDACTED_UNDERSCOPED_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: endpoint.origin)
        )
        let socket = ProbeSocket()
        let gateway = GatewayClient(credentials: credentials) { _ in socket }
        let store = ChatStore(
            gateway: gateway, diagnostics: SilentDiagnostics(), cache: OfflineChatCache(root: root), defaults: defaults
        )
        let runner = Task { await store.start() }
        defer {
            runner.cancel()
            await gateway.stop()
            socket.close()
        }
        try await waitOnMain { store.connectionState == .scopeUpgradeRequired && store.needsSetup }
        #expect(store.cacheContext == nil)
        #expect(!socket.isOpened)
    }

    @Test(.timeLimit(.minutes(1))) func deviceHandshakeSucceedsWithoutTokenRotation() async throws {
        let endpoint = try GatewayEndpoint("wss://example.com")
        let credentials = TestCredentials()
        credentials.save(
            Data("REDACTED_DEVICE_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: endpoint.origin)
        )
        let socket = ProbeSocket()
        let client = GatewayClient(credentials: credentials) { _ in socket }
        defer {
            await client.stop()
            socket.close()
        }
        await client.connect(to: endpoint)
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":123}}"#)
        let connect = try await socket.nextRequest(method: "connect")
        socket.replyJSON(
            id: connect.id,
            payload: """
                {"type":"hello-ok","protocol":4,
                "policy":{"maxPayload":10485760,"maxBufferedBytes":33554432,"tickIntervalMs":30000}}
                """
        )
        try await waitUntil { await client.state == .connected }
        #expect(try await client.hasDeviceToken(for: endpoint))
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func scopeMismatchPersistsAcrossBadTokenAndPairingRetry() async throws {
        let suite = "omarchik.scope.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: root) }

        let endpoint = try GatewayEndpoint("wss://example.com")
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let cache = OfflineChatCache(root: root)
        let ctx = try await cache.activate(endpoint, replacingCredentials: false)
        await cache.storeSessions([ChatSession(key: "s1", title: "Cached")], in: ctx)

        let credentials = TestCredentials()
        credentials.save(
            Data("REDACTED_OLD_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: endpoint.origin)
        )
        let first = ProbeSocket()
        let badTokenSocket = ProbeSocket()
        let pairingSocket = ProbeSocket()
        let retrySocket = ProbeSocket()
        let pool = Mutex([first, badTokenSocket, pairingSocket, retrySocket])
        let gateway = GatewayClient(credentials: credentials) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        let store = ChatStore(gateway: gateway, diagnostics: SilentDiagnostics(), cache: cache, defaults: defaults)
        let runner = Task { await store.start() }
        defer {
            runner.cancel()
            await gateway.stop()
            first.close()
            badTokenSocket.close()
            pairingSocket.close()
            retrySocket.close()
        }

        // 1) Device token rejected with AUTH_SCOPE_MISMATCH.
        try await rejectWithScopeMismatch(on: first, store: store, endpoint: endpoint)

        // 2) Submitting a bad bootstrap token must NOT clear scope requirement or revive the old device token.
        try await verifyBadTokenPreservesScopeRequirement(
            on: badTokenSocket, store: store, gateway: gateway, endpoint: endpoint
        )

        // 3) Valid bootstrap token -> PAIRING_REQUIRED -> Retry -> connected unblocks cache and clears setup.
        try await verifyUpgradeThroughPairingRetry(
            pairingSocket: pairingSocket, retrySocket: retrySocket, store: store, endpoint: endpoint
        )
    }

    @MainActor private func rejectWithScopeMismatch(
        on socket: ProbeSocket, store: ChatStore, endpoint: GatewayEndpoint
    ) async throws {
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n1","ts":1}}"#)
        let req = try await socket.nextRequest(method: "connect")
        socket.emit(#"{"type":"res","id":"\#(req.id)","ok":false,"error":{"code":"AUTH_SCOPE_MISMATCH"}}"#)
        try await waitOnMain { store.connectionState == .scopeUpgradeRequired && store.needsSetup }
        #expect(store.isCacheBlocked(for: endpoint))
        #expect(store.isScopeUpgradeRequired(for: endpoint))
        #expect(store.requiresBootstrapToken(for: endpoint.url.absoluteString))
    }

    @MainActor private func verifyBadTokenPreservesScopeRequirement(
        on socket: ProbeSocket, store: ChatStore, gateway: GatewayClient, endpoint: GatewayEndpoint
    ) async throws {
        try await store.connect(address: endpoint.url.absoluteString, token: "REDACTED_BAD_TOKEN")
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n2","ts":2}}"#)
        let req = try await socket.nextRequest(method: "connect")
        socket.emit(#"{"type":"res","id":"\#(req.id)","ok":false,"error":{"code":"AUTH_INVALID"}}"#)
        try await waitOnMain { store.connectionState == .failed(GatewayError.authentication.localizedDescription) }
        #expect(store.isScopeUpgradeRequired(for: endpoint))
        #expect(store.requiresBootstrapToken(for: endpoint.url.absoluteString))
        #expect(try await gateway.hasDeviceToken(for: endpoint) == false)
        await #expect(throws: GatewayError.scopeMismatch) {
            try await store.connect(address: endpoint.url.absoluteString, token: "")
        }
        store.handleObservation(GatewayObservation(endpoint: endpoint, update: .connection(.connected, .fallback)))
        #expect(store.needsSetup && store.isCacheBlocked(for: endpoint))
    }

    @MainActor private func verifyUpgradeThroughPairingRetry(
        pairingSocket: ProbeSocket, retrySocket: ProbeSocket, store: ChatStore, endpoint: GatewayEndpoint
    ) async throws {
        try await store.connect(address: endpoint.url.absoluteString, token: "REDACTED_UPGRADE_TOKEN")
        #expect(store.isCacheBlocked(for: endpoint) && store.cacheContext == nil && store.needsSetup)
        pairingSocket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n3","ts":3}}"#)
        let req3 = try await pairingSocket.nextRequest(method: "connect")
        pairingSocket.emit(#"{"type":"res","id":"\#(req3.id)","ok":false,"error":{"code":"PAIRING_REQUIRED"}}"#)
        try await waitOnMain { store.connectionState == .pairingPending }
        #expect(store.needsSetup && store.isCacheBlocked(for: endpoint))

        await store.retry()
        retrySocket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n4","ts":4}}"#)
        let req4 = try await retrySocket.nextRequest(method: "connect")
        retrySocket.replyJSON(
            id: req4.id,
            payload: """
                {"type":"hello-ok","protocol":4,"auth":{"deviceToken":"REDACTED_UPGRADED_TOKEN"},
                "policy":{"maxPayload":10485760,"maxBufferedBytes":33554432,"tickIntervalMs":30000}}
                """
        )
        try await waitOnMain { store.connectionState == .connected && !store.needsSetup && store.cacheContext != nil }
        #expect(!store.isCacheBlocked(for: endpoint))
        #expect(!store.isScopeUpgradeRequired(for: endpoint))
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func forgetDisconnectsAndClearsStateWhenMarkerRemovalFails() async throws {
        let suite = "omarchik.forgetmarker.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: root) }

        let endpoint = try GatewayEndpoint("wss://example.com")
        let tokenAccount = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        let markerAccount = DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin)
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let cache = OfflineChatCache(root: root)
        let ctx = try await cache.activate(endpoint, replacingCredentials: false)
        await cache.storeSessions([ChatSession(key: "s1", title: "Cached")], in: ctx)

        let credentials = FailingCredentials()
        try credentials.save(Data("REDACTED_TOKEN".utf8), account: tokenAccount)
        credentials.failRemoveAccount(markerAccount)
        let socket = ProbeSocket()
        let gateway = GatewayClient(credentials: credentials) { _ in socket }
        let store = ChatStore(gateway: gateway, diagnostics: SilentDiagnostics(), cache: cache, defaults: defaults)
        let runner = Task { await store.start() }
        defer {
            runner.cancel()
            await gateway.stop()
            socket.close()
        }

        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":1}}"#)
        let req = try await socket.nextRequest(method: "connect")
        socket.replyJSON(
            id: req.id,
            payload: """
                {"type":"hello-ok","protocol":4,
                "policy":{"maxPayload":10485760,"maxBufferedBytes":33554432,"tickIntervalMs":30000}}
                """
        )
        try await waitOnMain { store.connectionState == .connected && store.cacheContext != nil }
        store.markScopeUpgradeRequired(for: endpoint)

        await #expect(throws: GatewayError.credentialsUnavailable) { try await store.forget() }
        #expect(socket.isClosed)
        #expect(await gateway.state == .disconnected)
        #expect(credentials.read(tokenAccount) == nil)
        #expect(store.connectionState == .disconnected && store.needsSetup)
        #expect(store.sessions.isEmpty && store.chats.isEmpty && store.cacheContext == nil)
        #expect(!store.isScopeUpgradeRequired(for: endpoint))
        let postCtx = try await cache.activate(endpoint, replacingCredentials: false)
        #expect(await cache.sessions(in: postCtx).isEmpty)
    }

    @MainActor private func waitOnMain(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class FailingCredentials: CredentialStore {
    private struct State {
        var items: [String: Data] = [:]
        var failSave: Set<String> = []
        var failRemove: Set<String> = []
    }

    private let state = Mutex(State())

    func failSaveAccount(_ account: String) {
        _ = state.withLock { $0.failSave.insert(account) }
    }

    func failRemoveAccount(_ account: String) {
        _ = state.withLock { $0.failRemove.insert(account) }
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
