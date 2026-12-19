import HighlightSwift
import Testing

@testable import Omarchik

struct OmarchikSmokeTests {
    @Test func appMetadataMatchesGatewayProtocolV4() {
        #expect(AppMetadata.displayName == "Omarchik")
        #expect(AppMetadata.gatewayProtocolVersion == 4)
    }

    @Test func packagedHighlighterStylesSwiftCode() async throws {
        let source = "let answer = 42"
        let result = try await Highlight().request(source, mode: .language(.swift))
        #expect(result.language == "swift")
        #expect(!result.isUndefined)
        #expect(String(result.attributedText.characters) == source)
        #expect(result.attributedText.runs.count > 1)
    }
}
