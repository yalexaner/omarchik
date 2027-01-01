import Foundation
import Security
import Synchronization
import Testing

@testable import Omarchik

@Suite(.serialized)
struct VoiceTransportAndTextInsertionTests {
    @Test func transportEnforcesRedirectDenialAndResponseByteCaps() async throws {
        let transport = makeTransport()
        let chunks = try makeRequest(path: "chunks")
        let response = try await transport.send(chunks, responseLimit: 4)
        #expect(response == VoiceHTTPResponse(statusCode: 200, data: Data([1, 2, 3, 4])))

        await #expect(throws: VoiceTranscriptionError.invalidResponse) {
            _ = try await transport.send(chunks, responseLimit: 3)
        }
        await #expect(throws: VoiceTranscriptionError.invalidResponse) {
            _ = try await transport.send(try makeRequest(path: "oversize"), responseLimit: 4)
        }
        await #expect(throws: VoiceTranscriptionError.invalidResponse) {
            _ = try await transport.send(try makeRequest(path: "redirect"), responseLimit: 64)
        }

        let bad = try await transport.send(try makeRequest(path: "badrequest"), responseLimit: 128)
        #expect(bad.statusCode == 400)
        #expect(String(bytes: bad.data, encoding: .utf8)?.contains("API_KEY_INVALID") == true)
        #expect(try await transport.send(chunks, responseLimit: 4) == response)
    }

    @Test func redirectDelegateNeverForwardsAPIKeyHeader() throws {
        let original = try makeRequest(path: "redirect")
        let originalURL = try #require(original.url)
        let redirectedURL = try #require(URL(string: "https://redirect.example.com/steal"))
        let response = try #require(
            HTTPURLResponse(
                url: originalURL, statusCode: 302, httpVersion: nil,
                headerFields: ["Location": redirectedURL.absoluteString]
            )
        )
        var forwarded = URLRequest(url: redirectedURL)
        forwarded.setValue("REDACTED_TEST_TOKEN", forHTTPHeaderField: "x-goog-api-key")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: original)
        VoiceURLSessionDelegate().urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: forwarded
        ) { result in
            #expect(result == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func transportCancellationStopsInFlightRequestAndStaysReusable() async throws {
        VoiceTestURLProtocol.holdStarted.withLock { $0 = false }
        let transport = makeTransport()
        let hold = try makeRequest(path: "hold")
        let inFlight = Task { try await transport.send(hold, responseLimit: 64) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !VoiceTestURLProtocol.holdStarted.withLock({ $0 }) {
            if ContinuousClock.now >= deadline {
                inFlight.cancel()
                throw VoiceTranscriptionError.timeout
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        inFlight.cancel()
        await #expect(throws: CancellationError.self) { _ = try await inFlight.value }

        let chunks = try makeRequest(path: "chunks")
        let cancelledBeforeStart = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await transport.send(chunks, responseLimit: 64)
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelledBeforeStart.value }

        #expect(try await transport.send(chunks, responseLimit: 4).data == Data([1, 2, 3, 4]))
    }

    @Test func keychainInstallSentinelPurgesFreshInstallPreservesUpgradeAndIsolatesServices() throws {
        let token = UUID().uuidString
        let suiteName = "omarchik.voice.keychain.test.\(token)"
        let voiceService = "dev.yachmenev.omarchik.test.voice.\(token)"
        let gatewayService = "dev.yachmenev.omarchik.test.gateway.\(token)"
        let voiceInstallKey = "voice.install.test.\(token)"
        let gatewayInstallKey = "gateway.install.test.\(token)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let backend = InMemoryKeychainBackend()
        let voice = KeychainCredentials(
            service: voiceService, installKey: voiceInstallKey, suiteName: suiteName, backend: backend
        )
        let gateway = KeychainCredentials(
            service: gatewayService, installKey: gatewayInstallKey, suiteName: suiteName, backend: backend
        )
        let gatewayAccount = "token:wss://example.tail0000.ts.net"
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try gateway.prepareInstall()
        try gateway.save(Data("REDACTED_GATEWAY_TOKEN".utf8), account: gatewayAccount)
        try voice.save(Data("STALE_OLD_INSTALL_KEY".utf8), account: VoicePreferences.apiKeyAccount)
        #expect(!defaults.bool(forKey: voiceInstallKey))

        backend.setDeleteFailure(errSecAuthFailed)
        #expect(throws: GatewayError.credentialsUnavailable) { try voice.prepareInstall() }
        #expect(!defaults.bool(forKey: voiceInstallKey))
        backend.setDeleteFailure(nil)

        try voice.prepareInstall()
        #expect(defaults.bool(forKey: voiceInstallKey))
        #expect(try voice.read(VoicePreferences.apiKeyAccount) == nil)
        #expect(try gateway.read(gatewayAccount) == Data("REDACTED_GATEWAY_TOKEN".utf8))

        try voice.save(Data("REDACTED_TEST_TOKEN".utf8), account: VoicePreferences.apiKeyAccount)
        #expect(backend.lastAccessibility == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        let relaunched = KeychainCredentials(
            service: voiceService, installKey: voiceInstallKey, suiteName: suiteName, backend: backend
        )
        try relaunched.prepareInstall()
        #expect(try relaunched.read(VoicePreferences.apiKeyAccount) == Data("REDACTED_TEST_TOKEN".utf8))

        try gateway.remove(gatewayAccount)
        #expect(try gateway.read(gatewayAccount) == nil)
        #expect(try relaunched.read(VoicePreferences.apiKeyAccount) == Data("REDACTED_TEST_TOKEN".utf8))
    }

    @Test func textInsertionHandlesSpacingDelimitersAndSelectionReplacement() {
        let empty = VoiceTextInsertion.insert(
            "  Hello world  ", into: "", selectionUTF16: NSRange(location: 0, length: 0))
        #expect(
            empty == VoiceTextInsertionResult(text: "Hello world", selectionUTF16: NSRange(location: 11, length: 0)))

        let append = VoiceTextInsertion.insert("world", into: "Hello", selectionUTF16: NSRange(location: 5, length: 0))
        #expect(
            append == VoiceTextInsertionResult(text: "Hello world", selectionUTF16: NSRange(location: 11, length: 0)))

        #expect(
            VoiceTextInsertion.insert("world", into: "Hello ", selectionUTF16: NSRange(location: 6, length: 0)).text
                == "Hello world"
        )
        #expect(
            VoiceTextInsertion.insert("world", into: "Hello\n", selectionUTF16: NSRange(location: 6, length: 0)).text
                == "Hello\nworld"
        )

        let mid = VoiceTextInsertion.insert("big", into: "Hello world", selectionUTF16: NSRange(location: 6, length: 0))
        #expect(
            mid == VoiceTextInsertionResult(text: "Hello big world", selectionUTF16: NSRange(location: 9, length: 0)))

        let parens = VoiceTextInsertion.insert("note", into: "()", selectionUTF16: NSRange(location: 1, length: 0))
        #expect(parens == VoiceTextInsertionResult(text: "(note)", selectionUTF16: NSRange(location: 5, length: 0)))

        let guillemets = VoiceTextInsertion.insert(
            "привет", into: "«»", selectionUTF16: NSRange(location: 1, length: 0))
        #expect(
            guillemets == VoiceTextInsertionResult(text: "«привет»", selectionUTF16: NSRange(location: 7, length: 0)))

        let period = VoiceTextInsertion.insert("world", into: "Hello.", selectionUTF16: NSRange(location: 5, length: 0))
        #expect(
            period == VoiceTextInsertionResult(text: "Hello world.", selectionUTF16: NSRange(location: 11, length: 0)))

        let comma = VoiceTextInsertion.insert(", world", into: "Hello", selectionUTF16: NSRange(location: 5, length: 0))
        #expect(comma.text == "Hello, world")

        let replace = VoiceTextInsertion.insert(
            "there", into: "Hello world", selectionUTF16: NSRange(location: 6, length: 5)
        )
        #expect(
            replace == VoiceTextInsertionResult(text: "Hello there", selectionUTF16: NSRange(location: 11, length: 0)))
    }

    @Test func textInsertionClampsUTF16AndComposedCharacterBoundaries() {
        let emojiText = "Hi 👋 world"
        let midEmoji = VoiceTextInsertion.insert(
            "friend", into: emojiText, selectionUTF16: NSRange(location: 4, length: 0))
        #expect(midEmoji.text == "Hi 👋 friend world")
        #expect(midEmoji.selectionUTF16 == NSRange(location: 12, length: 0))

        let family = "Go 👨‍👩‍👧‍👦 now"
        let splitSelection = VoiceTextInsertion.insert(
            "team", into: family, selectionUTF16: NSRange(location: 5, length: 4)
        )
        #expect(splitSelection.text == "Go team now")

        let notFound = VoiceTextInsertion.insert(
            "tail", into: "Head", selectionUTF16: NSRange(location: NSNotFound, length: 0)
        )
        #expect(notFound.text == "Head tail")

        let overflowLength = VoiceTextInsertion.insert(
            "world", into: "Hello there", selectionUTF16: NSRange(location: 1, length: Int.max)
        )
        #expect(
            overflowLength == VoiceTextInsertionResult(text: "H world", selectionUTF16: NSRange(location: 7, length: 0))
        )

        let blank = VoiceTextInsertion.insert("   ", into: "Keep", selectionUTF16: NSRange(location: 2, length: 0))
        #expect(blank == VoiceTextInsertionResult(text: "Keep", selectionUTF16: NSRange(location: 2, length: 0)))
    }

    @Test(arguments: ["\"", "'"])
    func textInsertionDistinguishesOpeningAndClosingStraightQuotes(quote: String) {
        let insert = { (text: String, into: String, offset: Int) in
            VoiceTextInsertion.insert(text, into: into, selectionUTF16: NSRange(location: offset, length: 0))
        }
        let quotedHello = "\(quote)Hello\(quote)"
        let quotedWorld = "\(quote)world\(quote)"

        #expect(
            insert("world", quotedHello, 7)
                == VoiceTextInsertionResult(
                    text: "\(quotedHello) world", selectionUTF16: NSRange(location: 13, length: 0)
                )
        )
        #expect(
            insert(quotedHello, "world", 0)
                == VoiceTextInsertionResult(
                    text: "\(quotedHello) world", selectionUTF16: NSRange(location: 7, length: 0)
                )
        )
        #expect(
            insert("\(quote)big\(quote)", "Hello world", 6)
                == VoiceTextInsertionResult(
                    text: "Hello \(quote)big\(quote) world", selectionUTF16: NSRange(location: 11, length: 0)
                )
        )
        #expect(
            insert("hello", quote, 1)
                == VoiceTextInsertionResult(text: "\(quote)hello", selectionUTF16: NSRange(location: 6, length: 0))
        )
        #expect(insert("hello", "Say \(quote)", 5).text == "Say \(quote)hello")
        #expect(insert("hello", "(\(quote)", 2).text == "(\(quote)hello")
        #expect(
            insert(quote, "hello", 0)
                == VoiceTextInsertionResult(text: "\(quote)hello", selectionUTF16: NSRange(location: 1, length: 0))
        )
        #expect(
            insert("Hello", "\(quote)\(quote)", 1)
                == VoiceTextInsertionResult(text: quotedHello, selectionUTF16: NSRange(location: 6, length: 0))
        )
        #expect(insert("Hello", "Say \(quote)\(quote) now", 5).text == "Say \(quotedHello) now")
        #expect(insert("world", "\(quote)\(quote)", 2).text == "\(quote)\(quote) world")
        #expect(insert("Hello", quotedWorld, 0).text == "Hello \(quotedWorld)")
        #expect(insert(quotedHello, quotedWorld, 0).text == "\(quotedHello) \(quotedWorld)")
        #expect(insert(quotedWorld, quotedHello, 7).text == "\(quotedHello) \(quotedWorld)")
        #expect(insert("world", "\(quotedHello).", 6).text == "\(quote)Hello world\(quote).")
        #expect(insert(", world", quotedHello, 7).text == "\(quotedHello), world")
    }

    @Test func textInsertionPreservesContractionsPossessivesAndUnits() {
        let insert = { (text: String, into: String, offset: Int) in
            VoiceTextInsertion.insert(text, into: into, selectionUTF16: NSRange(location: offset, length: 0))
        }
        #expect(insert("know", "don't", 5).text == "don't know")
        #expect(insert("don't", "I know", 2).text == "I don't know")
        #expect(
            insert("'don't'", "stop", 0)
                == VoiceTextInsertionResult(text: "'don't' stop", selectionUTF16: NSRange(location: 7, length: 0))
        )
        #expect(insert("toys", "dogs'", 5).text == "dogs' toys")
        #expect(insert("pipe", "5\"", 2).text == "5\" pipe")
    }

    private func makeTransport() -> VoiceURLSessionTransport {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VoiceTestURLProtocol.self]
        return VoiceURLSessionTransport(configuration: config)
    }

    private func makeRequest(path: String) throws -> URLRequest {
        URLRequest(url: try #require(URL(string: "https://example.com/\(path)")))
    }
}

