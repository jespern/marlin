import Foundation

// MARK: - Wire models (matching src/core/proto.zig & src/core/block.zig)

public struct SessionSummary: Codable, Identifiable, Equatable, Sendable {
    public let sid: UInt64
    public var parentSid: UInt64?
    public var title: String
    public var model: String
    public var cwd: String
    public var state: String
    public var pause: String?
    public var createdAt: Int64
    public var running: Bool
    public var shellId: UInt64?
    public var shellCwd: String?
    public var planMode: Bool?
    public var sandbox: Bool?
    public var fullAccess: Bool?
    public var effort: String?
    public var contextUsed: UInt64?
    public var contextLimit: UInt64?
    public var autocompactTokens: UInt64?
    public var guestRuntimeMs: UInt64?

    public var id: UInt64 { sid }

    enum CodingKeys: String, CodingKey {
        case sid
        case parentSid = "parent_sid"
        case title
        case model
        case cwd
        case state
        case pause
        case createdAt = "created_at"
        case running
        case shellId = "shell_id"
        case shellCwd = "shell_cwd"
        case planMode = "plan_mode"
        case sandbox = "sandboxed"
        case fullAccess = "full_access"
        case effort
        case contextUsed = "context_used"
        case contextLimit = "context_limit"
        case autocompactTokens = "autocompact_tokens"
        case guestRuntimeMs = "guest_runtime_ms"
    }

    public init(
        sid: UInt64,
        parentSid: UInt64? = nil,
        title: String = "",
        model: String = "",
        cwd: String = "",
        state: String = "idle",
        pause: String? = nil,
        createdAt: Int64 = 0,
        running: Bool = false,
        shellId: UInt64? = nil,
        shellCwd: String? = nil,
        planMode: Bool? = nil,
        sandbox: Bool? = nil,
        fullAccess: Bool? = nil,
        effort: String? = nil,
        contextUsed: UInt64? = nil,
        contextLimit: UInt64? = nil,
        autocompactTokens: UInt64? = nil,
        guestRuntimeMs: UInt64? = nil
    ) {
        self.sid = sid
        self.parentSid = parentSid
        self.title = title
        self.model = model
        self.cwd = cwd
        self.state = state
        self.pause = pause
        self.createdAt = createdAt
        self.running = running
        self.shellId = shellId
        self.shellCwd = shellCwd
        self.planMode = planMode
        self.sandbox = sandbox
        self.fullAccess = fullAccess
        self.effort = effort
        self.contextUsed = contextUsed
        self.contextLimit = contextLimit
        self.autocompactTokens = autocompactTokens
        self.guestRuntimeMs = guestRuntimeMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sid = try c.decode(UInt64.self, forKey: .sid)
        parentSid = try c.decodeIfPresent(UInt64.self, forKey: .parentSid)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "idle"
        pause = try c.decodeIfPresent(String.self, forKey: .pause)
        createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? (state == "running")
        shellId = try c.decodeIfPresent(UInt64.self, forKey: .shellId)
        shellCwd = try c.decodeIfPresent(String.self, forKey: .shellCwd)
        planMode = try c.decodeIfPresent(Bool.self, forKey: .planMode)
        sandbox = try c.decodeIfPresent(Bool.self, forKey: .sandbox)
        fullAccess = try c.decodeIfPresent(Bool.self, forKey: .fullAccess)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        contextUsed = try c.decodeIfPresent(UInt64.self, forKey: .contextUsed)
        contextLimit = try c.decodeIfPresent(UInt64.self, forKey: .contextLimit)
        autocompactTokens = try c.decodeIfPresent(UInt64.self, forKey: .autocompactTokens)
        guestRuntimeMs = try c.decodeIfPresent(UInt64.self, forKey: .guestRuntimeMs)
    }
}

public struct MediaRef: Codable, Equatable, Hashable, Sendable {
    public let hash: String
    public let mime: String
    public let name: String
    public let byteLen: UInt64

    enum CodingKeys: String, CodingKey {
        case hash, mime, name
        case byteLen = "byte_len"
    }

    public init(hash: String, mime: String, name: String, byteLen: UInt64 = 0) {
        self.hash = hash
        self.mime = mime
        self.name = name
        self.byteLen = byteLen
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hash = try c.decode(String.self, forKey: .hash)
        mime = try c.decodeIfPresent(String.self, forKey: .mime) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "image"
        byteLen = try c.decodeIfPresent(UInt64.self, forKey: .byteLen) ?? 0
    }
}

public struct AttachmentUpload: Codable, Equatable, Sendable {
    public let name: String
    public let mime: String
    public let dataBase64: String

    enum CodingKeys: String, CodingKey {
        case name, mime
        case dataBase64 = "data_base64"
    }

