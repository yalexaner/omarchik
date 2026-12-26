import Foundation

extension GatewayClient {
    func isReplacementPending(for endpoint: GatewayEndpoint) throws -> Bool {
        try withCredentialError {
            try credentials.prepareInstall()
            return try credentials.read(DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin)) != nil
        }
    }

    func eligibleDeviceToken(for endpoint: GatewayEndpoint) throws -> String? {
        try withCredentialError {
            try credentials.prepareInstall()
            guard try credentials.read(DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin)) == nil else {
                return nil
            }
            guard let bytes = try credentials.read(DeviceIdentity.tokenAccount(origin: endpoint.origin)),
                let token = String(bytes: bytes, encoding: .utf8), !token.isEmpty
            else { return nil }
            return token
        }
    }

    func beginCredentialReplacement(for endpoint: GatewayEndpoint) throws {
        try withCredentialError {
            try credentials.prepareInstall()
            let pendingAccount = DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin)
            let alreadyPending = try credentials.read(pendingAccount) != nil
            try credentials.save(Data("1".utf8), account: pendingAccount)
            replacementPreparedOrigin = endpoint.origin
            replacementRevertOrigin = alreadyPending ? nil : endpoint.origin
            failedPreHelloRevertOrigin = nil
        }
    }

    func markOriginPendingReplacement(_ endpoint: GatewayEndpoint) {
        let pendingAccount = DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin)
        try? credentials.save(Data("1".utf8), account: pendingAccount)
        if replacementRevertOrigin == endpoint.origin { replacementRevertOrigin = nil }
        if failedPreHelloRevertOrigin == endpoint.origin { failedPreHelloRevertOrigin = nil }
    }

    func prepareHandshakeCredentials(for endpoint: GatewayEndpoint) throws {
        if let bootstrapToken, !bootstrapToken.isEmpty {
            if needsBootstrapMarkerCommit {
                try beginCredentialReplacement(for: endpoint)
                replacementPreparedOrigin = nil
                needsBootstrapMarkerCommit = false
            }
            return
        }
        try retryPendingReplacementRevertIfNeeded(for: endpoint)
        guard try eligibleDeviceToken(for: endpoint) != nil else { throw GatewayError.authentication }
    }

    func handshakeAuthToken(for endpoint: GatewayEndpoint) throws -> AuthToken {
        if let bootstrapToken, !bootstrapToken.isEmpty { return .bootstrap(bootstrapToken) }
        guard let stored = try eligibleDeviceToken(for: endpoint) else { throw GatewayError.authentication }
        return .device(stored)
    }

    func sendConnectRequest(
        challenge: ConnectChallenge, running: Link, endpoint: GatewayEndpoint
    ) async throws {
        let token = try handshakeAuthToken(for: endpoint)
        let key = try DeviceIdentity.privateKey(in: credentials)
        let payload = try DeviceIdentity.connect(challenge: challenge, token: token, key: key, version: version)
        let request = try GatewayRequest.encode(id: running.connectID, method: .connect, params: payload)
        guard link?.id == running.id else { throw GatewayError.disconnected }
        link?.authCredentialKind = token.kind
        try await running.socket.send(request)
    }

    func finalizeValidatedHello(
        _ hello: Hello, running: Link, endpoint: GatewayEndpoint, credentialKind: AuthCredentialKind
    ) throws {
        let tokenAccount = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        if credentialKind == .bootstrap {
            defer {
                if link?.id == running.id { bootstrapToken = nil }
            }
            let pendingAccount = DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin)
            try withCredentialError {
                try credentials.save(Data("1".utf8), account: pendingAccount)
            }
            if failedPreHelloRevertOrigin == endpoint.origin { failedPreHelloRevertOrigin = nil }
            guard let deviceToken = hello.auth?.deviceToken, !deviceToken.isEmpty else {
                throw GatewayError.invalidResponse
            }
            try withCredentialError {
                try credentials.save(Data(deviceToken.utf8), account: tokenAccount)
                try credentials.remove(pendingAccount)
            }
            replacementPreparedOrigin = nil
            replacementRevertOrigin = nil
        } else if let deviceToken = hello.auth?.deviceToken, !deviceToken.isEmpty {
            try withCredentialError {
                try credentials.save(Data(deviceToken.utf8), account: tokenAccount)
            }
        }
    }

    func revertPreHelloReplacementIfEligible(for endpoint: GatewayEndpoint) throws {
        replacementPreparedOrigin = nil
        guard replacementRevertOrigin == endpoint.origin else { return }
        replacementRevertOrigin = nil
        needsBootstrapMarkerCommit = true
        do {
            try withCredentialError {
                try credentials.prepareInstall()
                try credentials.remove(DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin))
            }
            if failedPreHelloRevertOrigin == endpoint.origin { failedPreHelloRevertOrigin = nil }
        } catch {
            failedPreHelloRevertOrigin = endpoint.origin
            throw error
        }
    }

    func retryPendingReplacementRevertIfNeeded(for endpoint: GatewayEndpoint) throws {
        guard failedPreHelloRevertOrigin == endpoint.origin else { return }
        try withCredentialError {
            try credentials.prepareInstall()
            try credentials.remove(DeviceIdentity.pendingReplacementAccount(origin: endpoint.origin))
        }
        failedPreHelloRevertOrigin = nil
    }

    private func withCredentialError<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let failure as GatewayError {
            throw failure
        } catch {
            throw GatewayError.credentialsUnavailable
        }
    }
}