private final class VoiceTestURLProtocol: URLProtocol, @unchecked Sendable {
    static let holdStarted = Mutex(false)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.lastPathComponent
        var headers = ["Content-Type": "application/json"]
        let status: Int
        switch path {
        case "redirect":
            status = 302
            headers["Location"] = "https://redirect.example.com/steal"
        case "badrequest":
            status = 400
        default:
            status = 200
        }
        if path == "oversize" { headers["Content-Length"] = "100" }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
        else { return }
        if path == "redirect", let redirectedURL = URL(string: "https://redirect.example.com/steal") {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectedURL), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if path == "hold" {
            client?.urlProtocol(self, didLoad: Data([1, 2]))
            Self.holdStarted.withLock { $0 = true }
            return
        }
        if path == "badrequest" {
            let body = Data(#"{"error":{"code":400,"details":[{"reason":"API_KEY_INVALID"}]}}"#.utf8)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didLoad: Data([1, 2]))
        client?.urlProtocol(self, didLoad: Data([3, 4]))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class InMemoryKeychainBackend: KeychainBackend, Sendable {
    private struct Storage {
        var items: [String: [String: Data]] = [:]
        var deleteFailure: OSStatus?
        var lastAccessibility: String?
    }

    private let storage = Mutex(Storage())

    var lastAccessibility: String? { storage.withLock { $0.lastAccessibility } }

    func setDeleteFailure(_ status: OSStatus?) {
        storage.withLock { $0.deleteFailure = status }
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, Data?) {
        guard let service = query[kSecAttrService as String] as? String,
            let account = query[kSecAttrAccount as String] as? String
        else { return (errSecParam, nil) }
        return storage.withLock { current in
            guard let data = current.items[service]?[account] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func update(_ query: [String: Any], values: [String: Any]) -> OSStatus {
        guard let service = query[kSecAttrService as String] as? String,
            let account = query[kSecAttrAccount as String] as? String,
            let data = values[kSecValueData as String] as? Data
        else { return errSecParam }
        return storage.withLock { current in
            guard current.items[service]?[account] != nil else { return errSecItemNotFound }
            current.items[service]?[account] = data
            return errSecSuccess
        }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        guard let service = attributes[kSecAttrService as String] as? String,
            let account = attributes[kSecAttrAccount as String] as? String,
            let data = attributes[kSecValueData as String] as? Data
        else { return errSecParam }
        return storage.withLock { current in
            if current.items[service]?[account] != nil { return errSecDuplicateItem }
            current.items[service, default: [:]][account] = data
            current.lastAccessibility = attributes[kSecAttrAccessible as String] as? String
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        guard let service = query[kSecAttrService as String] as? String else { return errSecParam }
        return storage.withLock { current in
            if let failure = current.deleteFailure { return failure }
            if let account = query[kSecAttrAccount as String] as? String {
                let removed = current.items[service]?.removeValue(forKey: account)
                return removed == nil ? errSecItemNotFound : errSecSuccess
            }
            let removed = current.items.removeValue(forKey: service)
            return removed == nil ? errSecItemNotFound : errSecSuccess
        }
    }
}