    public init(name: String, mime: String, dataBase64: String) {
        self.name = name
        self.mime = mime
        self.dataBase64 = dataBase64
    }
}

public struct PlanItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let content: String
    public let status: String

    public init(id: String, content: String, status: String) {
        self.id = id
        self.content = content
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? content
    }
}

public struct QueuedInputPayload: Codable, Equatable, Sendable {
    public let text: String
    public let displayText: String?
    public let attachments: [MediaRef]
    public let from: String?

    enum CodingKeys: String, CodingKey {
        case text
        case displayText = "display_text"
        case attachments
        case from
    }

    public init(text: String, displayText: String? = nil, attachments: [MediaRef] = [], from: String? = nil) {
        self.text = text
        self.displayText = displayText
        self.attachments = attachments
        self.from = from
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        displayText = try c.decodeIfPresent(String.self, forKey: .displayText)
        attachments = try c.decodeIfPresent([MediaRef].self, forKey: .attachments) ?? []
        from = try c.decodeIfPresent(String.self, forKey: .from)
    }
}

public struct QueuedInput: Codable, Equatable, Identifiable, Sendable {
    public let id: UInt64
    public let sent: Bool
    public let input: QueuedInputPayload

    public init(id: UInt64, sent: Bool = false, input: QueuedInputPayload) {
        self.id = id
        self.sent = sent
        self.input = input
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UInt64.self, forKey: .id)
        sent = try c.decodeIfPresent(Bool.self, forKey: .sent) ?? false
        input = try c.decode(QueuedInputPayload.self, forKey: .input)
    }
}

public struct DurableBlock: Codable, Equatable, Identifiable, Sendable {
    public let id: UInt64
    public let sessionId: UInt64
    public let turnId: UInt64
    public let seq: UInt64
    public let ts: Int64
    public let body: BlockBody

    enum CodingKeys: String, CodingKey {
        case id
        case sessionId = "session_id"
        case turnId = "turn_id"
        case seq, ts, body
    }

    public init(id: UInt64, sessionId: UInt64, turnId: UInt64, seq: UInt64, ts: Int64, body: BlockBody) {
        self.id = id
        self.sessionId = sessionId
        self.turnId = turnId
        self.seq = seq
        self.ts = ts
        self.body = body
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
        id = try c.decodeIfPresent(UInt64.self, forKey: .id) ?? seq
        sessionId = try c.decodeIfPresent(UInt64.self, forKey: .sessionId) ?? 0
        turnId = try c.decodeIfPresent(UInt64.self, forKey: .turnId) ?? 0
        ts = try c.decodeIfPresent(Int64.self, forKey: .ts) ?? 0
        body = try c.decode(BlockBody.self, forKey: .body)
    }
}

public enum BlockBody: Codable, Equatable, Sendable {
    case userMsg(UserMsg)
    case steer(UserMsg)
    case assistantMsg(text: String)
    case reasoning(text: String, commentary: Bool)
    case toolCall(callId: String, name: String, argsJson: String)
    case toolResult(ToolResult)
    case approval(callId: String, decision: String?)
    case plan(items: [PlanItem])
    case systemNote(text: String)
    case compaction(summary: String)
    case shellTranscript(ShellTranscript)
    case unknown

    public struct UserMsg: Codable, Equatable, Sendable {
        public let text: String
        public let displayText: String?
        public let attachments: [MediaRef]
        public let synthetic: Bool
        public let from: String?

        enum CodingKeys: String, CodingKey {
            case text
            case displayText = "display_text"
            case attachments
            case synthetic
            case from
        }

        public init(text: String, displayText: String? = nil, attachments: [MediaRef] = [], synthetic: Bool = false, from: String? = nil) {
            self.text = text
            self.displayText = displayText
            self.attachments = attachments
            self.synthetic = synthetic
            self.from = from
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
            displayText = try c.decodeIfPresent(String.self, forKey: .displayText)
            attachments = try c.decodeIfPresent([MediaRef].self, forKey: .attachments) ?? []
            synthetic = try c.decodeIfPresent(Bool.self, forKey: .synthetic) ?? false
            from = try c.decodeIfPresent(String.self, forKey: .from)
        }
    }

    public struct ToolResult: Codable, Equatable, Sendable {
        public let callId: String
        public let status: String
        public let inlineBody: String
        public let fullBodyRef: String?
        public let payloadBytes: UInt64?
        public let attachments: [MediaRef]

        enum CodingKeys: String, CodingKey {
            case callId = "call_id"
            case status
            case inlineBody = "inline_body"
            case fullBodyRef = "full_body_ref"
            case payloadBytes = "payload_bytes"
            case attachments
        }

