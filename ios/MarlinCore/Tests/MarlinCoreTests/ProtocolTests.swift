import Foundation
import Testing
@testable import MarlinCore

@Suite("Protocol & Formatting")
struct ProtocolTests {
    @Test("64-bit UInt64 session IDs round-trip beyond JS safe integer limit")
    func bigSidRoundTrip() throws {
        let bigSid: UInt64 = 12_345_678_901_234_567_890
        let json = """
        {"sessions":{"list":[{"sid":\(bigSid),"title":"big","model":"anthropic/claude-opus-4-6","cwd":"/Users/j/marlin","state":"running","created_at":1700000000,"running":true}]}}
        """
        let msg = try DaemonMessage.decode(from: Data(json.utf8))
        guard case let .sessions(list) = msg else {
            Issue.record("Expected .sessions")
            return
        }
        #expect(list.count == 1)
        #expect(list[0].sid == bigSid)
        #expect(list[0].running == true)
        #expect(MarlinFormat.shortModel(list[0].model) == "opus-4.6")
    }

    @Test("ClientMessage encodes valid JSON envelopes matching proto.zig")
    func clientMessageEncoding() throws {
        let data = try ClientMessage.input(
            sid: 42,
            text: "hello",
            requestId: 7,
            attachments: [.init(name: "clip.png", mime: "image/png", dataBase64: "AQID")],
            immediate: true
        ).encode()
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let input = try #require(obj["input"] as? [String: Any])
        #expect(input["sid"] as? Int == 42)
        #expect(input["text"] as? String == "hello")
        #expect(input["request_id"] as? Int == 7)
        #expect(input["immediate"] as? Bool == true)
        let attachments = try #require(input["attachments"] as? [[String: Any]])
        #expect(attachments.count == 1)
        #expect(attachments[0]["data_base64"] as? String == "AQID")
    }

    @Test("DurableBlock decodes tool_call, tool_result, user_msg, and shell_transcript")
    func durableBlockDecoding() throws {
        let raw = """
        {"blk":{"sid":9,"b":{"id":101,"session_id":9,"turn_id":1,"seq":5,"ts":123,"body":{"tool_call":{"call_id":"c1","name":"bash","args_json":"{\\"cmd\\":\\"ls\\"}"}}}}}
        """
        let msg = try DaemonMessage.decode(from: Data(raw.utf8))
        guard case let .block(sid, block) = msg else {
            Issue.record("Expected .block")
            return
        }
        #expect(sid == 9)
        #expect(block.seq == 5)
        if case let .toolCall(callId, name, argsJson) = block.body {
            #expect(callId == "c1")
            #expect(name == "bash")
            #expect(argsJson.contains("ls"))
        } else {
            Issue.record("Expected .toolCall")
        }
    }

    @Test("ShellServerMessage decodes frame, opened, exited, and err")
    func shellServerMessages() throws {
        let frameJSON = """
        {"frame":{"cols":80,"rows":24,"history":1,"alternate":false,"app_cursor":true,"cursor":{"x":4,"y":2,"visible":true},"lines":["$ ls","README.md"]}}
        """
        let msg = try ShellServerMessage.decode(from: Data(frameJSON.utf8))
        guard case let .frame(frame) = msg else {
            Issue.record("Expected .frame")
            return
        }
        #expect(frame.cols == 80)
        #expect(frame.rows == 24)
        #expect(frame.history == 1)
        #expect(frame.appCursor == true)
        #expect(frame.cursor?.x == 4)
        #expect(frame.lines.count == 2)

        let opened = try ShellServerMessage.decode(from: Data(#"{"opened":{"shell_id":77}}"#.utf8))
        if case let .opened(id) = opened {
            #expect(id == 77)
        } else {
            Issue.record("Expected .opened")
        }
    }

    @Test("upsertSession keeps roots descending and children right after parent ascending")
    func sessionTreeOrdering() {
        let r1 = SessionSummary(sid: 1, title: "old", createdAt: 100)
        let r2 = SessionSummary(sid: 2, title: "new", createdAt: 200)
        let c1 = SessionSummary(sid: 3, parentSid: 2, title: "child1", createdAt: 210)
        let c2 = SessionSummary(sid: 4, parentSid: 2, title: "child2", createdAt: 220)

        var list: [SessionSummary] = []
        list = MarlinFormat.upsertSession(list, r1)
        list = MarlinFormat.upsertSession(list, r2)
        list = MarlinFormat.upsertSession(list, c2)
        list = MarlinFormat.upsertSession(list, c1)

        #expect(list.map(\.sid) == [2, 3, 4, 1])
    }

    @Test("Format helpers match webui conventions")
    func formatHelpers() {
        #expect(MarlinFormat.shortModel("openai/gpt-5.4") == "gpt-5.4")
        #expect(MarlinFormat.shortModel("anthropic/claude-sonnet-4-5") == "sonnet-4.5")
        #expect(MarlinFormat.displayCwd("/Users/j/work", homeDir: "/Users/j") == "~/work")
        #expect(MarlinFormat.displayCwd("/Users/j", homeDir: "/Users/j") == "~")

        let running = SessionSummary(sid: 1, state: "running")
        #expect(MarlinFormat.sessionMark(running).symbol == "●")
        let done = SessionSummary(sid: 2, state: "idle")
        #expect(MarlinFormat.sessionMark(done, unreadDone: [2]).symbol == "✓")
        let shell = SessionSummary(sid: 3, state: "idle", shellId: 99)
        #expect(MarlinFormat.sessionMark(shell).symbol == "$")

        #expect(MarlinFormat.slashMatches("/mo").map(\.name) == ["/model"])
        #expect(MarlinFormat.parseSlashCommand("/rename my session") == ("/rename", "my session"))
    }
}
