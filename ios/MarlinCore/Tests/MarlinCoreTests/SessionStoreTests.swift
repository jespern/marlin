import Foundation
import Testing
@testable import MarlinCore

@Suite("SessionStore State Machine")
struct SessionStoreTests {
    @Test("Folds tool calls with results, streams live deltas, and tracks unread-done")
    @MainActor
    func transcriptAndUnreadTracking() {
        let suite = "marlin.sessiontest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let hostStore = HostStore(defaults: defaults, tokenStore: InMemoryTokenStore())
        let store = SessionStore(hostStore: hostStore)

        let s1 = SessionSummary(sid: 10, title: "one", state: "running", createdAt: 100, running: true)
        let s2 = SessionSummary(sid: 20, title: "two", state: "running", createdAt: 200, running: true)
        store.applyMessage(.sessions([s2, s1]))
        #expect(store.selectedSessionID == 20)

        // Background session finishes -> marked unread-done
        store.applyMessage(.state(sid: 10, state: "idle", pause: nil))
        #expect(store.unreadDone.contains(10))

        // Live streaming deltas accumulate then clear on finalized assistant_msg block
        store.applyMessage(.delta(sid: 20, text: "Hel"))
        store.applyMessage(.delta(sid: 20, text: "lo"))
        #expect(store.liveAssistantText == "Hello")
        // A reconnect replays the whole in-progress message.
        store.applyMessage(.delta(sid: 20, text: "Hello", replace: true))
        #expect(store.liveAssistantText == "Hello")

        let b1 = DurableBlock(id: 1, sessionId: 20, turnId: 1, seq: 1, ts: 1, body: .toolCall(callId: "c1", name: "bash", argsJson: #"{"cmd":"zig test"}"#))
        let b2 = DurableBlock(id: 2, sessionId: 20, turnId: 1, seq: 2, ts: 2, body: .toolResult(.init(callId: "c1", status: "ok", inlineBody: "passed")))
        let b3 = DurableBlock(id: 3, sessionId: 20, turnId: 1, seq: 3, ts: 3, body: .assistantMsg(text: "Hello"))

        store.applyMessage(.block(sid: 20, block: b1))
        store.applyMessage(.block(sid: 20, block: b2))
        store.applyMessage(.block(sid: 20, block: b3))

        #expect(store.liveAssistantText == "")
        let items = store.transcriptItems
        #expect(items.count == 2)
        if case let .toolGroup(_, tools) = items[0] {
            #expect(tools.count == 1)
            #expect(tools[0].summary == "zig test")
            #expect(tools[0].result?.inlineBody == "passed")
        } else {
            Issue.record("Expected folded toolGroup")
        }
        if case let .assistant(_, text) = items[1] {
            #expect(text == "Hello")
        } else {
            Issue.record("Expected assistant item")
        }

        // Switching to session 10 clears its unread mark
        store.selectSession(10)
        #expect(!store.unreadDone.contains(10))
    }

    @Test("Handles approval and question requests and clears them when state leaves awaiting_approval")
    @MainActor
    func approvalAndQuestionLifecycle() {
        let suite = "marlin.approvaltest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SessionStore(hostStore: HostStore(defaults: defaults, tokenStore: InMemoryTokenStore()))
        store.applyMessage(.sessions([SessionSummary(sid: 5, title: "five", state: "running")]))

        let req = ApprovalRequest(sid: 5, approvalId: "42", callId: "a1", tool: "bash", argsJSON: "")
        store.applyMessage(.approvalReq(req))
        #expect(store.pendingApproval == req)

        store.applyMessage(.state(sid: 5, state: "running", pause: nil))
        store.applyMessage(.metadata(sid: 5, contextUsed: 1000, contextLimit: 200000))
        #expect(store.pendingApproval == nil)
        #expect(store.selectedSession?.contextUsed == 1000)
    }
}
