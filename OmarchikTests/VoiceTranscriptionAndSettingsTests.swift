import Foundation
import Synchronization
import Testing

@testable import Omarchik

@Suite(.serialized)
struct VoiceTranscriptionAndSettingsTests {
    @Test func encodesInteractionsWireRequestAndLeavesAudioFileIntact() async throws {
        let audioBytes = Data([0xFF, 0xEF, 0xBF, 0x01, 0x02, 0x03])
        let fileURL = try makeTempAudioFile(audioBytes)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let responseJSON = """
            {"status":"completed","steps":[{"type":"model_output",\
            "content":[{"type":"text","text":"Привет world"}]}]}
            """
        let transport = RecordingVoiceTransport { _ in
            VoiceHTTPResponse(statusCode: 200, data: Data(responseJSON.utf8))
        }
        let client = GeminiTranscribeClient(transport: transport, diagnostics: SilentDiagnostics())
        let transcript = try await client.transcribe(
            audioFileURL: fileURL, durationMilliseconds: 4_200, apiKey: "  REDACTED_TEST_TOKEN  ",
            options: VoiceTranscriptionOptions(mode: .smart, customVocabulary: ["Omarchik", "OpenClaw"])
        )

        #expect(transcript == "Привет world")
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let request = try #require(transport.lastRequest)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
        #expect(request.url?.query == nil)
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "REDACTED_TEST_TOKEN")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let body = try #require(request.httpBody)
        let bodyString = try #require(String(bytes: body, encoding: .utf8))
        #expect(bodyString.contains(audioBytes.base64EncodedString()))
        #expect(!bodyString.contains(#"\/"#))
        try assertSmartWirePayload(body, expectedBase64: audioBytes.base64EncodedString())
    }

    @Test func verbatimModeOmitsEmptyCustomVocabulary() async throws {
        let fileURL = try makeTempAudioFile(Data([0x10, 0x20, 0x30]))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let responseJSON = """
            {"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"Literal"}]}]}
            """
        let transport = RecordingVoiceTransport { _ in
            VoiceHTTPResponse(statusCode: 200, data: Data(responseJSON.utf8))
        }
        let client = GeminiTranscribeClient(transport: transport)
        let result = try await client.transcribe(
            audioFileURL: fileURL, durationMilliseconds: 1_500, apiKey: "REDACTED_TEST_TOKEN",
            options: VoiceTranscriptionOptions(mode: .verbatim, customVocabulary: [])
        )
        #expect(result == "Literal")
        let body = try #require(transport.lastRequest?.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let generation = try #require(json["generation_config"] as? [String: Any])
        let config = try #require(generation["transcription_config"] as? [String: Any])
        #expect(config["mode"] as? String == "verbatim")
        #expect(config["custom_vocabulary"] == nil)
    }

    @Test func extractsOrderedModelOutputTextAcrossMultipleSteps() throws {
        let ordered = VoiceHTTPResponse(
            statusCode: 200,
            data: Data(
                """
                {
                  "status": "completed",
                  "steps": [
                    {"type": "user_input", "content": [{"type": "text", "text": "Ignore user"}]},
                    {"type": "thought", "content": [{"type": "text", "text": "Ignore thought"}]},
                    {"type": "model_output", "content": [
                      {"type": "audio", "text": "Ignore non-text"},
                      {"type": "text", "text": "First "},
                      {"type": "text", "text": "sentence."}
                    ]},
                    {"type": "model_output", "content": [{"type": "text", "text": "Second line."}]}
                  ]
                }
                """.utf8
            )
        )
        #expect(try GeminiTranscribeClient.parseResponse(ordered) == "First sentence.\nSecond line.")
    }

    @Test func rejectsIncompleteBlankFailedCancelledAndMalformedResponses() {
        let incompleteJSON = """
            {"status":"incomplete","steps":[{"type":"model_output","content":[{"type":"text","text":"Partial"}]}]}
            """
        #expect(throws: VoiceTranscriptionError.incomplete) {
            _ = try GeminiTranscribeClient.parseResponse(
                VoiceHTTPResponse(statusCode: 200, data: Data(incompleteJSON.utf8))
            )
        }
        #expect(throws: VoiceTranscriptionError.incomplete) {
            _ = try GeminiTranscribeClient.parseResponse(
                VoiceHTTPResponse(statusCode: 200, data: Data(#"{"status":"requires_continuation","steps":[]}"#.utf8))
            )
        }
        let blankJSON =
            #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"  \n "}]}]}"#
        #expect(throws: VoiceTranscriptionError.emptyTranscript) {
            _ = try GeminiTranscribeClient.parseResponse(VoiceHTTPResponse(statusCode: 200, data: Data(blankJSON.utf8)))
        }
        #expect(throws: VoiceTranscriptionError.serverError(statusCode: 200)) {
            _ = try GeminiTranscribeClient.parseResponse(
                VoiceHTTPResponse(statusCode: 200, data: Data(#"{"status":"failed","steps":[]}"#.utf8))
            )
        }
        #expect(throws: VoiceTranscriptionError.cancelled) {
            _ = try GeminiTranscribeClient.parseResponse(
                VoiceHTTPResponse(statusCode: 200, data: Data(#"{"status":"cancelled","steps":[]}"#.utf8))
            )
        }
        #expect(throws: VoiceTranscriptionError.invalidResponse) {
            _ = try GeminiTranscribeClient.parseResponse(VoiceHTTPResponse(statusCode: 200, data: Data("bad".utf8)))
        }
    }

    @Test func classifiesHTTPAuthBadRequestAndMalformedErrorsSafely() {
        #expect(GeminiTranscribeClient.classifyHTTPError(statusCode: 401, data: Data()) == .unauthorized)
        #expect(GeminiTranscribeClient.classifyHTTPError(statusCode: 403, data: Data()) == .unauthorized)
        #expect(VoiceTranscriptionError.unauthorized.shouldOfferSettingsShortcut)

        let structuredInvalidKey = Data(
            """
            {"error":{"code":400,"status":"INVALID_ARGUMENT","message":"SecretServerMessageCanary",
             "details":[{"reason":"API_KEY_INVALID"}]}}
            """.utf8
        )
        let mappedKey = GeminiTranscribeClient.classifyHTTPError(statusCode: 400, data: structuredInvalidKey)
        #expect(mappedKey == .unauthorized)
        #expect(mappedKey.shouldOfferSettingsShortcut)
        #expect(!mappedKey.localizedDescription.contains("SecretServerMessageCanary"))

        let stringCodeKey = Data(#"{"error":{"code":"API_KEY_EXPIRED","message":"SecretServerMessageCanary"}}"#.utf8)
        #expect(GeminiTranscribeClient.classifyHTTPError(statusCode: 400, data: stringCodeKey) == .unauthorized)

        let ambiguous400 = Data(#"{"error":{"code":400,"message":"SecretServerMessageCanary"}}"#.utf8)
        let mappedAmbiguous = GeminiTranscribeClient.classifyHTTPError(statusCode: 400, data: ambiguous400)
        #expect(mappedAmbiguous == .clientError(statusCode: 400))
        #expect(mappedAmbiguous.shouldOfferSettingsShortcut)
        #expect(!mappedAmbiguous.localizedDescription.contains("SecretServerMessageCanary"))

        let notFound = GeminiTranscribeClient.classifyHTTPError(statusCode: 404, data: Data())
        #expect(notFound == .clientError(statusCode: 404))
        #expect(!notFound.shouldOfferSettingsShortcut)
        #expect(GeminiTranscribeClient.classifyHTTPError(statusCode: 408, data: Data()) == .timeout)
        #expect(GeminiTranscribeClient.classifyHTTPError(statusCode: 413, data: Data()) == .tooLarge)
        #expect(GeminiTranscribeClient.classifyHTTPError(statusCode: 429, data: Data()) == .rateLimited)
        #expect(
            GeminiTranscribeClient.classifyHTTPError(statusCode: 503, data: Data()) == .serverError(statusCode: 503))
    }

    @Test func rejectsOversizeAudioOrBodyAndMissingKeyWithoutSending() async throws {
        let fileURL = try makeTempAudioFile(Data(repeating: 0xAA, count: 64))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let transport = RecordingVoiceTransport { _ in VoiceHTTPResponse(statusCode: 200, data: Data()) }
        let tightAudio = GeminiTranscribeClient(transport: transport, maxAudioFileBytes: 32)
        await #expect(throws: VoiceTranscriptionError.tooLarge) {
            _ = try await tightAudio.transcribe(
                audioFileURL: fileURL, durationMilliseconds: 1_000, apiKey: "REDACTED_TEST_TOKEN",
                options: VoiceTranscriptionOptions()
            )
        }
        #expect(transport.callCount == 0)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let tightBody = GeminiTranscribeClient(transport: transport, maxAudioFileBytes: 128, maxRequestBodyBytes: 64)
        await #expect(throws: VoiceTranscriptionError.tooLarge) {
            _ = try await tightBody.transcribe(
                audioFileURL: fileURL, durationMilliseconds: 1_000, apiKey: "REDACTED_TEST_TOKEN",
                options: VoiceTranscriptionOptions()
            )
        }
        await #expect(throws: VoiceTranscriptionError.missingAPIKey) {
            _ = try await tightAudio.transcribe(
                audioFileURL: fileURL, durationMilliseconds: 1_000, apiKey: "   ",
                options: VoiceTranscriptionOptions()
            )
        }
        #expect(transport.callCount == 0)
    }

    @Test @MainActor func preferencesStoreEnforcesPrepareInstallAndPersistsControls() throws {
        let suiteName = "omarchik.voice.prefs.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let guarded = GuardedCredentials(failPrepare: true)
        let store = VoicePreferencesStore(credentials: guarded, defaults: defaults)
        #expect(!store.hasAPIKey && store.credentialError != nil)
        #expect(throws: GatewayError.credentialsUnavailable) { _ = try store.apiKey() }
        #expect(throws: GatewayError.credentialsUnavailable) { try store.saveAPIKey("REDACTED_TEST_TOKEN") }
        #expect(throws: GatewayError.credentialsUnavailable) { try store.clearAPIKey() }
        #expect(guarded.readCount == 0 && guarded.saveCount == 0 && guarded.removeCount == 0)

        guarded.setFailPrepare(false)
        #expect(throws: VoicePreferencesError.emptyAPIKey) { try store.saveAPIKey("   \n  ") }
        try store.saveAPIKey("  REDACTED_TEST_TOKEN  ")
        #expect(store.hasAPIKey && store.credentialError == nil)
        #expect(try store.apiKey() == "REDACTED_TEST_TOKEN")

        #expect(store.smartCleanup && store.transcriptionOptions.mode == .smart)
        store.smartCleanup = false
        store.customVocabulary = "Omarchik, OpenClaw\nOmarchik"
        #expect(
            store.transcriptionOptions
                == VoiceTranscriptionOptions(mode: .verbatim, customVocabulary: ["Omarchik", "OpenClaw"])
        )

        let reloaded = VoicePreferencesStore(credentials: guarded, defaults: defaults)
        #expect(reloaded.hasAPIKey && !reloaded.smartCleanup)
        #expect(reloaded.customVocabulary == "Omarchik, OpenClaw\nOmarchik")
        try reloaded.clearAPIKey()
        #expect(!reloaded.hasAPIKey)
        #expect(try reloaded.apiKey() == nil)
    }

    @Test func vocabularyParserDeduplicatesAndEnforcesTermAndUTF8ByteBounds() {
        let parsed = VoicePreferences.parseVocabulary("  Omarchik , OpenClaw\n\n  Omarchik \r\n SwiftUI ,  ")
        #expect(parsed == ["Omarchik", "OpenClaw", "SwiftUI"])

        let manyTerms = (0..<1_250).map { "term-\($0)" }.joined(separator: ",")
        let cappedCount = VoicePreferences.parseVocabulary(manyTerms)
        #expect(cappedCount.count == VoicePreferences.maxVocabularyTerms)
        #expect(cappedCount.first == "term-0" && cappedCount.last == "term-999")

        let cyrillicChunk = String(repeating: "я", count: 500)
        let rawBytes = (0..<50).map { "\(cyrillicChunk)-\($0)" }.joined(separator: "\n")
        let cappedBytes = VoicePreferences.parseVocabulary(rawBytes)
        #expect(cappedBytes.reduce(0) { $0 + $1.utf8.count } <= VoicePreferences.maxVocabularyUTF8Bytes)
        #expect(cappedBytes.count == 32)
    }

    @Test @MainActor func customVocabularyBoundsOversizedAndReloadedDefaults() throws {
        let suiteName = "omarchik.voice.vocab.bounds.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = VoicePreferencesStore(credentials: TestCredentials(), defaults: defaults, eagerLoad: false)
        let key = VoicePreferences.customVocabularyDefaultsKey

        store.customVocabulary = String(repeating: ",", count: 100_000)
        #expect(store.customVocabulary.utf8.count <= VoicePreferences.maxRawVocabularyUTF8Bytes)
        #expect(defaults.string(forKey: key) == store.customVocabulary)
        #expect(store.transcriptionOptions.customVocabulary.isEmpty)

        store.customVocabulary = (0..<1_250).map { "term-\($0)" }.joined(separator: ",")
        #expect(!store.customVocabulary.contains("term-1000"))
        #expect(store.transcriptionOptions.customVocabulary.count == VoicePreferences.maxVocabularyTerms)
        #expect(store.transcriptionOptions.customVocabulary.last == "term-999")

        let emoji = "👨‍👩‍👧‍👦"
        store.customVocabulary = String(repeating: emoji, count: 2_000)
        #expect(store.customVocabulary.utf8.count <= VoicePreferences.maxRawVocabularyUTF8Bytes)
        #expect(store.customVocabulary.allSatisfy { $0 == Character(emoji) })
        let chunk = String(repeating: "я", count: 500)
        let rawCyrillic = (0..<50).map { "\(chunk)-\($0)" }.joined(separator: "\n")
        store.customVocabulary = rawCyrillic
        #expect(store.customVocabulary.utf8.count <= VoicePreferences.maxRawVocabularyUTF8Bytes)
        #expect(
            store.transcriptionOptions.customVocabulary.count == 32
                && store.transcriptionOptions.customVocabulary.last == "\(chunk)-31")
        defaults.set(rawCyrillic + "," + String(repeating: "x", count: 50_000), forKey: key)
        let reloaded = VoicePreferencesStore(credentials: TestCredentials(), defaults: defaults, eagerLoad: false)
        #expect(reloaded.customVocabulary.utf8.count <= VoicePreferences.maxRawVocabularyUTF8Bytes)
        #expect(
            reloaded.transcriptionOptions.customVocabulary.count == 32
                && defaults.string(forKey: key) == reloaded.customVocabulary)
    }

    @Test func diagnosticsRecordsMetadataOnlyAndRedactsSecrets() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "voice-diag-\(UUID().uuidString)")
        let fileURL = try makeTempAudioFile(Data([0x01, 0x02, 0x03, 0x04]))
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let writer = DiagnosticsFileWriter(directory: directory)
        let successJSON = """
            {"status":"completed","steps":[{"type":"model_output",\
            "content":[{"type":"text","text":"SecretTranscriptCanary"}]}]}
            """
        let successClient = GeminiTranscribeClient(
            transport: RecordingVoiceTransport { _ in VoiceHTTPResponse(statusCode: 200, data: Data(successJSON.utf8))
            },
            diagnostics: writer
        )
        let transcript = try await successClient.transcribe(
            audioFileURL: fileURL, durationMilliseconds: 3_100, apiKey: "REDACTED_TEST_TOKEN",
            options: VoiceTranscriptionOptions(mode: .smart, customVocabulary: ["SecretVocabCanary"])
        )
        #expect(transcript == "SecretTranscriptCanary")

        let failJSON = """
            {"error":{"code":400,"message":"SecretServerMessageCanary","details":[{"reason":"API_KEY_INVALID"}]}}
            """
        let failClient = GeminiTranscribeClient(
            transport: RecordingVoiceTransport { _ in VoiceHTTPResponse(statusCode: 400, data: Data(failJSON.utf8)) },
            diagnostics: writer
        )
        await #expect(throws: VoiceTranscriptionError.unauthorized) {
            _ = try await failClient.transcribe(
                audioFileURL: fileURL, durationMilliseconds: 3_100, apiKey: "REDACTED_TEST_TOKEN",
                options: VoiceTranscriptionOptions(mode: .verbatim, customVocabulary: ["SecretVocabCanary"])
            )
        }

        let exported = try String(contentsOf: try await writer.export(header: "Voice Diagnostics\n"), encoding: .utf8)
        #expect(
            exported.contains("voice phase=transcribe_start duration_ms=3100 audio_bytes=4 mode=smart vocab_count=1"))
        #expect(exported.contains("voice phase=transcribe_complete duration_ms=3100 audio_bytes=4 mode=smart"))
        #expect(exported.contains("http_status=200 latency_ms="))
        #expect(exported.contains("voice phase=transcribe_fail duration_ms=3100 audio_bytes=4 mode=verbatim"))
        #expect(exported.contains("http_status=400 latency_ms=") && exported.contains("error=unauthorized"))
        #expect(!exported.contains("REDACTED_TEST_TOKEN") && !exported.contains("SecretTranscriptCanary"))
        #expect(!exported.contains("SecretVocabCanary") && !exported.contains("SecretServerMessageCanary"))
    }

    private func assertSmartWirePayload(_ body: Data, expectedBase64: String) throws {
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "gemini-transcribe-1")
        #expect(json["store"] as? Bool == false)
        #expect(json["background"] as? Bool == false)
        let input = try #require(json["input"] as? [[String: Any]])
        #expect(input.count == 1 && input[0]["type"] as? String == "audio")
        #expect(input[0]["mime_type"] as? String == "audio/m4a")
        #expect(input[0]["data"] as? String == expectedBase64)
        let generation = try #require(json["generation_config"] as? [String: Any])
        let config = try #require(generation["transcription_config"] as? [String: Any])
        #expect(config["mode"] as? String == "smart")
        #expect(config["custom_vocabulary"] as? [String] == ["Omarchik", "OpenClaw"])
    }

    private func makeTempAudioFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "voice-test-\(UUID().uuidString).m4a")
        try data.write(to: url, options: .atomic)
        return url
    }
}

