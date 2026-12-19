import Foundation
import Synchronization
import Testing

@testable import Omarchik

@Suite(.serialized)
struct GatewayMediaDownloadTests {
    @Test func chunksRespectLimitAndSessionRemainsReusable() async throws {
        let downloader = makeDownloader()
        let request = try request(path: "chunks")
        #expect(try await downloader.download(request, limit: 4) == Data([1, 2, 3, 4]))
        await #expect(throws: GatewayError.frameTooLarge) {
            _ = try await downloader.download(request, limit: 3)
        }
        #expect(try await downloader.download(request, limit: 4) == Data([1, 2, 3, 4]))
    }

    @Test func rejectsDeclaredOversizeAndRedirect() async throws {
        let downloader = makeDownloader()
        let oversize = try request(path: "oversize")
        let redirect = try request(path: "redirect")
        await #expect(throws: GatewayError.invalidResponse) {
            _ = try await downloader.download(oversize, limit: 4)
        }
        await #expect(throws: GatewayError.invalidResponse) {
            _ = try await downloader.download(redirect, limit: 4)
        }
    }

    @Test func redirectDelegateNeverAcceptsRedirectedRequest() throws {
        let original = try request(path: "redirect")
        let originalURL = try #require(original.url)
        let redirectedURL = try #require(URL(string: "https://redirect.example.com/private"))
        let response = try #require(
            HTTPURLResponse(
                url: originalURL, statusCode: 302, httpVersion: nil,
                headerFields: ["Location": redirectedURL.absoluteString]
            )
        )
        var forwarded = URLRequest(url: redirectedURL)
        forwarded.setValue("Bearer REDACTED_TEST_TOKEN", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: original)
        GatewayMediaDownloadDelegate().urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: forwarded
        ) { result in
            #expect(result == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func cancellationStopsAnIncompleteDownload() async throws {
        let downloader = makeDownloader()
        let request = try request(path: "hold")
        let task = Task { try await downloader.download(request, limit: 4) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !MediaURLProtocol.holdStarted.withLock({ $0 }) {
            if ContinuousClock.now >= deadline {
                task.cancel()
                throw GatewayError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let chunks = try self.request(path: "chunks")
        #expect(try await downloader.download(chunks, limit: 4) == Data([1, 2, 3, 4]))
    }

    private func makeDownloader() -> GatewayMediaDownloader {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaURLProtocol.self]
        return GatewayMediaDownloader(configuration: config)
    }

    private func request(path: String) throws -> URLRequest {
        URLRequest(url: try #require(URL(string: "https://example.com/\(path)")))
    }
}

private final class MediaURLProtocol: URLProtocol, @unchecked Sendable {
    static let holdStarted = Mutex(false)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.lastPathComponent
        var headers = ["Content-Type": "image/png"]
        let status = path == "redirect" ? 302 : 200
        if status == 302 { headers["Location"] = "https://redirect.example.com/private" }
        if path == "oversize" { headers["Content-Length"] = "100" }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([1, 2]))
        if path == "hold" {
            Self.holdStarted.withLock { $0 = true }
            return
        }
        client?.urlProtocol(self, didLoad: Data([3, 4]))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
