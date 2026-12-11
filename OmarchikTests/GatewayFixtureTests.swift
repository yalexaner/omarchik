import Foundation
import Testing

@testable import Omarchik

struct GatewayFixtureTests {
    @Test func decodesLiveProtocol4Frames() throws {
        let url = try #require(Bundle(for: FixtureAnchor.self).url(forResource: "GatewayV4", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let fixture = try JSONDecoder().decode(Capture.self, from: data)
        #expect(fixture.challenge.payload.nonce == "REDACTED_FIXTURE_NONCE")
        let hello = try fixture.hello.value()
        #expect(hello.type == "hello-ok")
        #expect(hello.protocol == 4)
        #expect(hello.auth?.deviceToken == "REDACTED_TEST_TOKEN")
        #expect(hello.policy.decodedImageLimit == 6_291_456)
        let sessions = try fixture.sessions.value().sessions
        #expect(sessions.first?.key == "agent:main:dashboard:fixture")
        let messages = try #require(fixture.history.value().messages)
        #expect(messages.count == 2)
        #expect(messages.first?.role == "user")
        #expect(messages.first?.content.contains(.remoteImage("media://inbound/fixture.jpg")) == true)
        #expect(fixture.status.payload.state == .status)
        #expect(fixture.delta.payload.state == .delta)
        #expect(fixture.final.payload.state == .final)
        #expect(fixture.final.payload.message?.content.contains(.text("Fixture streamed reply.")) == true)
    }

    private struct Capture: Decodable {
        let challenge: EventPayload<ConnectChallenge>
        let hello: ResponsePayload<Hello>
        let sessions: ResponsePayload<SessionsList>
        let history: ResponsePayload<ChatHistory>
        let status: EventPayload<ChatEvent>
        let delta: EventPayload<ChatEvent>
        let final: EventPayload<ChatEvent>
    }
}

private final class FixtureAnchor: NSObject {}
