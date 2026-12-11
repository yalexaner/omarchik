import Foundation

enum GatewayMedia {
    static func imageURL(
        source: String, sessionKey: String, messageID: String, endpoint: GatewayEndpoint
    ) throws -> URL {
        guard let reference = URLComponents(string: source),
            reference.scheme == "media", reference.host == "inbound",
            !reference.path.isEmpty, reference.query == nil, reference.fragment == nil,
            reference.user == nil, reference.password == nil, reference.port == nil,
            var components = URLComponents(url: endpoint.url, resolvingAgainstBaseURL: false)
        else { throw GatewayError.invalidResponse }
        components.scheme = "https"
        components.percentEncodedPath += "/__openclaw__/assistant-media"
        components.queryItems = [
            .init(name: "source", value: source), .init(name: "sessionKey", value: sessionKey),
            .init(name: "messageId", value: messageID), .init(name: "variant", value: "thumbnail"),
            .init(name: "width", value: "512")
        ]
        guard let url = components.url else { throw GatewayError.invalidResponse }
        return url
    }

    static func image(
        source: String, sessionKey: String, messageID: String, endpoint: GatewayEndpoint, deviceToken: String
    ) async throws -> Data {
        let url = try imageURL(source: source, sessionKey: sessionKey, messageID: messageID, endpoint: endpoint)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(deviceToken)", forHTTPHeaderField: "Authorization")
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request, delegate: NoGatewayRedirects())
        let limit = 8 * 1_024 * 1_024
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            http.mimeType?.hasPrefix("image/") == true, http.expectedContentLength <= limit
        else { throw GatewayError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw GatewayError.frameTooLarge }
            data.append(byte)
        }
        return data
    }
}

final class NoGatewayRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