        public init(callId: String, status: String, inlineBody: String, fullBodyRef: String? = nil, payloadBytes: UInt64? = nil, attachments: [MediaRef] = []) {
            self.callId = callId
            self.status = status
            self.inlineBody = inlineBody
            self.fullBodyRef = fullBodyRef
            self.payloadBytes = payloadBytes
            self.attachments = attachments
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            callId = try c.decodeIfPresent(String.self, forKey: .callId) ?? ""
            status = try c.decodeIfPresent(String.self, forKey: .status) ?? "ok"
            inlineBody = try c.decodeIfPresent(String.self, forKey: .inlineBody) ?? ""
            fullBodyRef = try c.decodeIfPresent(String.self, forKey: .fullBodyRef)
            payloadBytes = try c.decodeIfPresent(UInt64.self, forKey: .payloadBytes)
            attachments = try c.decodeIfPresent([MediaRef].self, forKey: .attachments) ?? []
        }
    }

    public struct ShellTranscript: Codable, Equatable, Sendable {
        public let text: String
        public let styled: String?
        public let ran: String?
        public let command: String?
        public let exitCode: Int?
        public let signal: Int?
        public let lost: Bool

        enum CodingKeys: String, CodingKey {
            case text, styled, ran, command, signal, lost
            case exitCode = "exit_code"
        }

        public init(text: String, styled: String? = nil, ran: String? = nil, command: String? = nil, exitCode: Int? = nil, signal: Int? = nil, lost: Bool = false) {
            self.text = text
            self.styled = styled
            self.ran = ran
            self.command = command
            self.exitCode = exitCode
            self.signal = signal
            self.lost = lost
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
            styled = try c.decodeIfPresent(String.self, forKey: .styled)
            ran = try c.decodeIfPresent(String.self, forKey: .ran)
            command = try c.decodeIfPresent(String.self, forKey: .command)
            exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode)
            signal = try c.decodeIfPresent(Int.self, forKey: .signal)
            lost = try c.decodeIfPresent(Bool.self, forKey: .lost) ?? false
        }
    }

    private enum VariantKey: String, CodingKey {
        case userMsg = "user_msg"
        case steer
        case assistantMsg = "assistant_msg"
        case reasoning
        case toolCall = "tool_call"
        case toolResult = "tool_result"
        case approval
        case plan
        case systemNote = "system_note"
        case compaction
        case shellTranscript = "shell_transcript"
    }

    private struct TextPayload: Codable { let text: String }
    private struct ReasoningPayload: Codable { let text: String; let commentary: Bool? }
    private struct ToolCallPayload: Codable {
        let call_id: String
        let name: String
        let args_json: String?
    }
    private struct ApprovalPayload: Codable { let call_id: String; let decision: String? }
    private struct PlanPayload: Codable { let items: [PlanItem] }
    private struct CompactionPayload: Codable { let summary: String? }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: VariantKey.self)
        if let v = try c.decodeIfPresent(UserMsg.self, forKey: .userMsg) {
            self = .userMsg(v)
        } else if let v = try c.decodeIfPresent(UserMsg.self, forKey: .steer) {
            self = .steer(v)
        } else if let v = try c.decodeIfPresent(TextPayload.self, forKey: .assistantMsg) {
            self = .assistantMsg(text: v.text)
        } else if let v = try c.decodeIfPresent(ReasoningPayload.self, forKey: .reasoning) {
            self = .reasoning(text: v.text, commentary: v.commentary ?? false)
        } else if let v = try c.decodeIfPresent(ToolCallPayload.self, forKey: .toolCall) {
            self = .toolCall(callId: v.call_id, name: v.name, argsJson: v.args_json ?? "")
        } else if let v = try c.decodeIfPresent(ToolResult.self, forKey: .toolResult) {
            self = .toolResult(v)
        } else if let v = try c.decodeIfPresent(ApprovalPayload.self, forKey: .approval) {
            self = .approval(callId: v.call_id, decision: v.decision)
        } else if let v = try c.decodeIfPresent(PlanPayload.self, forKey: .plan) {
            self = .plan(items: v.items)
        } else if let v = try c.decodeIfPresent(TextPayload.self, forKey: .systemNote) {
            self = .systemNote(text: v.text)
        } else if let v = try c.decodeIfPresent(CompactionPayload.self, forKey: .compaction) {
            self = .compaction(summary: v.summary ?? "")
        } else if let v = try c.decodeIfPresent(ShellTranscript.self, forKey: .shellTranscript) {
            self = .shellTranscript(v)
        } else {
            self = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: VariantKey.self)
        switch self {
        case .userMsg(let v): try c.encode(v, forKey: .userMsg)
        case .steer(let v): try c.encode(v, forKey: .steer)
        case .assistantMsg(let text): try c.encode(TextPayload(text: text), forKey: .assistantMsg)
        case .reasoning(let text, let commentary): try c.encode(ReasoningPayload(text: text, commentary: commentary), forKey: .reasoning)
        case .toolCall(let id, let name, let args): try c.encode(ToolCallPayload(call_id: id, name: name, args_json: args), forKey: .toolCall)
        case .toolResult(let v): try c.encode(v, forKey: .toolResult)
        case .approval(let id, let dec): try c.encode(ApprovalPayload(call_id: id, decision: dec), forKey: .approval)
        case .plan(let items): try c.encode(PlanPayload(items: items), forKey: .plan)
        case .systemNote(let text): try c.encode(TextPayload(text: text), forKey: .systemNote)
        case .compaction(let summary): try c.encode(CompactionPayload(summary: summary), forKey: .compaction)
        case .shellTranscript(let v): try c.encode(v, forKey: .shellTranscript)
        case .unknown: break
        }
    }
}

