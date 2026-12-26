import Foundation

enum GatewayUpdate: Sendable {
    case connection(ConnectionState, GatewayPolicy)
    case probing(Bool)
    case foregroundAlive
    case chat(ChatEvent)
    case sessionMessage(sessionKey: String, message: ChatMessage)
    case authRejected(scopeMismatch: Bool)
}

struct GatewayObservation: Sendable {
    let endpoint: GatewayEndpoint?
    let update: GatewayUpdate
    let attemptID: UUID?
    init(endpoint: GatewayEndpoint?, update: GatewayUpdate, attemptID: UUID? = nil) {
        self.endpoint = endpoint
        self.update = update
        self.attemptID = attemptID
    }
}

extension GatewayClient {
    struct ActiveProbe {
        let linkID: UUID
        let nonce: UUID
        let started: ContinuousClock.Instant
    }

    static func connectionFailure(_ error: any Error) -> GatewayError {
        if let failure = error as? GatewayError { return failure }
        guard let urlError = error as? URLError else { return .disconnected }
        switch urlError.code {
        case .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed:
            return .untrustedGateway
        default:
            return .disconnected
        }
    }

    static func isMutating(_ method: GatewayMethod) -> Bool {
        switch method {
        case .chatSend, .chatAbort, .sessionsAbort, .sessionsCreate: true
        case .connect, .sessionsList, .chatHistory: false
        }
    }

    var isSleepingBackoff: Bool { sleepingBackoff }
    var currentGeneration: UUID { generation }
    var currentProbePingTask: Task<Void, Never>? { probePingTask }
    var currentLinkLastFrame: ContinuousClock.Instant? { link?.lastFrame }

    func foreground() {
        guard endpoint != nil, !sceneSuspended, !credentialPurgeInProgress else { return }
        switch state {
        case .connected:
            probeConnectedLink()
        case .connecting:
            if sleepingBackoff {
                if rateLimitedUntil.map({ ContinuousClock.now >= $0 }) ?? true { restart() }
            } else if let link {
                let age = connectingAge(link.opened)
                if (!link.challenged && age >= challengeTimeout) || age >= handshakeTimeout {
                    restart()
                }
            }
        case .disconnected:
            restart()
        case .pairingPending, .scopeUpgradeRequired, .failed:
            break
        }
    }

    private func probeConnectedLink() {
        guard let link else {
            restart()
            return
        }
        let age = link.lastFrame.duration(to: .now)
        if age < probeFreshnessWindow {
            emit(.foregroundAlive)
            return
        }
        if age >= tickDeadline {
            restart()
            return
        }
        if activeProbe?.linkID == link.id { return }
        let nonce = UUID()
        let started = ContinuousClock.now
        let gen = generation
        let linkID = link.id
        activeProbe = ActiveProbe(linkID: linkID, nonce: nonce, started: started)
        emit(.probing(true))
        probePingTask = Task { [weak self] in
            do {
                guard let self else { return }
                try await self.ping(link, started: started)
                await self.finishProbeSuccess(generation: gen, linkID: linkID, nonce: nonce)
            } catch {
                await self?.finishProbeFailure(generation: gen, linkID: linkID, nonce: nonce, started: started)
            }
        }
        let timeout = probeTimeout
        probeTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await self?.finishProbeFailure(generation: gen, linkID: linkID, nonce: nonce, started: started)
        }
    }

    private func finishProbeSuccess(generation: UUID, linkID: UUID, nonce: UUID) {
        guard self.generation == generation, link?.id == linkID, activeProbe?.nonce == nonce else { return }
        clearProbe()
        emit(.foregroundAlive)
    }

    private func finishProbeFailure(
        generation: UUID, linkID: UUID, nonce: UUID, started: ContinuousClock.Instant
    ) {
        guard self.generation == generation, link?.id == linkID, activeProbe?.nonce == nonce else { return }
        let lastFrame = link?.lastFrame ?? started
        clearProbe()
        if lastFrame <= started { restart() }
    }

    func completeProbeOnInboundFrame(linkID: UUID) {
        guard activeProbe?.linkID == linkID else { return }
        clearProbe()
        emit(.foregroundAlive)
    }

    func clearProbe() {
        let hadProbe = activeProbe != nil
        probePingTask?.cancel()
        probePingTask = nil
        probeTimeoutTask?.cancel()
        probeTimeoutTask = nil
        activeProbe = nil
        if hadProbe { emit(.probing(false)) }
    }

    func decodeHandshakeHello(
        _ data: Data, decoder: JSONDecoder, running: Link, credentialKind: AuthCredentialKind
    ) async throws -> Hello {
        guard link?.id == running.id else { throw GatewayError.disconnected }
        let response: ResponsePayload<Hello>
        do {
            response = try decoder.decode(ResponsePayload<Hello>.self, from: data)
        } catch is DecodingError {
            throw GatewayError.invalidResponse
        }
        do {
            return try response.value()
        } catch let failure as GatewayError {
            var terminalFailure = failure
            let explicitInvalid =
                failure == .authentication && !response.succeeded && response.error?.isExplicitAuthInvalid == true
            if credentialKind == .bootstrap, explicitInvalid, let endpoint {
                do {
                    try revertPreHelloReplacementIfEligible(for: endpoint)
                } catch {
                    terminalFailure = (error as? GatewayError) ?? .credentialsUnavailable
                }
            }
            recordTerminalFailure(terminalFailure)
            if terminalFailure == .rateLimited { recordRetryDeadline(response.error?.retryDelayMs) }
            if terminalFailure.rejectsDeviceCredentials, credentialKind == .device {
                let isScopeMismatch = terminalFailure == .scopeMismatch
                if isScopeMismatch, let endpoint { markOriginPendingReplacement(endpoint) }
                await recordAuthRejection(for: running, scopeMismatch: isScopeMismatch)
            }
            throw terminalFailure
        }
    }

    private func recordAuthRejection(for running: Link, scopeMismatch: Bool) async {
        guard link?.id == running.id else { return }
        authenticationRejectionID = running.id
        if let endpoint { await authRejectionRecorder?(endpoint, credentialAttempt, scopeMismatch) }
        guard authenticationRejectionID == running.id else { return }
        authenticationRejectionID = nil
        emit(.authRejected(scopeMismatch: scopeMismatch))
    }
}
