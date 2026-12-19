import Foundation
import Synchronization

protocol WebSocketTransport: Sendable {
    func open()
    func close()
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func ping() async throws
    func setReceiveLimit(_ bytes: Int)
}

struct URLSessionWebSocketTransport: WebSocketTransport {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoGatewayRedirects(), delegateQueue: nil)
        self.session = session
        self.task = session.webSocketTask(with: url)
        task.maximumMessageSize = GatewayPolicy.fallback.receiveLimit
    }

    func open() { task.resume() }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func send(_ data: Data) async throws {
        guard let text = String(data: data, encoding: .utf8) else { throw GatewayError.invalidResponse }
        try await task.send(.string(text))
    }

    func receive() async throws -> Data {
        switch try await task.receive() {
        case .string(let text): Data(text.utf8)
        case .data(let data): data
        @unknown default: throw GatewayError.invalidResponse
        }
    }

    func ping() async throws {
        try await Self.awaitPong { callback in task.sendPing(pongReceiveHandler: callback) }
    }

    static func awaitPong(_ send: (@escaping @Sendable ((any Error)?) -> Void) -> Void) async throws {
        let pong = PendingPong()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard pong.install(continuation) else { return }
                send { error in
                    pong.finish(error.map { .failure($0) } ?? .success(()))
                }
            }
        } onCancel: {
            pong.finish(.failure(CancellationError()))
        }
    }

    func setReceiveLimit(_ bytes: Int) { task.maximumMessageSize = bytes }
}

private final class PendingPong: Sendable {
    private enum State {
        case empty
        case waiting(CheckedContinuation<Void, any Error>)
        case completed(Result<Void, any Error>)
    }

    private let state = Mutex<State>(.empty)

    func install(_ continuation: CheckedContinuation<Void, any Error>) -> Bool {
        let completed = state.withLock { state -> Result<Void, any Error>? in
            if case .completed(let result) = state { return result }
            state = .waiting(continuation)
            return nil
        }
        guard let completed else { return true }
        continuation.resume(with: completed)
        return false
    }

    func finish(_ result: Result<Void, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            switch state {
            case .empty:
                state = .completed(result)
                return nil
            case .waiting(let continuation):
                state = .completed(result)
                return continuation
            case .completed:
                return nil
            }
        }
        continuation?.resume(with: result)
    }
}