// MARK: - DaemonMsg (SSE events from /events and /history)

public enum ApprovalDecision: String, Codable, Sendable {
    case granted, denied
}

public struct ApprovalRequest: Codable, Equatable, Sendable {
    public let sid: UInt64
    public let approvalId: String
    public let callId: String
    public let tool: String
    public let argsJSON: String

    enum CodingKeys: String, CodingKey {
        case sid, tool
        case approvalId = "approval_id"
        case callId = "call_id"
        case argsJSON = "args_json"
    }
}

public struct QuestionRequest: Codable, Equatable, Sendable {
    public let sid: UInt64
    public let questionId: String
    public let question: String
    public let options: [String]

    enum CodingKeys: String, CodingKey {
        case sid, question, options
        case questionId = "question_id"
    }
}

public struct DaemonError: Codable, Equatable, Sendable {
    public let code: String
    public let msg: String
    public let requestId: UInt64?

    enum CodingKeys: String, CodingKey {
        case code, msg
        case requestId = "request_id"
    }
}

public enum DaemonMessage: Sendable {
    case sessions([SessionSummary])
    case sessionCreated(sid: UInt64)
    case sessionUpsert(SessionSummary)
    case sessionRemoved(sid: UInt64)
    case block(sid: UInt64, block: DurableBlock)
    case delta(sid: UInt64, text: String, replace: Bool = false)
    case reasoningDelta(sid: UInt64, text: String, commentary: Bool, replace: Bool = false)
    case state(sid: UInt64, state: String, pause: String?)
    case metadata(sid: UInt64, contextUsed: UInt64, contextLimit: UInt64)
    case runtime(sid: UInt64, ms: UInt64)
    case autocompact(sid: UInt64, tokens: UInt64)
    case approvalReq(ApprovalRequest)
    case questionReq(QuestionRequest)
    case queued(sid: UInt64, items: [QueuedInput])
    case replayDone(sid: UInt64, hasOlder: Bool, oldestSeq: UInt64?)
    case historyPage(sid: UInt64, hasOlder: Bool, oldestSeq: UInt64?)
    case models([String])
    case ok(requestId: UInt64?)
    case err(DaemonError)
    case recap(sid: UInt64, text: String)
    case unknown

    private enum Key: String, CodingKey {
        case sessions = "session_list_result"
        case sessionCreated = "session_created"
        case sessionUpsert = "session_upsert"
        case sessionRemoved = "session_remove"
        case blk
        case delta
        case reasoningDelta = "reasoning_delta"
        case state = "status"
        case metadata = "session_meta"
        case runtime = "session_runtime_result"
        case autocompact = "session_autocompact_result"
        case approvalReq = "approval_request"
        case questionReq = "question_request"
        case queued
        case replayDone = "replay_done"
        case historyPage = "history_page"
        case models = "model_list_result"
        case ok
        case err
        case recap = "session_recap"
    }

    private struct SessionsBox: Decodable { let sessions: [SessionSummary] }
    private struct UpsertBox: Decodable { let session: SessionSummary }
    private struct SessionIDBox: Decodable { let sid: UInt64 }
    private struct BlockBox: Decodable { let sid: UInt64; let b: DurableBlock }
    private struct DeltaBox: Decodable { let sid: UInt64; let text: String; let replace: Bool? }
    private struct ReasoningDeltaBox: Decodable { let sid: UInt64; let text: String; let commentary: Bool?; let replace: Bool? }
    private struct StateBox: Decodable {
        let sid: UInt64
        let state: String
        let pause: String?
    }
    private struct MetadataBox: Decodable { let sid: UInt64; let context_used: UInt64; let context_limit: UInt64 }
    private struct RuntimeBox: Decodable { let sid: UInt64; let max_runtime_ms: UInt64 }
    private struct AutocompactBox: Decodable { let sid: UInt64; let tokens: UInt64 }
    private struct QueuedBox: Decodable { let sid: UInt64; let items: [QueuedInput] }
    private struct ReplayBox: Decodable { let sid: UInt64; let has_older: Bool?; let oldest_seq: UInt64? }
    private struct ModelsBox: Decodable { let models: [String] }
    private struct OkBox: Decodable { let request_id: UInt64? }
    private struct RecapBox: Decodable { let sid: UInt64; let text: String }

