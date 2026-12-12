import Foundation
import Synchronization
import Testing
@testable import MarlinCore

@Suite("Zig and Swift wire compatibility")
struct WireTests {
    private let sid: UInt64 = 12_345_678_901_234_567_890

    private func fixture(_ name: String) throws -> [Data] {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let url = root.appending(path: "src/testing/fixtures/ios_\(name).ndjson")
        return try Data(contentsOf: url).split(separator: 10).map { Data($0) }
    }

    @Test("Daemon events select, update and remove sessions and clear prompts answered elsewhere")
    @MainActor
    func daemonEvents() throws {
        let suite = "marlin.wire.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SessionStore(hostStore: HostStore(defaults: defaults, tokenStore: InMemoryTokenStore()))
        let events = try fixture("events").map { try DaemonMessage.decode(from: $0) }
        try #require(events.count == 15)
        for event in events {
            if case .unknown = event { Issue.record("Known daemon event decoded as unknown") }
        }
        store.applyMessage(events[0])
        #expect(store.selectedSessionID == sid)
        #expect(store.selectedSession?.sandbox == true)
        #expect(store.selectedSession?.fullAccess == true)
        store.applyMessage(events[1])
        #expect(store.selectedSessionID == 88)
        store.applyMessage(events[2])
        #expect(store.selectedSession?.title == "new")
        store.applyMessage(events[3])
        #expect(store.selectedSessionID == sid)
        store.applyMessage(events[4])
        store.applyMessage(events[5])
        let approval = try #require(store.pendingApproval)
        #expect(approval.approvalId == "713")
        #expect(approval.callId == "call-other")
        #expect(approval.argsJSON.contains("pwd"))
        store.applyMessage(events[6])
        #expect(store.pendingApproval == nil)
        store.applyMessage(events[4])
        store.applyMessage(events[7])
        #expect(store.pendingQuestion?.questionId == "714")
        #expect(store.pendingQuestion?.options == ["A", "B"])
        store.applyMessage(events[9])
        #expect(store.pendingQuestion != nil)
        #expect(store.selectedSession?.contextUsed == 321)
        store.applyMessage(events[6])
        #expect(store.pendingQuestion == nil)
        store.applyMessage(events[10])
        #expect(store.models == ["local/testing"])
        store.applyMessage(events[12])
        store.applyMessage(events[13])
        #expect(store.selectedSession?.guestRuntimeMs == 12000)
        #expect(store.selectedSession?.autocompactTokens == 300000)
        store.applyMessage(events[14])
        #expect(store.selectedSession?.pause == "paused")
        store.applyMessage(events[5])
        store.applyMessage(events[11])
        #expect(store.selectedSessionID == nil)
        #expect(store.pendingApproval == nil)
    }

    static let actions: [ClientMessage] = [
        .sessionCreate(cwd: "/work"),
        .sessionCreate(cwd: "/work", model: "local/testing"),
        .approve(sid: 12_345_678_901_234_567_890, approvalId: "713", decision: .granted),
        .approve(sid: 12_345_678_901_234_567_890, approvalId: "713", decision: .denied),
        .questionAnswer(sid: 12_345_678_901_234_567_890, questionId: "714", answer: "B"),
        .sessionSetApprovals(sid: 88, fullAccess: true),
        .sessionSetApprovals(sid: 88, fullAccess: false),
        .sessionCompact(sid: 88, focus: "keep the tests"),
        .sessionRuntime(sid: 88, value: "12s"),
        .sessionAutocompact(sid: 88, value: "300k"),
        .modelList,
    ]

    private func object(_ data: Data) throws -> NSDictionary {
        let value = try JSONSerialization.jsonObject(with: data)
        return try #require(value as? NSDictionary)
    }

    @Test("The Swift encoder produces the requests checked by Zig")
    func clientActions() throws {
        let lines = try fixture("actions")
        try #require(lines.count == Self.actions.count)
        for (action, line) in zip(Self.actions, lines) {
            #expect(try object(action.encode()) == object(line))
        }
    }

    @Test("An unfamiliar event can be skipped")
    func unknownEvent() throws {
        let data = try JSONEncoder().encode(["future_event": ["value": 42]])
        guard case .unknown = try DaemonMessage.decode(from: data) else {
            Issue.record("Expected an unknown event")
            return
        }
    }

    @Test("Double taps send one reply, and daemon errors leave the prompt available for retry", .timeLimit(.minutes(1)))
    @MainActor
    func promptReplies() async throws {
        ReplyProtocol.requests.withLock { $0.removeAll() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReplyProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let suite = "marlin.replies.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SessionStore(hostStore: HostStore(defaults: defaults, tokenStore: InMemoryTokenStore()), urlSession: session)
        store.connect(to: HostConfig(name: "test", lanURLString: "https://marlin.invalid"))
        defer { store.disconnect() }
        // The first /events request means the store is ready to send.
        for await _ in ReplyProtocol.ready.stream { break }
        let events = try fixture("events").map { try DaemonMessage.decode(from: $0) }
        try #require(events.count == 15)
        store.applyMessage(events[0])
        store.applyMessage(events[5])
        let approval = try #require(store.pendingApproval)
        async let approve: Void = store.respondApproval(approval, decision: .granted)
        async let duplicate: Void = store.respondApproval(approval, decision: .granted)
        _ = await (approve, duplicate)
        #expect(store.pendingApproval == nil)
        #expect(store.bannerError == nil)

        store.applyMessage(events[7])
        let question = try #require(store.pendingQuestion)
        await store.respondApproval(approval, decision: .denied)
        await store.respondQuestion(question, answer: "A")
        #expect(store.pendingQuestion == question)
        #expect(store.bannerError == "Try again")
        store.dismissError()
        async let answer: Void = store.respondQuestion(question, answer: "B")
        async let second: Void = store.respondQuestion(question, answer: "B")
        _ = await (answer, second)
        #expect(store.pendingQuestion == nil)
        #expect(store.bannerError == nil)
        let bodies = ReplyProtocol.requests.withLock { $0 }
        try #require(bodies.count == 3)
        let actions = try fixture("actions")
        try #require(actions.count == Self.actions.count)
        for (request, expected) in [(bodies[0], actions[2]), (bodies[2], actions[4])] {
            #expect(try object(request) == object(expected))
        }
    }
}

// Only installed on the prompt test's private URLSession.
private final class ReplyProtocol: URLProtocol {
    static let ready = AsyncStream<Void>.makeStream()
    static let requests = Mutex<[Data]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let url = request.url!
            let data: Data
            switch url.path {
            case "/connection":
                data = try JSONEncoder().encode(ConnectionInfo(paired: true))
            case "/events":
                Self.ready.continuation.yield(())
                return
            case "/send":
                var body = request.httpBody ?? Data()
                if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                        body.append(contentsOf: buffer.prefix(count))
                    }
                }
                let index = Self.requests.withLock { $0.append(body); return $0.count }
                if index == 2 {
                    data = try JSONEncoder().encode(["err": ["code": "bad_question", "msg": "Try again"]])
                } else {
                    data = try JSONEncoder().encode(["ok": [String: Int]()])
                }
            default:
                throw URLError(.unsupportedURL)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
