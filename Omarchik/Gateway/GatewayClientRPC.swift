import Foundation

extension GatewayClient {
    struct Pending {
        let continuation: CheckedContinuation<Data, any Error>
        let timeout: Task<Void, Never>
        var dispatched = false
    }

    func request<Parameters: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: GatewayMethod, _ params: Parameters
    ) async throws -> Result {
        do {
            return try await requestTrackingDispatch(method, params)
        } catch let dispatchError as ChatSendDispatchError {
            throw dispatchError.underlying
        }
    }

    func requestTrackingDispatch<Parameters: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: GatewayMethod, _ params: Parameters
    ) async throws -> Result {
        guard let link, link.ready else { throw GatewayError.disconnected }
        if activeProbe != nil, Self.isMutating(method) { throw GatewayError.disconnected }
        let id = UUID().uuidString
        let encoded = try GatewayRequest.encode(id: id, method: method, params: params)
        guard encoded.count <= policy.maxPayload else { throw GatewayError.frameTooLarge }
        let started = ContinuousClock.now
        do {
            let frame = try await awaitRPCFrame(
                id: id, encoded: encoded, mutating: Self.isMutating(method), on: link
            )
            let result: Result = try decodeRPCResult(frame)
            logRPC(method, started: started, failure: nil)
            return result
        } catch let dispatchError as ChatSendDispatchError {
            logRPC(method, started: started, failure: .init(dispatchError.underlying))
            throw dispatchError
        } catch {
            logRPC(method, started: started, failure: .init(error))
            throw error
        }
    }

    private func awaitRPCFrame(id: String, encoded: Data, mutating: Bool, on link: Link) async throws -> Data {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timeout = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(30))
                        await self?.failRequest(id, with: GatewayError.timedOut)
                    } catch {}
                }
                pending[id] = Pending(continuation: continuation, timeout: timeout)
                Task { await self.send(encoded, request: id, mutating: mutating, on: link) }
            }
        } onCancel: {
            Task { await self.failRequest(id, with: CancellationError()) }
        }
    }

    private func decodeRPCResult<Result: Decodable>(_ frame: Data) throws -> Result {
        let response: ResponsePayload<Result>
        do {
            response = try JSONDecoder().decode(ResponsePayload<Result>.self, from: frame)
        } catch {
            throw ChatSendDispatchError(underlying: error, dispatched: true)
        }
        do {
            return try response.value()
        } catch {
            throw ChatSendDispatchError(underlying: error, dispatched: response.succeeded)
        }
    }
}