    public static func decode(from data: Data) throws -> DaemonMessage {
        let decoder = JSONDecoder()
        return try decoder.decode(Wrapper.self, from: data).message
    }

    private struct Wrapper: Decodable {
        let message: DaemonMessage

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            if let v = try c.decodeIfPresent(SessionsBox.self, forKey: .sessions) {
                message = .sessions(v.sessions)
            } else if let v = try c.decodeIfPresent(SessionIDBox.self, forKey: .sessionCreated) {
                message = .sessionCreated(sid: v.sid)
            } else if let v = try c.decodeIfPresent(UpsertBox.self, forKey: .sessionUpsert) {
                message = .sessionUpsert(v.session)
            } else if let v = try c.decodeIfPresent(SessionIDBox.self, forKey: .sessionRemoved) {
                message = .sessionRemoved(sid: v.sid)
            } else if let v = try c.decodeIfPresent(BlockBox.self, forKey: .blk) {
                message = .block(sid: v.sid, block: v.b)
            } else if let v = try c.decodeIfPresent(DeltaBox.self, forKey: .delta) {
                message = .delta(sid: v.sid, text: v.text, replace: v.replace ?? false)
            } else if let v = try c.decodeIfPresent(ReasoningDeltaBox.self, forKey: .reasoningDelta) {
                message = .reasoningDelta(sid: v.sid, text: v.text, commentary: v.commentary ?? false, replace: v.replace ?? false)
            } else if let v = try c.decodeIfPresent(StateBox.self, forKey: .state) {
                message = .state(sid: v.sid, state: v.state, pause: v.pause)
            } else if let v = try c.decodeIfPresent(MetadataBox.self, forKey: .metadata) {
                message = .metadata(sid: v.sid, contextUsed: v.context_used, contextLimit: v.context_limit)
            } else if let v = try c.decodeIfPresent(RuntimeBox.self, forKey: .runtime) {
                message = .runtime(sid: v.sid, ms: v.max_runtime_ms)
            } else if let v = try c.decodeIfPresent(AutocompactBox.self, forKey: .autocompact) {
                message = .autocompact(sid: v.sid, tokens: v.tokens)
            } else if let v = try c.decodeIfPresent(ApprovalRequest.self, forKey: .approvalReq) {
                message = .approvalReq(v)
            } else if let v = try c.decodeIfPresent(QuestionRequest.self, forKey: .questionReq) {
                message = .questionReq(v)
            } else if let v = try c.decodeIfPresent(QueuedBox.self, forKey: .queued) {
                message = .queued(sid: v.sid, items: v.items)
            } else if let v = try c.decodeIfPresent(ReplayBox.self, forKey: .replayDone) {
                message = .replayDone(sid: v.sid, hasOlder: v.has_older ?? false, oldestSeq: v.oldest_seq)
            } else if let v = try c.decodeIfPresent(ReplayBox.self, forKey: .historyPage) {
                message = .historyPage(sid: v.sid, hasOlder: v.has_older ?? false, oldestSeq: v.oldest_seq)
            } else if let v = try c.decodeIfPresent(ModelsBox.self, forKey: .models) {
                message = .models(v.models)
            } else if let v = try c.decodeIfPresent(OkBox.self, forKey: .ok) {
                message = .ok(requestId: v.request_id)
            } else if let v = try c.decodeIfPresent(DaemonError.self, forKey: .err) {
                message = .err(v)
            } else if let v = try c.decodeIfPresent(RecapBox.self, forKey: .recap) {
                message = .recap(sid: v.sid, text: v.text)
            } else {
                message = .unknown
            }
        }
    }
}

// MARK: - ClientMsg encoder (POST /send)

