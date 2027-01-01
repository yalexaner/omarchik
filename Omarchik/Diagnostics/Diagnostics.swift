import CryptoKit
import Foundation
import Synchronization
import UIKit

protocol DiagnosticsSink: Sendable {
    func record(_ event: DiagnosticEvent)
}

struct SilentDiagnostics: DiagnosticsSink {
    func record(_ event: DiagnosticEvent) {}
}

enum DiagnosticEvent: Sendable {
    enum Lifecycle: String, Sendable { case launch, foreground, background }
    enum Handshake: String, Sendable { case challenge, ready }
    enum MediaOutcome: String, Sendable { case selected, encoded, rejected }
    enum VoicePhase: String, Sendable {
        case recordStart = "record_start"
        case recordPause = "record_pause"
        case recordResume = "record_resume"
        case recordStop = "record_stop"
        case recordCancel = "record_cancel"
        case recordInterrupt = "record_interrupt"
        case transcribeStart = "transcribe_start"
        case transcribeComplete = "transcribe_complete"
        case transcribeFail = "transcribe_fail"
        case transcribeCancel = "transcribe_cancel"
        case discard
        case permissionDenied = "permission_denied"
    }

    enum VoiceErrorCategory: String, Sendable {
        case missingKey = "missing_key"
        case unauthorized
        case rateLimited = "rate_limited"
        case network
        case timeout
        case serverError = "server_error"
        case clientError = "client_error"
        case invalidResponse = "invalid_response"
        case incomplete
        case emptyTranscript = "empty_transcript"
        case tooLarge = "too_large"
        case cancelled
        case tooShort = "too_short"
        case permissionDenied = "permission_denied"
        case recorderFailed = "recorder_failed"
        case audioInvalid = "audio_invalid"
        case incognitoBlocked = "incognito_blocked"
        case credentialsUnavailable = "credentials_unavailable"
    }

    enum RPCFailureDomain: String, Sendable { case gateway, decoder, cancellation, app }

    struct RPCFailure: Sendable {
        let domain: RPCFailureDomain
        let code: String

        init(_ error: any Error) {
            switch error {
            case let gateway as GatewayError:
                domain = .gateway
                code = gateway.rawValue
            case is DecodingError:
                domain = .decoder
                code = "invalid_response"
            case is CancellationError:
                domain = .cancellation
                code = "cancelled"
            default:
                domain = .app
                code = "unexpected"
            }
        }
    }

    struct VoiceDiagnostic: Sendable {
        let phase: VoicePhase
        let durationMilliseconds: Int64?
        let audioBytes: Int?
        let mode: VoiceTranscriptionMode?
        let vocabCount: Int?
        let httpStatus: Int?
        let latencyMilliseconds: Int64?
        let error: VoiceErrorCategory?

        init(
            phase: VoicePhase,
            durationMilliseconds: Int64? = nil,
            audioBytes: Int? = nil,
            mode: VoiceTranscriptionMode? = nil,
            vocabCount: Int? = nil,
            httpStatus: Int? = nil,
            latencyMilliseconds: Int64? = nil,
            error: VoiceErrorCategory? = nil
        ) {
            self.phase = phase
            self.durationMilliseconds = durationMilliseconds
            self.audioBytes = audioBytes
            self.mode = mode
            self.vocabCount = vocabCount
            self.httpStatus = httpStatus
            self.latencyMilliseconds = latencyMilliseconds
            self.error = error
        }
    }

    case lifecycle(Lifecycle)
    case handshake(Handshake)
    case connection(ConnectionState)
    case rpc(GatewayMethod, milliseconds: Int64, failure: RPCFailure?)
    case chat(ChatEvent.State, sequence: Int, bytes: Int)
    case media(ChatAttachment.Origin, MediaOutcome, width: Int, height: Int, bytes: Int)
    case voice(VoiceDiagnostic)
    case host(String)
    case session(String)

    func line(salt: SymmetricKey?) -> String {
        switch self {
        case .lifecycle(let event): "app state=\(event.rawValue)"
        case .handshake(let step): "handshake phase=\(step.rawValue)"
        case .connection(let state): "connection state=\(state.diagnosticCode)"
        case .rpc(let method, let elapsed, let failure):
            Self.rpcLine(method, elapsed: elapsed, failure: failure)
        case .chat(let state, let sequence, let bytes):
            "chat state=\(state.rawValue) seq=\(sequence) bytes=\(bytes)"
        case .media(let origin, let outcome, let width, let height, let bytes):
            "media origin=\(origin.rawValue) result=\(outcome.rawValue) width=\(width) height=\(height) bytes=\(bytes)"
        case .voice(let payload):
            Self.voiceLine(payload)
        case .host(let value): "connection host_tag=\(tag(value, salt: salt))"
        case .session(let value): "chat session_tag=\(tag(value, salt: salt))"
        }
    }

    private static func rpcLine(_ method: GatewayMethod, elapsed: Int64, failure: RPCFailure?) -> String {
        let base = "rpc method=\(method.rawValue) duration_ms=\(elapsed)"
        guard let failure else { return base + " result=ok" }
        return base + " error_domain=\(failure.domain.rawValue) error_code=\(failure.code)"
    }

    private static func voiceLine(_ payload: VoiceDiagnostic) -> String {
        var parts = ["voice", "phase=\(payload.phase.rawValue)"]
        if let duration = payload.durationMilliseconds { parts.append("duration_ms=\(duration)") }
        if let bytes = payload.audioBytes { parts.append("audio_bytes=\(bytes)") }
        if let mode = payload.mode { parts.append("mode=\(mode.rawValue)") }
        if let vocabCount = payload.vocabCount { parts.append("vocab_count=\(vocabCount)") }
        if let httpStatus = payload.httpStatus { parts.append("http_status=\(httpStatus)") }
        if let latency = payload.latencyMilliseconds { parts.append("latency_ms=\(latency)") }
        if let error = payload.error { parts.append("error=\(error.rawValue)") }
        return parts.joined(separator: " ")
    }

