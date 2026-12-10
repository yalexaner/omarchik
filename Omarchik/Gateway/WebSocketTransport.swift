import Foundation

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
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            task.sendPing { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
    func setReceiveLimit(_ bytes: Int) { task.maximumMessageSize = bytes }
}