public enum ClientMessage: Sendable {
    case input(sid: UInt64, text: String, requestId: UInt64, attachments: [AttachmentUpload] = [], immediate: Bool = false)
    case approve(sid: UInt64, approvalId: String, decision: ApprovalDecision)
    case questionAnswer(sid: UInt64, questionId: String, answer: String)
    case unqueue(sid: UInt64, id: UInt64, requestId: UInt64)
    case interrupt(sid: UInt64)
    case sessionCreate(cwd: String, model: String = "")
    case modelList
    case sessionArchive(sid: UInt64)
    case sessionRename(sid: UInt64, title: String)
    case sessionSetModel(sid: UInt64, model: String)
    case sessionSetSandbox(sid: UInt64, enabled: Bool)
    case sessionSetApprovals(sid: UInt64, fullAccess: Bool)
    case sessionCompact(sid: UInt64, focus: String? = nil)
    case sessionSetPlanMode(sid: UInt64, enabled: Bool)
    case planClear(sid: UInt64)
    case sessionAutocompact(sid: UInt64, value: String?)
    case sessionRuntime(sid: UInt64, value: String?)
    case reboot(build: Bool = false)

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        switch self {
        case let .input(sid, text, requestId, attachments, immediate):
            struct Payload: Encodable {
                let sid: UInt64
                let text: String
                let request_id: UInt64
                let attachments: [AttachmentUpload]
                let immediate: Bool
            }
            struct Envelope: Encodable { let input: Payload }
            return try encoder.encode(Envelope(input: .init(sid: sid, text: text, request_id: requestId, attachments: attachments, immediate: immediate)))

        case let .approve(sid, approvalId, decision):
            struct Payload: Encodable { let sid: UInt64; let approval_id: String; let decision: ApprovalDecision }
            struct Envelope: Encodable { let approve: Payload }
            return try encoder.encode(Envelope(approve: .init(sid: sid, approval_id: approvalId, decision: decision)))

        case let .questionAnswer(sid, questionId, answer):
            struct Payload: Encodable { let sid: UInt64; let question_id: String; let answer: String }
            struct Envelope: Encodable { let question_answer: Payload }
            return try encoder.encode(Envelope(question_answer: .init(sid: sid, question_id: questionId, answer: answer)))

        case let .unqueue(sid, id, requestId):
            struct Payload: Encodable { let sid: UInt64; let id: UInt64; let request_id: UInt64 }
            struct Envelope: Encodable { let unqueue: Payload }
            return try encoder.encode(Envelope(unqueue: .init(sid: sid, id: id, request_id: requestId)))

        case let .interrupt(sid):
            struct Payload: Encodable { let sid: UInt64 }
            struct Envelope: Encodable { let interrupt: Payload }
            return try encoder.encode(Envelope(interrupt: .init(sid: sid)))

        case .modelList:
            struct Payload: Encodable {}
            struct Envelope: Encodable { let model_list: Payload }
            return try encoder.encode(Envelope(model_list: .init()))

        case let .sessionCreate(cwd, model):
            struct Payload: Encodable { let cwd: String; let model: String }
            struct Envelope: Encodable { let session_create: Payload }
            return try encoder.encode(Envelope(session_create: .init(cwd: cwd, model: model)))

        case let .sessionArchive(sid):
            struct Payload: Encodable { let sid: UInt64 }
            struct Envelope: Encodable { let session_archive: Payload }
            return try encoder.encode(Envelope(session_archive: .init(sid: sid)))

        case let .sessionRename(sid, title):
            struct Payload: Encodable { let sid: UInt64; let title: String }
            struct Envelope: Encodable { let session_rename: Payload }
            return try encoder.encode(Envelope(session_rename: .init(sid: sid, title: title)))

        case let .sessionSetModel(sid, model):
            struct Payload: Encodable { let sid: UInt64; let model: String }
            struct Envelope: Encodable { let session_set_model: Payload }
            return try encoder.encode(Envelope(session_set_model: .init(sid: sid, model: model)))

        case let .sessionSetSandbox(sid, enabled):
            struct Payload: Encodable { let sid: UInt64; let enabled: Bool }
            struct Envelope: Encodable { let session_set_sandbox: Payload }
            return try encoder.encode(Envelope(session_set_sandbox: .init(sid: sid, enabled: enabled)))

        case let .sessionSetApprovals(sid, fullAccess):
            struct Payload: Encodable { let sid: UInt64; let approvals: String }
            struct Envelope: Encodable { let session_set_approvals: Payload }
            return try encoder.encode(Envelope(session_set_approvals: .init(sid: sid, approvals: fullAccess ? "auto" : "default")))

        case let .sessionCompact(sid, focus):
            struct Payload: Encodable { let sid: UInt64; let instructions: String? }
            struct Envelope: Encodable { let session_compact: Payload }
            return try encoder.encode(Envelope(session_compact: .init(sid: sid, instructions: focus)))

        case let .sessionSetPlanMode(sid, enabled):
            struct Payload: Encodable { let sid: UInt64; let enabled: Bool }
            struct Envelope: Encodable { let session_set_plan_mode: Payload }
            return try encoder.encode(Envelope(session_set_plan_mode: .init(sid: sid, enabled: enabled)))

        case let .planClear(sid):
            struct Payload: Encodable { let sid: UInt64 }
            struct Envelope: Encodable { let plan_clear: Payload }
            return try encoder.encode(Envelope(plan_clear: .init(sid: sid)))

        case let .sessionAutocompact(sid, value):
            struct Payload: Encodable { let sid: UInt64; let value: String? }
            struct Envelope: Encodable { let session_autocompact: Payload }
            return try encoder.encode(Envelope(session_autocompact: .init(sid: sid, value: value)))

        case let .sessionRuntime(sid, value):
            struct Payload: Encodable { let sid: UInt64; let value: String? }
            struct Envelope: Encodable { let session_runtime: Payload }
            return try encoder.encode(Envelope(session_runtime: .init(sid: sid, value: value)))

        case let .reboot(build):
            struct Payload: Encodable { let build: Bool }
            struct Envelope: Encodable { let reboot: Payload }
            return try encoder.encode(Envelope(reboot: .init(build: build)))
        }
    }
}

