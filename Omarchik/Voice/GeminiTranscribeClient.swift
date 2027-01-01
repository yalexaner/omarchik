import Foundation

enum VoiceTranscriptionError: Error, Equatable, Sendable, LocalizedError {
    case missingAPIKey
    case unauthorized
    case rateLimited
    case network
    case timeout
    case serverError(statusCode: Int)
    case clientError(statusCode: Int)
    case invalidResponse
    case incomplete
    case emptyTranscript
    case tooLarge
    case cancelled

    var shouldOfferSettingsShortcut: Bool {
        switch self {
        case .missingAPIKey, .unauthorized: true
        case .clientError(let statusCode): statusCode == 400
        default: false
        }
    }

    var diagnosticCategory: DiagnosticEvent.VoiceErrorCategory {
        switch self {
        case .missingAPIKey: .missingKey
        case .unauthorized: .unauthorized
        case .rateLimited: .rateLimited
        case .network: .network
        case .timeout: .timeout
        case .serverError: .serverError
        case .clientError: .clientError
        case .invalidResponse: .invalidResponse
        case .incomplete: .incomplete
        case .emptyTranscript: .emptyTranscript
        case .tooLarge: .tooLarge
        case .cancelled: .cancelled
        }
    }

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: "Add your Gemini API key in Settings to use voice dictation."
        case .unauthorized: "Gemini API key was rejected. Check your key in Settings."
        case .rateLimited: "Gemini transcription is rate limited. Try again shortly."
        case .network: "Could not reach Gemini. Check your connection and retry."
        case .timeout: "Transcription timed out. Tap Retry to try again."
        case .serverError(let code): "Gemini service error (\(code)). Tap Retry to try again."
        case .clientError(let code): "Transcription request was rejected (\(code))."
        case .invalidResponse: "Received an unexpected response from Gemini."
        case .incomplete: "Transcription did not finish. Tap Retry to try again."
        case .emptyTranscript: "No speech detected."
        case .tooLarge: "Recording is too large to transcribe."
        case .cancelled: "Transcription was cancelled."
        }
    }
}

protocol VoiceTranscriptionClient: Sendable {
    func transcribe(
        audioFileURL: URL, durationMilliseconds: Int64, apiKey: String, options: VoiceTranscriptionOptions
    ) async throws -> String
}

