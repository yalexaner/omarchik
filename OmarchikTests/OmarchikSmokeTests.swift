import Testing

@testable import Omarchik

struct OmarchikSmokeTests {
    @Test func appMetadataMatchesGatewayProtocolV4() {
        #expect(AppMetadata.displayName == "Omarchik")
        #expect(AppMetadata.gatewayProtocolVersion == 4)
    }
}
