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

final class ControlledFlushClock: Sendable {
    private struct Entry {
        let id: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var nextID = 0
        var scheduledDelays: [Duration] = []
        var cancelledCount = 0
        var active: [Entry] = []
    }

    private let state = Mutex(State())

    var scheduledDelays: [Duration] { state.withLock(\.scheduledDelays) }
    var cancelledCount: Int { state.withLock(\.cancelledCount) }
    var activeCount: Int { state.withLock { $0.active.count } }

    func sleep(_ delay: Duration) async throws {
        let id = state.withLock { state -> Int in
            state.nextID += 1
            state.scheduledDelays.append(delay)
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let alreadyCancelled = state.withLock { state -> Bool in
                    if Task.isCancelled {
                        state.cancelledCount += 1
                        return true
                    }
                    state.active.append(Entry(id: id, continuation: continuation))
                    return false
                }
                if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let pending = self.state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let idx = state.active.firstIndex(where: { $0.id == id }) else { return nil }
                state.cancelledCount += 1
                return state.active.remove(at: idx).continuation
            }
            pending?.resume(throwing: CancellationError())
        }
    }

    func fireLatest() {
        let pending = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard !state.active.isEmpty else { return nil }
            return state.active.removeLast().continuation
        }
        pending?.resume()
    }

    func cancelAll() {
        let pending = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            let list = state.active.map(\.continuation)
            state.active.removeAll()
            return list
        }
        for continuation in pending { continuation.resume(throwing: CancellationError()) }
    }
}