actor GeminiTranscribeClient: VoiceTranscriptionClient {
    static let modelName = "gemini-transcribe-1"
    static let audioMIMEType = "audio/m4a"
    static let maxAudioFileBytes = 20 * 1_024 * 1_024
    static let maxRequestBodyBytes = 32 * 1_024 * 1_024
    static let maxResponseBytes = 2 * 1_024 * 1_024

    static var defaultEndpoint: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "generativelanguage.googleapis.com"
        components.path = "/v1beta/interactions"
        return components.url ?? URL(fileURLWithPath: "/")
    }

    private let transport: any VoiceHTTPTransport
    private let diagnostics: any DiagnosticsSink
    private let endpoint: URL
    private let maxAudioFileBytes: Int
    private let maxRequestBodyBytes: Int
    private let maxResponseBytes: Int

    init(
        transport: any VoiceHTTPTransport = VoiceURLSessionTransport(),
        diagnostics: any DiagnosticsSink = SilentDiagnostics(),
        endpoint: URL = GeminiTranscribeClient.defaultEndpoint,
        maxAudioFileBytes: Int = GeminiTranscribeClient.maxAudioFileBytes,
        maxRequestBodyBytes: Int = GeminiTranscribeClient.maxRequestBodyBytes,
        maxResponseBytes: Int = GeminiTranscribeClient.maxResponseBytes
    ) {
        self.transport = transport
        self.diagnostics = diagnostics
        self.endpoint = endpoint
        self.maxAudioFileBytes = maxAudioFileBytes
        self.maxRequestBodyBytes = maxRequestBodyBytes
        self.maxResponseBytes = maxResponseBytes
    }

    func transcribe(
        audioFileURL: URL, durationMilliseconds: Int64, apiKey: String, options: VoiceTranscriptionOptions
    ) async throws -> String {
        let vocabulary = VoicePreferences.boundVocabulary(options.customVocabulary)
        let context = RequestContext(
            durationMilliseconds: durationMilliseconds, mode: options.mode, vocabCount: vocabulary.count
        )
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            record(.transcribeFail, context: context, error: .missingAPIKey)
            throw VoiceTranscriptionError.missingAPIKey
        }
        try checkCancelled(context: context, audioBytes: nil, latency: nil)

        let audioData = try readAudioFile(at: audioFileURL, context: context)
        guard !audioData.isEmpty else {
            record(.transcribeFail, context: context, audioBytes: 0, error: .emptyTranscript)
            throw VoiceTranscriptionError.emptyTranscript
        }
        let body = try encodeRequestBody(audioData: audioData, vocabulary: vocabulary, context: context)
        let request = makeURLRequest(body: body, apiKey: trimmedKey)
        return try await execute(request: request, audioBytes: audioData.count, context: context)
    }

    private func execute(request: URLRequest, audioBytes: Int, context: RequestContext) async throws -> String {
        record(.transcribeStart, context: context, audioBytes: audioBytes)
        let started = ContinuousClock.now
        let response: VoiceHTTPResponse
        do {
            response = try await transport.send(request, responseLimit: maxResponseBytes)
        } catch is CancellationError {
            let latency = elapsedMilliseconds(since: started)
            record(.transcribeCancel, context: context, audioBytes: audioBytes, latency: latency, error: .cancelled)
            throw VoiceTranscriptionError.cancelled
        } catch let error as VoiceTranscriptionError {
            let latency = elapsedMilliseconds(since: started)
            let phase: DiagnosticEvent.VoicePhase = error == .cancelled ? .transcribeCancel : .transcribeFail
            record(phase, context: context, audioBytes: audioBytes, latency: latency, error: error)
            throw error
        } catch {
            let latency = elapsedMilliseconds(since: started)
            record(.transcribeFail, context: context, audioBytes: audioBytes, latency: latency, error: .network)
            throw VoiceTranscriptionError.network
        }

        let latency = elapsedMilliseconds(since: started)
        try checkCancelled(context: context, audioBytes: audioBytes, latency: latency)
        do {
            let transcript = try Self.parseResponse(response)
            record(
                .transcribeComplete, context: context, audioBytes: audioBytes,
                httpStatus: response.statusCode, latency: latency
            )
            return transcript
        } catch let error as VoiceTranscriptionError {
            let phase: DiagnosticEvent.VoicePhase = error == .cancelled ? .transcribeCancel : .transcribeFail
            record(
                phase, context: context, audioBytes: audioBytes,
                httpStatus: response.statusCode, latency: latency, error: error
            )
            throw error
        }
    }

    private func makeURLRequest(body: Data, apiKey: String) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = body
        return request
    }

    private func readAudioFile(at url: URL, context: RequestContext) throws -> Data {
        let attributes: URLResourceValues
        do {
            attributes = try url.resourceValues(forKeys: [.fileSizeKey])
        } catch {
            record(.transcribeFail, context: context, error: .invalidResponse)
            throw VoiceTranscriptionError.invalidResponse
        }
        if let fileSize = attributes.fileSize, fileSize > maxAudioFileBytes {
            record(.transcribeFail, context: context, audioBytes: fileSize, error: .tooLarge)
            throw VoiceTranscriptionError.tooLarge
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            record(.transcribeFail, context: context, audioBytes: attributes.fileSize, error: .invalidResponse)
            throw VoiceTranscriptionError.invalidResponse
        }
        guard data.count <= maxAudioFileBytes else {
            record(.transcribeFail, context: context, audioBytes: data.count, error: .tooLarge)
            throw VoiceTranscriptionError.tooLarge
        }
        return data
    }

    private func encodeRequestBody(audioData: Data, vocabulary: [String], context: RequestContext) throws -> Data {
        let payload = InteractionRequest(
            model: Self.modelName,
            store: false,
            background: false,
            input: [
                InteractionAudioInput(
                    type: "audio", mimeType: Self.audioMIMEType, data: audioData.base64EncodedString()
                )
            ],
            generationConfig: InteractionGenerationConfig(
                transcriptionConfig: InteractionTranscriptionConfig(
                    mode: context.mode.rawValue, customVocabulary: vocabulary.isEmpty ? nil : vocabulary
                )
            )
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body: Data
        do {
            body = try encoder.encode(payload)
        } catch {
            record(.transcribeFail, context: context, audioBytes: audioData.count, error: .invalidResponse)
            throw VoiceTranscriptionError.invalidResponse
        }
        guard body.count <= maxRequestBodyBytes else {
            record(.transcribeFail, context: context, audioBytes: audioData.count, error: .tooLarge)
            throw VoiceTranscriptionError.tooLarge
        }
        return body
    }

    private func checkCancelled(context: RequestContext, audioBytes: Int?, latency: Int64?) throws {
        guard Task.isCancelled else { return }
        record(.transcribeCancel, context: context, audioBytes: audioBytes, latency: latency, error: .cancelled)
        throw VoiceTranscriptionError.cancelled
    }

    private func record(
        _ phase: DiagnosticEvent.VoicePhase,
        context: RequestContext,
        audioBytes: Int? = nil,
        httpStatus: Int? = nil,
        latency: Int64? = nil,
        error: VoiceTranscriptionError? = nil
    ) {
        diagnostics.record(
            .voice(
                DiagnosticEvent.VoiceDiagnostic(
                    phase: phase,
                    durationMilliseconds: context.durationMilliseconds,
                    audioBytes: audioBytes,
                    mode: context.mode,
                    vocabCount: context.vocabCount,
                    httpStatus: httpStatus,
                    latencyMilliseconds: latency,
                    error: error?.diagnosticCategory
                )
            )
        )
    }

    private func elapsedMilliseconds(since started: ContinuousClock.Instant) -> Int64 {
        let components = started.duration(to: .now).components
        return components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
    }

    static func parseResponse(_ response: VoiceHTTPResponse) throws -> String {
        guard (200..<300).contains(response.statusCode) else {
            throw classifyHTTPError(statusCode: response.statusCode, data: response.data)
        }
        guard let decoded = try? JSONDecoder().decode(InteractionResponse.self, from: response.data),
            let status = decoded.status
        else { throw VoiceTranscriptionError.invalidResponse }

        switch status {
        case "completed":
            let stepTexts: [String] = (decoded.steps ?? []).compactMap { step in
                guard step.type == "model_output" else { return nil }
                let text = (step.content ?? []).filter { $0.type == "text" }.compactMap(\.text).joined()
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            let combined = stepTexts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combined.isEmpty else { throw VoiceTranscriptionError.emptyTranscript }
            return combined
        case "incomplete", "in_progress", "requires_action", "requires_continuation":
            throw VoiceTranscriptionError.incomplete
        case "cancelled":
            throw VoiceTranscriptionError.cancelled
        case "failed":
            throw VoiceTranscriptionError.serverError(statusCode: response.statusCode)
        default:
            throw VoiceTranscriptionError.invalidResponse
        }
    }

    static func classifyHTTPError(statusCode: Int, data: Data) -> VoiceTranscriptionError {
        switch statusCode {
        case 401, 403: .unauthorized
        case 408: .timeout
        case 413: .tooLarge
        case 429: .rateLimited
        case 400: isInvalidAPIKeyErrorBody(data) ? .unauthorized : .clientError(statusCode: 400)
        case 400..<500: .clientError(statusCode: statusCode)
        case 500..<600: .serverError(statusCode: statusCode)
        default: .invalidResponse
        }
    }

    private static func isInvalidAPIKeyErrorBody(_ data: Data) -> Bool {
        guard !data.isEmpty,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        let errorObject = (object["error"] as? [String: Any]) ?? object
        let status = (errorObject["status"] as? String)?.uppercased() ?? ""
        if status == "UNAUTHENTICATED" || status == "PERMISSION_DENIED" { return true }
        let code = (errorObject["code"] as? String)?.uppercased() ?? ""
        if code.hasPrefix("API_KEY_") || code == "UNAUTHENTICATED" || code == "PERMISSION_DENIED" { return true }
        for detail in (errorObject["details"] as? [[String: Any]]) ?? [] {
            let reason = (detail["reason"] as? String)?.uppercased() ?? ""
            if reason.hasPrefix("API_KEY_") || reason == "UNAUTHENTICATED" { return true }
        }
        let message = (errorObject["message"] as? String)?.lowercased() ?? ""
        return message.contains("api key") || message.contains("api_key") || message.contains("invalid key")
    }
}

private struct RequestContext {
    let durationMilliseconds: Int64
    let mode: VoiceTranscriptionMode
    let vocabCount: Int
}

private struct InteractionRequest: Encodable {
    let model: String
    let store: Bool
    let background: Bool
    let input: [InteractionAudioInput]
    let generationConfig: InteractionGenerationConfig

    private enum CodingKeys: String, CodingKey {
        case model, store, background, input
        case generationConfig = "generation_config"
    }
}

private struct InteractionAudioInput: Encodable {
    let type: String
    let mimeType: String
    let data: String

    private enum CodingKeys: String, CodingKey {
        case type, data
        case mimeType = "mime_type"
    }
}

private struct InteractionGenerationConfig: Encodable {
    let transcriptionConfig: InteractionTranscriptionConfig

    private enum CodingKeys: String, CodingKey {
        case transcriptionConfig = "transcription_config"
    }
}

private struct InteractionTranscriptionConfig: Encodable {
    let mode: String
    let customVocabulary: [String]?

    private enum CodingKeys: String, CodingKey {
        case mode
        case customVocabulary = "custom_vocabulary"
    }
}

private struct InteractionResponse: Decodable {
    let status: String?
    let steps: [InteractionStep]?
}

private struct InteractionStep: Decodable {
    let type: String?
    let content: [InteractionContent]?
}

private struct InteractionContent: Decodable {
    let type: String?
    let text: String?
}
