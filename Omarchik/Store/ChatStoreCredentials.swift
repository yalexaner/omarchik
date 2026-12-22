import Foundation

extension ChatStore {
    static let scopeUpgradeOriginsKey = "auth.scope.upgrade.origins"

    func isScopeUpgradeRequired(for endpoint: GatewayEndpoint) -> Bool {
        let origins = Set(defaults.stringArray(forKey: Self.scopeUpgradeOriginsKey) ?? [])
        return origins.contains(OfflineChatCache.digest(endpoint.origin))
    }

    func markScopeUpgradeRequired(for endpoint: GatewayEndpoint) {
        var origins = Set(defaults.stringArray(forKey: Self.scopeUpgradeOriginsKey) ?? [])
        origins.insert(OfflineChatCache.digest(endpoint.origin))
        defaults.set(Array(origins).sorted(), forKey: Self.scopeUpgradeOriginsKey)
    }

    func clearScopeUpgradeRequired(for endpoint: GatewayEndpoint) {
        var origins = Set(defaults.stringArray(forKey: Self.scopeUpgradeOriginsKey) ?? [])
        if origins.remove(OfflineChatCache.digest(endpoint.origin)) != nil {
            defaults.set(Array(origins).sorted(), forKey: Self.scopeUpgradeOriginsKey)
        }
    }

    func requiresBootstrapToken(for address: String) -> Bool {
        guard let parsed = try? GatewayEndpoint(address) else { return false }
        if isScopeUpgradeRequired(for: parsed) { return true }
        return connectionState == .scopeUpgradeRequired && endpoint?.origin == parsed.origin
    }

    func validateConnectCredentials(for next: GatewayEndpoint, replacing: Bool) async throws {
        guard !replacing else { return }
        let scopeRequired =
            isScopeUpgradeRequired(for: next)
            || (endpoint?.origin == next.origin && connectionState == .scopeUpgradeRequired)
        if scopeRequired { throw GatewayError.scopeMismatch }
        try await gateway.retryPendingReplacementRevertIfNeeded(for: next)
        guard try await gateway.hasDeviceToken(for: next) else { throw GatewayError.authentication }
    }

    func setReplacingCredentials(_ active: Bool) {
        replacingCredentials = active
        suppressedProbingState = nil
    }

    func recordSuppressedObservation(_ observation: GatewayObservation) {
        guard case .probing(let active) = observation.update else { return }
        let attemptMatches = observation.attemptID == nil || observation.attemptID == credentialAttempt
        if attemptMatches, observation.endpoint == endpoint || endpoint == nil {
            suppressedProbingState = active
        }
    }

    private func restoreRetainedObservation(_ observation: GatewayObservation) {
        let suppressedProbing = suppressedProbingState
        setReplacingCredentials(false)
        handleObservation(observation)
        if connectionState == .connected, let suppressedProbing {
            setProbing(suppressedProbing)
        }
    }

    func purgeBeforeConnect(_ endpoint: GatewayEndpoint, disconnectCurrent: Bool = false) async throws {
        await gateway.pauseForCredentialPurge(disconnectCurrent: disconnectCurrent)
        do {
            try await purgeCache(endpoint)
            if self.endpoint?.origin == endpoint.origin { cacheContext = nil }
        } catch {
            if disconnectCurrent {
                let observation = await gateway.connectionObservation()
                restoreRetainedObservation(observation)
            }
            await gateway.recoverFromCredentialPurgeFailure()
            throw error
        }
    }

    func beginReplacementOrRecover(_ endpoint: GatewayEndpoint) async throws {
        let previousEndpoint = self.endpoint
        let previousVersion = connectionVersion
        let previousAttempt = credentialAttempt
        do {
            try await gateway.beginCredentialReplacement(for: endpoint)
        } catch {
            let observation = await gateway.connectionObservation()
            let retained =
                self.endpoint == previousEndpoint && connectionVersion == previousVersion
                && credentialAttempt == previousAttempt
            if retained {
                restoreRetainedObservation(observation)
            } else {
                setReplacingCredentials(false)
            }
            await gateway.recoverFromCredentialPurgeFailure()
            await reactivateCacheAfterReplacementFailure(
                previousEndpoint: previousEndpoint, version: previousVersion, attempt: previousAttempt
            )
            throw error
        }
    }

    private func reactivateCacheAfterReplacementFailure(
        previousEndpoint: GatewayEndpoint?, version: UUID, attempt: UUID?
    ) async {
        guard let previousEndpoint, endpoint == previousEndpoint, connectionVersion == version,
            credentialAttempt == attempt, !isCacheBlocked(for: previousEndpoint),
            !isScopeUpgradeRequired(for: previousEndpoint), cacheContext == nil
        else { return }
        guard (try? await gateway.hasDeviceToken(for: previousEndpoint)) == true else { return }
        guard endpoint == previousEndpoint, connectionVersion == version,
            credentialAttempt == attempt, !isCacheBlocked(for: previousEndpoint), cacheContext == nil
        else { return }
        try? await activateCache(for: previousEndpoint, replacingCredentials: false, version: version)
        if endpoint == previousEndpoint, connectionVersion == version, credentialAttempt != attempt {
            cacheContext = nil
        }
    }
}
