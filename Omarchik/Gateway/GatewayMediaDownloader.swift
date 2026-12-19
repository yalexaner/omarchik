import Foundation
import Synchronization

final class GatewayMediaDownloader: Sendable {
    static let shared = GatewayMediaDownloader()

    private let delegate = GatewayMediaDownloadDelegate()
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func download(_ request: URLRequest, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let (results, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        delegate.register(id, limit: limit, continuation: continuation)
        defer { delegate.remove(id) }
        return try await withTaskCancellationHandler {
            task.resume()
            var iterator = results.makeAsyncIterator()
            do {
                let data = try await iterator.next()
                try Task.checkCancellation()
                guard let data else { throw GatewayError.disconnected }
                return data
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }
}

final class GatewayMediaDownloadDelegate: NSObject, URLSessionDataDelegate, Sendable {
    private struct Transfer {
        let limit: Int
        let continuation: AsyncThrowingStream<Data, any Error>.Continuation
        var data = Data()
    }

    private let transfers = Mutex<[Int: Transfer]>([:])

    func register(_ id: Int, limit: Int, continuation: AsyncThrowingStream<Data, any Error>.Continuation) {
        transfers.withLock { $0[id] = Transfer(limit: limit, continuation: continuation) }
    }

    func remove(_ id: Int) {
        _ = transfers.withLock { $0.removeValue(forKey: id) }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let id = dataTask.taskIdentifier
        let limit = transfers.withLock { $0[id]?.limit }
        guard let limit, let http = response as? HTTPURLResponse, http.statusCode == 200,
            http.mimeType?.hasPrefix("image/") == true, http.expectedContentLength <= limit
        else {
            finish(id, error: GatewayError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        let overflow = transfers.withLock { transfers in
            guard let remaining = transfers[id].map({ $0.limit - $0.data.count }) else { return false }
            guard data.count <= remaining else { return true }
            transfers[id]?.data.append(data)
            return false
        }
        if overflow {
            finish(id, error: GatewayError.frameTooLarge)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(task.taskIdentifier, error: error)
    }

    private func finish(_ id: Int, error: (any Error)?) {
        guard let transfer = transfers.withLock({ $0.removeValue(forKey: id) }) else { return }
        if let error {
            transfer.continuation.finish(throwing: error)
        } else {
            transfer.continuation.yield(transfer.data)
            transfer.continuation.finish()
        }
    }
}
