import Foundation

extension GatewayClient {
    struct LinkPing {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: PingWaiter]
    }

    struct PingWaiter {
        let started: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    func setSceneActive(_ active: Bool, revision: Int) {
        guard revision > sceneRevision else { return }
        sceneRevision = revision
        if active {
            let wasSuspended = sceneSuspended
            sceneSuspended = false
            guard !credentialPurgeInProgress else { return }
            if wasSuspended, state == .connecting {
                restart()
            } else {
                foreground()
            }
        } else {
            sceneSuspended = true
            stop(preservingRetryDeadline: true)
            if state == .connected { transition(.connecting) }
        }
    }

    func pauseForCredentialPurge(disconnectCurrent: Bool) {
        credentialPurgeInProgress = true
        if disconnectCurrent || state == .connecting { stop(preservingRetryDeadline: true) }
        if disconnectCurrent, state == .connected { transition(.connecting) }
    }

    func recoverFromCredentialPurgeFailure() {
        credentialPurgeInProgress = false
        guard !sceneSuspended, link == nil, state == .connecting || state == .connected else { return }
        restart()
    }

    func waitForPreservedRetry(generation: UUID) async throws {
        guard self.generation == generation, !Task.isCancelled else { throw CancellationError() }
        if let deadline = rateLimitedUntil {
            sleepingBackoff = true
            try await ContinuousClock().sleep(until: deadline)
            guard self.generation == generation, !Task.isCancelled else { throw CancellationError() }
            sleepingBackoff = false
            rateLimitedUntil = nil
        }
    }

    var hasTerminalConnectionState: Bool {
        switch state {
        case .failed, .pairingPending, .scopeUpgradeRequired: true
        default: false
        }
    }

    @discardableResult
    func recordTerminalFailure(_ failure: GatewayError) -> Bool {
        if failure == .pairingRequired {
            transition(.pairingPending)
        } else if failure == .scopeMismatch {
            transition(.scopeUpgradeRequired)
        } else if !failure.connectionCanRetry {
            transition(.failed(failure.localizedDescription))
        } else {
            return false
        }
        return true
    }

    func recordRetryDeadline(_ milliseconds: Int?) {
        guard let milliseconds else { return }
        rateLimitedUntil = ContinuousClock.now.advanced(by: .milliseconds(milliseconds))
    }

    func waitBeforeReconnect(backoff: Int, generation: UUID) async throws {
        let delay = Duration.milliseconds(backoff * 1_000 + Int.random(in: 0...250))
        let localDeadline = ContinuousClock.now.advanced(by: delay)
        let deadline = max(localDeadline, rateLimitedUntil ?? localDeadline)
        sleepingBackoff = true
        defer {
            if self.generation == generation { (sleepingBackoff, rateLimitedUntil) = (false, nil) }
        }
        try await ContinuousClock().sleep(until: deadline)
    }

    func ping(_ link: Link, started: ContinuousClock.Instant = .now) async throws {
        let waiter = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard self.link?.id == link.id else { throw GatewayError.disconnected }
            try await withCheckedThrowingContinuation { continuation in
                if pendingPing == nil {
                    let id = UUID()
                    let task = Task { [weak self] in
                        let result: Result<Void, any Error>
                        do {
                            try await link.socket.ping()
                            result = .success(())
                        } catch {
                            result = .failure(error)
                        }
                        await self?.completePing(id, result: result)
                    }
                    pendingPing = LinkPing(id: id, task: task, waiters: [:])
                }
                pendingPing?.waiters[waiter] = PingWaiter(started: started, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelPingWaiter(waiter) }
        }
    }

    private func completePing(_ id: UUID, result: Result<Void, any Error>) {
        guard let ping = pendingPing, ping.id == id else { return }
        pendingPing = nil
        for waiter in ping.waiters.values {
            let sawInbound = link.map { $0.lastFrame > waiter.started } ?? false
            waiter.continuation.resume(with: sawInbound ? .success(()) : result)
        }
    }

    private func cancelPingWaiter(_ id: UUID) {
        pendingPing?.waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }

    func watch(_ id: UUID) async throws {
        while let link, link.id == id {
            let age = connectingAge(link.opened)
            if link.ready {
                if link.lastFrame.duration(to: .now) >= tickDeadline { throw GatewayError.timedOut }
            } else if age >= handshakeTimeout || (!link.challenged && age >= challengeTimeout) {
                throw GatewayError.timedOut
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    func endPing() {
        if let ping = pendingPing {
            pendingPing = nil
            ping.task.cancel()
            for waiter in ping.waiters.values { waiter.continuation.resume(throwing: GatewayError.disconnected) }
        }
    }
}