    private func tag(_ value: String, salt: SymmetricKey?) -> String {
        guard let salt else { return "unavailable" }
        return HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: salt)
            .prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

actor DiagnosticsFileWriter: DiagnosticsSink {
    private struct Entry: Sendable {
        let date: Date
        let event: DiagnosticEvent
    }

    private struct Mailbox: Sendable {
        var entries: [Entry] = []
        var drainScheduled = false
    }

    private static let mailboxLimit = 1_000

    private nonisolated let mailbox = Mutex(Mailbox())
    private nonisolated let now: @Sendable () -> Date
    private let directory: URL
    private let fileLimit: Int
    private let retention: TimeInterval = 7 * 24 * 60 * 60
    private var prepared = false
    private var salt: SymmetricKey?

    init(
        directory: URL = URL.applicationSupportDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory),
        fileLimit: Int = 1_000_000, now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.directory = directory
        self.fileLimit = fileLimit
        self.now = now
    }

    nonisolated func record(_ event: DiagnosticEvent) {
        let entry = Entry(date: now(), event: event)
        let shouldDrain = mailbox.withLock { state in
            state.entries.append(entry)
            if state.entries.count > Self.mailboxLimit {
                state.entries.removeFirst(state.entries.count - Self.mailboxLimit)
            }
            guard !state.drainScheduled else { return false }
            state.drainScheduled = true
            return true
        }
        if shouldDrain { Task { await self.drain() } }
    }

    func flush() throws {
        try prepare()
        let entries = mailbox.withLock { state in
            defer { state.entries.removeAll(keepingCapacity: true) }
            return state.entries
        }
        for (index, entry) in entries.enumerated() {
            guard entry.date >= now().addingTimeInterval(-retention) else { continue }
            let line = Data("\(entry.date.ISO8601Format()) \(entry.event.line(salt: salt))\n".utf8)
            do {
                try append(line)
            } catch {
                mailbox.withLock { state in
                    state.entries.insert(contentsOf: entries[index...], at: 0)
                    if state.entries.count > Self.mailboxLimit {
                        state.entries.removeFirst(state.entries.count - Self.mailboxLimit)
                    }
                }
                throw error
            }
        }
    }

    private func drain() {
        while true {
            let hasEntries = mailbox.withLock { state in
                if state.entries.isEmpty {
                    state.drainScheduled = false
                    return false
                }
                return true
            }
            guard hasEntries else { return }
            do {
                try flush()
            } catch {
                mailbox.withLock { $0.drainScheduled = false }
                return
            }
        }
    }

    func snapshot() throws -> Data {
        try flush()
        try prune()
        var data = try read(previous)
        data.append(try read(current))
        return data
    }

    func clear() throws {
        mailbox.withLock { $0.entries.removeAll() }
        try remove(current)
        try remove(previous)
        try remove(directory.appending(path: "omarchik-diagnostics.txt"))
    }

    func export(header: String) throws -> URL {
        var data = Data(header.utf8)
        data.append(try snapshot())
        let url = directory.appending(path: "omarchik-diagnostics.txt")
        try data.write(to: url, options: .atomic)
        return url
    }

    private var current: URL { directory.appending(path: "diagnostics.log") }
    private var previous: URL { directory.appending(path: "diagnostics-previous.log") }

    private func prepare() throws {
        guard !prepared else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let saltURL = directory.appending(path: "install-salt")
        let bytes = try read(saltURL)
        if bytes.count == 32 {
            salt = SymmetricKey(data: bytes)
        } else {
            let key = SymmetricKey(size: .bits256)
            try key.withUnsafeBytes { try Data($0).write(to: saltURL, options: .atomic) }
            salt = key
        }
        try prune()
        prepared = true
    }

    private func append(_ line: Data) throws {
        guard line.count <= fileLimit else { return }
        let length = (try? current.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if length + line.count > fileLimit {
            try prune()
            let prunedLength = (try? current.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if prunedLength + line.count > fileLimit {
                try remove(previous)
                try FileManager.default.moveItem(at: current, to: previous)
            }
        }
        if !FileManager.default.fileExists(atPath: current.path) {
            try line.write(to: current, options: .atomic)
            return
        }
        let file = try FileHandle(forWritingTo: current)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: line)
    }

    private func prune() throws {
        let limit = now().addingTimeInterval(-retention)
        for file in [previous, current] {
            let original = try read(file)
            guard !original.isEmpty else { continue }
            let lines = original.split(separator: 0x0A).compactMap { String(bytes: $0, encoding: .utf8) }
            let retained = lines.filter { line in
                guard let separator = line.firstIndex(of: " "),
                    let date = try? Date(String(line[..<separator]), strategy: .iso8601)
                else { return false }
                return date >= limit
            }
            if retained.isEmpty {
                try remove(file)
            } else if retained.count != lines.count {
                try Data((retained.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
            }
        }
    }

    private func read(_ url: URL) throws -> Data {
        do { return try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return Data() }
    }

    private func remove(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}

enum DiagnosticsExport {
    @MainActor
    static func makeFile(from writer: DiagnosticsFileWriter) async throws -> URL {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let device = UIDevice.current
        let header = [
            "Omarchik \(version) (\(build))", "iOS \(device.systemVersion) · \(device.model)",
            "Exported \(Date.now.ISO8601Format())", "", ""
        ].joined(separator: "\n")
        return try await writer.export(header: header)
    }
}
