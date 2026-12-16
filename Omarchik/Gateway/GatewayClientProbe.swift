import Foundation

extension GatewayClient {
    struct ActiveProbe {
        let linkID: UUID
        let nonce: UUID
        let started: ContinuousClock.Instant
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
        guard endpoint != nil else { return }
        switch state {
        case .connected:
            probeConnectedLink()
        case .connecting:
            if sleepingBackoff {
                restart()
            } else if let link {
                let age = connectingAge(link.opened)
                if (!link.challenged && age >= challengeTimeout) || age >= handshakeTimeout {
                    restart()
                }
            }
        case .disconnected:
            restart()
        case .pairingPending, .failed:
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
        let socket = link.socket
        activeProbe = ActiveProbe(linkID: linkID, nonce: nonce, started: started)
        emit(.probing(true))
        probePingTask = Task { [weak self] in
            do {
                try await socket.ping()
                await self?.finishProbeSuccess(generation: gen, linkID: linkID, nonce: nonce)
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
}
