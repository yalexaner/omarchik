import Foundation
import Synchronization
import Testing

@testable import Omarchik

struct DiagnosticsAndMediaTests {
    @Test func diagnosticsRotatesPrunesAndRedactsBeforeExport() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let writer = DiagnosticsFileWriter(directory: directory, fileLimit: 256, now: { time.withLock { $0 } })
        writer.record(.host("https://private-host.invalid"))
        writer.record(.session("raw-private-session"))
        writer.record(.connection(.failed("secret URL or token")))
        let first = try await #require(String(bytes: writer.snapshot(), encoding: .utf8))
        #expect(first.contains("host_tag="))
        #expect(first.contains("session_tag="))
        #expect(!first.contains("raw-private-session"))
        #expect(!first.contains("private-host"))
        #expect(!first.contains("secret URL"))
        for index in 0..<18 {
            writer.record(.chat(.delta, sequence: index, bytes: 42))
        }
        let current = try await writer.snapshot()
        #expect(current.count <= 512)
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "diagnostics-previous.log").path))
        #expect(String(bytes: current, encoding: .utf8)?.contains("seq=17") == true)
        time.withLock { $0 += 8 * 86_400 }
        writer.record(.lifecycle(.foreground))
        let exported = try await writer.export(header: "Test Header\n")
        let report = try String(contentsOf: exported, encoding: .utf8)
        #expect(report.contains("Test Header"))
        #expect(report.contains("state=foreground"))
        #expect(!report.contains("seq=17"))
        try await writer.clear()
        #expect(try await writer.snapshot().isEmpty)
    }

    @Test func combinedImageBudgetAccountsForBase64RoundingAndPerImageCap() {
        let data = Data(repeating: 1, count: 4)
        let image = ChatAttachment(
            fileName: "image.jpg", origin: .paste, content: data, sizeBytes: data.count, width: 10, height: 10)
        #expect(ImageAttachments.fits([image], budget: 8, decodedLimit: 4))
        #expect(!ImageAttachments.fits([image], budget: 100, decodedLimit: 3))
        #expect(!ImageAttachments.fits([image, image], budget: 15, decodedLimit: 4))
        #expect(ImageAttachments.fits([image, image], budget: 16, decodedLimit: 4))
    }

    @Test func streamingUsesReplacementDeltasAndKeepsPartialTextOnAbort() throws {
        var stream = StreamingReply(id: "fixture-run")
        let append = try event(#"{"state":"delta","seq":1,"deltaText":"first"}"#)
        let replace = try event(#"{"state":"delta","seq":2,"deltaText":"replacement","replace":true}"#)
        let appendAgain = try event(#"{"state":"delta","seq":3,"deltaText":" next"}"#)
        let abort = try event(#"{"state":"aborted","seq":4}"#)
        for event in [append, replace, appendAgain, abort] { stream.apply(event) }
        #expect(stream.text == "replacement next")
        #expect(stream.isTerminal)
        #expect(stream.endState == .aborted)
        let error = try event(#"{"state":"error","seq":5,"errorMessage":"Fixture error"}"#)
        stream.apply(error)
        #expect(stream.endState == .error)
    }

    @Test func reconnectRestoresTheBufferedReplyAndSessionScopedStop() throws {
        var chat = Chat()
        let snapshot = try JSONDecoder().decode(
            ChatHistory.ActiveRun.self,
            from: Data(#"{"runId":"fixture-run","text":"Restored","sessionAbortable":true}"#.utf8)
        )
        chat.reconcileRun(snapshot)
        #expect(chat.run?.text == "Restored")
        #expect(chat.run?.sessionAbortable == true)
        let skipped = try event(#"{"state":"delta","seq":6,"deltaText":"lost context"}"#)
        chat.run?.apply(skipped, missingDeltas: true)
        #expect(chat.run?.text == "Restored")
        #expect(chat.run?.needsSnapshot == true)
        let recovered = try event(#"{"state":"delta","seq":7,"deltaText":"Complete","replace":true}"#)
        chat.run?.apply(recovered)
        #expect(chat.run?.text == "Complete")
        #expect(chat.run?.needsSnapshot == false)
    }

    @Test func statusOnlyEventsStayDistinctFromEmptyReplacementDeltas() throws {
        var statusStream = StreamingReply(id: "fixture-run")
        statusStream.apply(try event(#"{"state":"status","phase":"waiting_for_model","seq":1}"#))
        #expect(statusStream.hasDelta == false)
        #expect(statusStream.text.isEmpty)

        var replaceStream = StreamingReply(id: "fixture-run")
        replaceStream.apply(try event(#"{"state":"delta","deltaText":"","replace":true,"seq":2}"#))
        #expect(replaceStream.hasDelta == true)
        #expect(replaceStream.text.isEmpty)
    }

    private func event(_ json: String) throws -> ChatEvent {
        let prefix = #"{"sessionKey":"fixture-session","runId":"fixture-run","#
        return try JSONDecoder().decode(ChatEvent.self, from: Data((prefix + json.dropFirst()).utf8))
    }
}