private final class RecordingVoiceTransport: VoiceHTTPTransport, Sendable {
    private let handler: @Sendable (URLRequest) async throws -> VoiceHTTPResponse
    private let recorded = Mutex<[URLRequest]>([])
    init(handler: @escaping @Sendable (URLRequest) async throws -> VoiceHTTPResponse) { self.handler = handler }
    var lastRequest: URLRequest? { recorded.withLock { $0.last } }
    var callCount: Int { recorded.withLock { $0.count } }
    func send(_ request: URLRequest, responseLimit: Int) async throws -> VoiceHTTPResponse {
        recorded.withLock { $0.append(request) }
        return try await handler(request)
    }
}

private final class GuardedCredentials: CredentialStore, Sendable {
    private struct State {
        var failPrepare: Bool
        var items: [String: Data] = [:]
        var readCount = 0
        var saveCount = 0
        var removeCount = 0
    }
    private let state: Mutex<State>
    init(failPrepare: Bool) { state = Mutex(State(failPrepare: failPrepare)) }
    var readCount: Int { state.withLock { $0.readCount } }
    var saveCount: Int { state.withLock { $0.saveCount } }
    var removeCount: Int { state.withLock { $0.removeCount } }
    func setFailPrepare(_ value: Bool) { state.withLock { $0.failPrepare = value } }

    func prepareInstall() throws {
        if state.withLock({ $0.failPrepare }) { throw GatewayError.credentialsUnavailable }
    }
    func read(_ account: String) throws -> Data? {
        state.withLock {
            $0.readCount += 1
            return $0.items[account]
        }
    }
    func save(_ data: Data, account: String) throws {
        state.withLock {
            $0.saveCount += 1
            $0.items[account] = data
        }
    }
    func remove(_ account: String) throws {
        state.withLock {
            $0.removeCount += 1
            $0.items[account] = nil
        }
    }
}