// MARK: - HTTP & Shell WebSocket models

public struct ConnectionInfo: Codable, Equatable, Sendable {
    public let host: String?
    public let pushEnabled: Bool
    public let paired: Bool
    public let home: String?
    public let version: String?

    enum CodingKeys: String, CodingKey {
        case host
        case pushEnabled = "push_enabled"
        case paired, home, version
    }

    public init(host: String? = nil, pushEnabled: Bool = false, paired: Bool = false, home: String? = nil, version: String? = nil) {
        self.host = host
        self.pushEnabled = pushEnabled
        self.paired = paired
        self.home = home
        self.version = version
    }
}

public struct PairResponse: Codable, Equatable, Sendable {
    public let paired: Bool
    public let token: String?
}

public struct ShellCursor: Codable, Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let visible: Bool
}

public struct ShellFrame: Codable, Equatable, Sendable {
    public let cols: Int
    public let rows: Int
    public let history: Int
    public let alternate: Bool
    public let appCursor: Bool?
    public let cursor: ShellCursor?
    public let lines: [String]

    enum CodingKeys: String, CodingKey {
        case cols, rows, history, alternate, cursor, lines
        case appCursor = "app_cursor"
    }

    public init(cols: Int, rows: Int, history: Int = 0, alternate: Bool = false, appCursor: Bool? = nil, cursor: ShellCursor? = nil, lines: [String]) {
        self.cols = cols
        self.rows = rows
        self.history = history
        self.alternate = alternate
        self.appCursor = appCursor
        self.cursor = cursor
        self.lines = lines
    }
}

public enum ShellServerMessage: Sendable {
    case frame(ShellFrame)
    case opened(shellId: UInt64)
    case exited
    case err(code: String, msg: String)
    case unknown

    private struct Raw: Decodable {
        let frame: ShellFrame?
        let opened: Opened?
        let exited: Exited?
        let err: Err?

        struct Opened: Decodable { let shell_id: UInt64 }
        struct Exited: Decodable {}
        struct Err: Decodable { let code: String; let msg: String }
    }

    public static func decode(from data: Data) throws -> ShellServerMessage {
        let raw = try JSONDecoder().decode(Raw.self, from: data)
        if let f = raw.frame { return .frame(f) }
        if let o = raw.opened { return .opened(shellId: o.shell_id) }
        if raw.exited != nil { return .exited }
        if let e = raw.err { return .err(code: e.code, msg: e.msg) }
        return .unknown
    }
}

// MARK: - Formatting, sorting, and slash-command helpers (parity with webui/protocol.js)

public enum MarlinFormat {
    public enum MarkKind: String, Sendable {
        case paused, shell, running, approval, err, done, idle
    }

    public struct SessionMark: Equatable, Sendable {
        public let symbol: String
        public let kind: MarkKind
    }

    public struct SlashCommand: Identifiable, Equatable, Sendable {
        public let name: String
        public let usage: String
        public let desc: String
        public var id: String { name }
    }

    public static let slashCommands: [SlashCommand] = [
        .init(name: "/model", usage: " [name]", desc: "switch model or open the picker"),
        .init(name: "/sandbox", usage: " [on|off]", desc: "toggle the shell sandbox"),
        .init(name: "/permissions", usage: " [full|default]", desc: "full access or default approvals"),
        .init(name: "/compact", usage: "", desc: "compact the current context"),
        .init(name: "/autocompact", usage: " [300k|off|default]", desc: "when Claude Code compacts this session"),
        .init(name: "/runtime", usage: " [12h|off|default]", desc: "show or change this session's guest runtime limit"),
        .init(name: "/plan", usage: " [task|off|clear]", desc: "enter Plan mode or manage its execution todo"),
        .init(name: "/rename", usage: " <title>", desc: "rename this session"),
        .init(name: "/archive", usage: "", desc: "archive this session"),
        .init(name: "/new", usage: "", desc: "start a new session"),
        .init(name: "/interrupt", usage: "", desc: "interrupt the running turn"),
        .init(name: "/reboot", usage: " [--build]", desc: "restart Marlin; --build rebuilds it first"),
    ]

