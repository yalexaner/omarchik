import Foundation
import Synchronization

final class LatchedGate: Sendable {
    private struct Box {
        var released = false
        var cancelled = false
        var waiter: CheckedContinuation<Void, any Error>?
    }

    private let state = Mutex(Box())

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let outcome: Result<Void, any Error>? = state.withLock { box in
                    if box.released { return .success(()) }
                    if box.cancelled || Task.isCancelled {
                        box.cancelled = true
                        return .failure(CancellationError())
                    }
                    box.waiter = cont
                    return nil
                }
                if let outcome { cont.resume(with: outcome) }
            }
        } onCancel: {
            let waiter = state.withLock { box -> CheckedContinuation<Void, any Error>? in
                box.cancelled = true
                let current = box.waiter
                box.waiter = nil
                return current
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func release() {
        let waiter = state.withLock { box -> CheckedContinuation<Void, any Error>? in
            box.released = true
            let current = box.waiter
            box.waiter = nil
            return current
        }
        waiter?.resume()
    }
}

func cachedFileNames(under root: URL) -> [String] {
    (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
        .map(\.lastPathComponent)
}
