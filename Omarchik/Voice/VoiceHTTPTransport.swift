import Foundation
import Synchronization

struct VoiceHTTPResponse: Sendable, Equatable {
    let statusCode: Int
    let data: Data
}

protocol VoiceHTTPTransport: Sendable {
    func send(_ request: URLRequest, responseLimit: Int) async throws -> VoiceHTTPResponse
}

final class VoiceURLSessionTransport: VoiceHTTPTransport, Sendable {
    private let delegate = VoiceURLSessionDelegate()
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 90
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, responseLimit: Int) async throws -> VoiceHTTPResponse {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let (results, continuation) = AsyncThrowingStream<VoiceHTTPResponse, any Error>.makeStream()
        delegate.register(id, limit: responseLimit, continuation: continuation)
        defer { delegate.remove(id) }
        let state = Mutex<(resumed: Bool, cancelled: Bool)>((false, false))
        return try await withTaskCancellationHandler {
            let shouldResume = state.withLock { current in
                if current.cancelled { return false }
                current.resumed = true
                return true
            }
            guard shouldResume else {
                delegate.cancel(id)
                throw CancellationError()
            }
            task.resume()
            var iterator = results.makeAsyncIterator()
            do {
                let response = try await iterator.next()
                try Task.checkCancellation()
                guard let response else { throw VoiceTranscriptionError.network }
                return response
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            let resumed = state.withLock { current in
                current.cancelled = true
                return current.resumed
            }
            if !resumed { delegate.cancel(id) }
            task.cancel()
        }
    }
}

final class VoiceURLSessionDelegate: NSObject, URLSessionDataDelegate, Sendable {
    private struct Transfer {
        let limit: Int
        let continuation: AsyncThrowingStream<VoiceHTTPResponse, any Error>.Continuation
        var statusCode: Int?
        var data = Data()
    }

    private let transfers = Mutex<[Int: Transfer]>([:])

    func register(
        _ id: Int, limit: Int, continuation: AsyncThrowingStream<VoiceHTTPResponse, any Error>.Continuation
    ) {
        transfers.withLock { $0[id] = Transfer(limit: limit, continuation: continuation) }
    }

    func remove(_ id: Int) {
        _ = transfers.withLock { $0.removeValue(forKey: id) }
    }

    func cancel(_ id: Int) {
        finish(id, error: CancellationError())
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
        guard let limit, let http = response as? HTTPURLResponse,
            !(300..<400).contains(http.statusCode), http.expectedContentLength <= Int64(limit)
        else {
            finish(id, error: VoiceTranscriptionError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        transfers.withLock { $0[id]?.statusCode = http.statusCode }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        let overflow = transfers.withLock { transfers -> Bool in
            guard let remaining = transfers[id].map({ $0.limit - $0.data.count }) else { return false }
            guard data.count <= remaining else { return true }
            transfers[id]?.data.append(data)
            return false
        }
        if overflow {
            finish(id, error: VoiceTranscriptionError.invalidResponse)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(task.taskIdentifier, error: Self.mapTransportError(error))
    }

    private func finish(_ id: Int, error: (any Error)?) {
        guard let transfer = transfers.withLock({ $0.removeValue(forKey: id) }) else { return }
        if let error {
            transfer.continuation.finish(throwing: error)
        } else if let statusCode = transfer.statusCode {
            transfer.continuation.yield(VoiceHTTPResponse(statusCode: statusCode, data: transfer.data))
            transfer.continuation.finish()
        } else {
            transfer.continuation.finish(throwing: VoiceTranscriptionError.invalidResponse)
        }
    }

    private static func mapTransportError(_ error: (any Error)?) -> (any Error)? {
        guard let error else { return nil }
        if error is CancellationError || error is VoiceTranscriptionError { return error }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return CancellationError()
            case .timedOut: return VoiceTranscriptionError.timeout
            default: return VoiceTranscriptionError.network
            }
        }
        return VoiceTranscriptionError.network
    }
}