    public static func shortModel(_ model: String) -> String {
        var s = model.split(separator: "/").last.map(String.init) ?? ""
        if s.hasPrefix("claude-") {
            s.removeFirst("claude-".count)
        }
        // Trailing "-N-M" -> "-N.M"
        if let range = s.range(of: #"-(\d+)-(\d+)$"#, options: .regularExpression) {
            let suffix = String(s[range]).dropFirst() // "N-M"
            let parts = suffix.split(separator: "-")
            if parts.count == 2 {
                s.replaceSubrange(range, with: "-\(parts[0]).\(parts[1])")
            }
        }
        return s
    }

    public static func displayCwd(_ cwd: String, homeDir: String = "") -> String {
        guard !cwd.isEmpty else { return "" }
        if !homeDir.isEmpty {
            if cwd == homeDir { return "~" }
            if cwd.hasPrefix(homeDir + "/") {
                return "~" + cwd.dropFirst(homeDir.count)
            }
        }
        return cwd
    }

    public static func sessionCwd(_ session: SessionSummary) -> String {
        if let shellId = session.shellId, shellId != 0, let scwd = session.shellCwd, !scwd.isEmpty {
            return scwd
        }
        return session.cwd
    }

    public static func sessionMark(_ session: SessionSummary, unreadDone: Set<UInt64> = []) -> SessionMark {
        if let pause = session.pause, !pause.isEmpty, pause != "none" {
            return .init(symbol: "‖", kind: .paused)
        }
        if let shellId = session.shellId, shellId != 0 {
            return .init(symbol: "$", kind: .shell)
        }
        if session.state == "running" { return .init(symbol: "●", kind: .running) }
        if session.state == "awaiting_approval" { return .init(symbol: "!", kind: .approval) }
        if session.state == "err" { return .init(symbol: "×", kind: .err) }
        if unreadDone.contains(session.sid) { return .init(symbol: "✓", kind: .done) }
        return .init(symbol: "·", kind: .idle)
    }

    /// Insert or update `changed` preserving daemon ordering:
    /// roots descending by (createdAt, sid); children right after their parent ascending.
    public static func upsertSession(_ list: [SessionSummary], _ changed: SessionSummary) -> [SessionSummary] {
        var next = list
        if let idx = next.firstIndex(where: { $0.sid == changed.sid }) {
            next[idx] = changed
            return next
        }
        if let parentSid = changed.parentSid {
            let parentIdx = next.firstIndex(where: { $0.sid == parentSid })
            var at = parentIdx.map { $0 + 1 } ?? next.count
            while at < next.count && next[at].parentSid != nil {
                let sibling = next[at]
                if changed.createdAt < sibling.createdAt ||
                    (changed.createdAt == sibling.createdAt && changed.sid < sibling.sid)
                {
                    break
                }
                at += 1
            }
            next.insert(changed, at: at)
            return next
        }
        var at = next.count
        for (j, item) in next.enumerated() {
            if item.parentSid != nil { continue }
            if changed.createdAt > item.createdAt ||
                (changed.createdAt == item.createdAt && changed.sid > item.sid)
            {
                at = j
                break
            }
        }
        next.insert(changed, at: at)
        return next
    }

    public static func shellExitLabel(_ v: BlockBody.ShellTranscript) -> String {
        if v.lost {
            if let cmd = v.command, !cmd.isEmpty {
                return "ended when Marlin stopped · \(cmd) was running"
            }
            return "ended when Marlin stopped"
        }
        if let sig = v.signal { return "ended by signal \(sig)" }
        if let code = v.exitCode { return "exited \(code)" }
        return "exited"
    }

    public static func slashMatches(_ value: String) -> [SlashCommand] {
        guard value.hasPrefix("/"), !value.contains(" ") else { return [] }
        return slashCommands.filter { $0.name.hasPrefix(value) }
    }

    public static func parseSlashCommand(_ raw: String) -> (cmd: String, arg: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let space = trimmed.firstIndex(of: " ") else {
            return (trimmed, "")
        }
        let cmd = String(trimmed[..<space])
        let arg = String(trimmed[trimmed.index(after: space)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (cmd, arg)
    }
}
