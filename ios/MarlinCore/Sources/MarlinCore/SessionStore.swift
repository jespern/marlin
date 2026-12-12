import Foundation
import Observation

// MARK: - View-ready transcript items

public struct ToolInvocation: Identifiable, Equatable, Sendable {
    public let id: String
    public let callId: String
    public let name: String
    public let argsJson: String
    public var result: BlockBody.ToolResult?
    public let seq: UInt64

    public init(
        callId: String,
        name: String,
        argsJson: String,
        result: BlockBody.ToolResult? = nil,
        seq: UInt64
    ) {
        self.id = "\(seq)-\(callId)"
        self.callId = callId
        self.name = name
        self.argsJson = argsJson
        self.result = result
        self.seq = seq
    }

    public var isDone: Bool { result != nil }
    public var isError: Bool { result?.status == "err" || result?.status == "error" }

    /// Compact one-line summary of the tool arguments (file path, command, pattern, etc.).
    public var summary: String {
        guard let data = argsJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return argsJson.prefix(80).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let keys = ["command", "cmd", "path", "file_path", "file", "pattern", "query", "url", "description"]
        for key in keys {
            if let value = obj[key] as? String, !value.isEmpty {
                return value.split(whereSeparator: \.isNewline).first.map(String.init) ?? value
            }
        }
        return obj.keys.sorted().prefix(3).joined(separator: ", ")
    }
}

public enum TranscriptItem: Identifiable, Equatable, Sendable {
    case user(seq: UInt64, msg: BlockBody.UserMsg, isSteer: Bool)
    case assistant(seq: UInt64, text: String)
    case reasoning(seq: UInt64, text: String, commentary: Bool)
    case toolGroup(id: String, tools: [ToolInvocation])
    case systemNote(seq: UInt64, text: String)
    case compaction(seq: UInt64, summary: String)
    case shellTranscript(seq: UInt64, transcript: BlockBody.ShellTranscript)

    public var id: String {
        switch self {
        case let .user(seq, _, _): return "u-\(seq)"
        case let .assistant(seq, _): return "a-\(seq)"
        case let .reasoning(seq, _, _): return "r-\(seq)"
        case let .toolGroup(id, _): return "tg-\(id)"
        case let .systemNote(seq, _): return "s-\(seq)"
        case let .compaction(seq, _): return "c-\(seq)"
        case let .shellTranscript(seq, _): return "sh-\(seq)"
        }
    }
}

public struct StagedAttachment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let mime: String
    public let data: Data

    public init(id: UUID = UUID(), name: String, mime: String, data: Data) {
        self.id = id
        self.name = name
        self.mime = mime
        self.data = data
    }

    public func toUpload() -> AttachmentUpload {
        AttachmentUpload(name: name, mime: mime, dataBase64: data.base64EncodedString())
    }
}

public struct OptimisticInput: Identifiable, Equatable, Sendable {
    public let id: UInt64
    public let text: String
    public let attachmentCount: Int
}

public enum ConnectionPhase: Equatable, Sendable {
    case disconnected
    case connecting
    case needsPairing(hostName: String)
    case connected
    case error(String)
}

// MARK: - Session Store

@MainActor
@Observable
public final class SessionStore {
    public private(set) var phase: ConnectionPhase = .disconnected
    public private(set) var activeHost: HostConfig?
    public private(set) var activeURL: URL?
    public private(set) var connectionInfo: ConnectionInfo?
    public private(set) var homeDir: String = ""

    public private(set) var sessions: [SessionSummary] = []
    public private(set) var selectedSessionID: UInt64?
    public private(set) var unreadDone: Set<UInt64> = []
    public private(set) var models: [String] = []

    // Active session live state
    public private(set) var blocks: [DurableBlock] = []
    public private(set) var hasOlderHistory: Bool = false
    public private(set) var oldestSeq: UInt64?
    public private(set) var loadingOlderHistory: Bool = false

    public private(set) var liveAssistantText: String = ""
    public private(set) var liveReasoningText: String = ""
    public private(set) var liveCommentaryText: String = ""

    public private(set) var pendingApproval: ApprovalRequest?
    public private(set) var pendingQuestion: QuestionRequest?
    public private(set) var queuedInputs: [QueuedInput] = []
    public private(set) var optimisticInputs: [OptimisticInput] = []
    public private(set) var planItems: [PlanItem] = []

    public private(set) var bannerError: String?
    public private(set) var statusToast: String?
    public private(set) var blobCache: [String: Data] = [:]

    // Per-session composer state
    private struct DraftKey: Hashable {
        let host: String?
        let sid: UInt64
    }

    private var draftKey: DraftKey? {
        selectedSessionID.map { DraftKey(host: activeHost?.id, sid: $0) }
    }
    private var drafts: [DraftKey: String] = [:]
    private var stagedBySession: [DraftKey: [StagedAttachment]] = [:]
    private var revisions: [DraftKey: UInt64] = [:]
    private var transcriptRevision: UInt64 = 0

    private let hostStore: HostStore
    private let urlSession: URLSession
    private var client: MarlinClient?
    private var streamTask: Task<Void, Never>?
    private var answeringApproval: ApprovalRequest?
    private var answeringQuestion: QuestionRequest?
    private var nextRequestID: UInt64 = 1
    private var lastReplayEnded: Bool = false
    private var inFlightBlobs: Set<String> = []

    public init(hostStore: HostStore, urlSession: URLSession = .shared) {
        self.hostStore = hostStore
        self.urlSession = urlSession
    }

    public var currentClient: MarlinClient? { client }

    public var selectedSession: SessionSummary? {
        guard let sid = selectedSessionID else { return nil }
        return sessions.first(where: { $0.sid == sid })
    }

    public var currentDraft: String {
        get { draftKey.flatMap { drafts[$0] } ?? "" }
        set {
            guard let key = draftKey else { return }
            drafts[key] = newValue
            revisions[key, default: 0] &+= 1
        }
    }

    public var stagedAttachments: [StagedAttachment] {
        draftKey.flatMap { stagedBySession[$0] } ?? []
    }

    public func addStagedAttachment(_ item: StagedAttachment) {
        guard let key = draftKey else { return }
        var list = stagedBySession[key] ?? []
        guard list.count < 4 else { return }
        list.append(item)
        stagedBySession[key] = list
        revisions[key, default: 0] &+= 1
    }

    public func removeStagedAttachment(id: UUID) {
        guard let key = draftKey else { return }
        revisions[key, default: 0] &+= 1
        stagedBySession[key]?.removeAll(where: { $0.id == id })
    }

    public func dismissError() {
        bannerError = nil
    }

    // MARK: - Connection lifecycle

    public func connect(to host: HostConfig) {
        disconnect(resetHost: activeHost?.id != host.id)
        activeHost = host
        hostStore.activeHostID = host.id
        phase = .connecting
        bannerError = nil

        let candidates = host.candidateURLs
        guard !candidates.isEmpty else {
            phase = .error("No reachable URL configured for \(host.name)")
            return
        }

        let token = hostStore.token(for: host.id)
        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.probeAndStream(host: host, candidates: candidates, token: token)
        }
    }

    public func disconnect(resetHost: Bool = true) {
        streamTask?.cancel()
        streamTask = nil
        client = nil
        if resetHost {
            activeHost = nil
            activeURL = nil
            connectionInfo = nil
            sessions = []
            unreadDone.removeAll()
            models = []
            selectedSessionID = nil
            clearActiveTranscript()
        }
        phase = .disconnected
    }

    public func pair(code: String) async throws {
        guard let host = activeHost else {
            throw MarlinClientError.invalidURL
        }
        let targetURL = activeURL ?? host.primaryURL
        guard let targetURL else {
            throw MarlinClientError.invalidURL
        }
        let pairingClient = MarlinClient(baseURL: targetURL, token: nil, session: urlSession)
        let reply = try await pairingClient.pair(code: code.trimmingCharacters(in: .whitespacesAndNewlines))
        guard reply.paired else {
            throw MarlinClientError.badStatus(403, "Invalid or expired pairing code")
        }
        if let token = reply.token, !token.isEmpty {
            hostStore.setToken(token, for: host.id)
        }
        connect(to: host)
    }

    public func selectSession(_ sid: UInt64) {
        guard selectedSessionID != sid else { return }
        selectedSessionID = sid
        unreadDone.remove(sid)
        if let hostID = activeHost?.id {
            hostStore.setLastSession(sid, for: hostID)
        }
        clearActiveTranscript()
        restartEventStream()
    }

    // MARK: - User actions

    public func sendPrompt(text: String, immediate: Bool = false) async {
        guard let key = draftKey, let client else { return }
        let sid = key.sid
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let staged = stagedBySession[key] ?? []
        guard !trimmed.isEmpty || !staged.isEmpty else { return }

        revisions[key, default: 0] &+= 1
        let revision = revisions[key]
        drafts[key] = ""
        if trimmed.hasPrefix("/") && staged.isEmpty {
            await handleSlashCommand(trimmed, sid: sid)
            return
        }

        let reqID = allocRequestID()
        let uploads = staged.map { $0.toUpload() }
        stagedBySession[key] = []
        optimisticInputs.append(OptimisticInput(id: reqID, text: trimmed, attachmentCount: uploads.count))

        do {
            try await client.send(.input(
                sid: sid,
                text: trimmed,
                requestId: reqID,
                attachments: uploads,
                immediate: immediate
            ))
        } catch {
            optimisticInputs.removeAll(where: { $0.id == reqID })
            if revisions[key] == revision {
                drafts[key] = text
                stagedBySession[key] = staged
            }
            if draftKey == key { bannerError = error.localizedDescription }
        }
    }

    public func interrupt() async {
        guard let sid = selectedSessionID, let client else { return }
        do {
            try await client.send(.interrupt(sid: sid))
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func respondApproval(_ request: ApprovalRequest, decision: ApprovalDecision) async {
        guard pendingApproval == request, answeringApproval != request, let client else { return }
        answeringApproval = request
        defer { if answeringApproval == request { answeringApproval = nil } }
        do {
            guard case .ok = try await client.send(.approve(sid: request.sid, approvalId: request.approvalId, decision: decision)) else {
                throw MarlinClientError.decode("Missing reply acknowledgement")
            }
            if pendingApproval == request { pendingApproval = nil }
        } catch {
            if pendingApproval == request { bannerError = error.localizedDescription }
        }
    }

    public func respondQuestion(_ request: QuestionRequest, answer: String) async {
        guard pendingQuestion == request, answeringQuestion != request, let client else { return }
        answeringQuestion = request
        defer { if answeringQuestion == request { answeringQuestion = nil } }
        do {
            guard case .ok = try await client.send(.questionAnswer(sid: request.sid, questionId: request.questionId, answer: answer)) else {
                throw MarlinClientError.decode("Missing reply acknowledgement")
            }
            if pendingQuestion == request { pendingQuestion = nil }
        } catch {
            if pendingQuestion == request { bannerError = error.localizedDescription }
        }
    }

    public func unqueue(_ id: UInt64) async {
        guard let sid = selectedSessionID, let client else { return }
        let reqID = allocRequestID()
        do {
            try await client.send(.unqueue(sid: sid, id: id, requestId: reqID))
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func createSession(cwd: String? = nil, model: String? = nil) async {
        guard let client else { return }
        let directory = cwd ?? selectedSession?.cwd ?? homeDir
        let request = ClientMessage.sessionCreate(
            cwd: directory.isEmpty ? "/tmp" : directory,
            model: model ?? selectedSession?.model ?? ""
        )
        let origin = activeHost?.id
        let selection = selectedSessionID
        do {
            guard let reply = try await client.send(request), case .sessionCreated = reply else {
                throw MarlinClientError.decode("Missing session ID")
            }
            guard activeHost?.id == origin, selectedSessionID == selection else { return }
            applyMessage(reply)
        } catch {
            if activeHost?.id == origin { bannerError = error.localizedDescription }
        }
    }

    public func loadModels() async {
        guard let client else { return }
        let origin = activeHost?.id
        do {
            if let reply = try await client.send(.modelList), activeHost?.id == origin { applyMessage(reply) }
        } catch {
            if activeHost?.id == origin { bannerError = error.localizedDescription }
        }
    }

    public func archiveSession(_ sid: UInt64) async {
        guard let client else { return }
        do {
            try await client.send(.sessionArchive(sid: sid))
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func renameSession(_ sid: UInt64, title: String) async {
        guard let client else { return }
        do {
            try await client.send(.sessionRename(sid: sid, title: title))
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func setModel(_ model: String) async {
        guard let sid = selectedSessionID, let client else { return }
        do {
            try await client.send(.sessionSetModel(sid: sid, model: model))
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func loadOlderHistory() async {
        guard let sid = selectedSessionID,
              let before = oldestSeq,
              hasOlderHistory,
              !loadingOlderHistory,
              let client
        else { return }
        let revision = transcriptRevision
        loadingOlderHistory = true
        defer { if transcriptRevision == revision { loadingOlderHistory = false } }
        do {
            let page = try await client.historyPage(sid: sid, before: before)
            guard transcriptRevision == revision, oldestSeq == before else { return }
            prependBlocks(page.blocks)
            hasOlderHistory = page.hasOlder
            if let seq = page.oldestSeq {
                oldestSeq = seq
            }
        } catch {
            if transcriptRevision == revision { bannerError = error.localizedDescription }
        }
    }

    public func loadBlobIfNeeded(hash: String) async {
        guard blobCache[hash] == nil, !inFlightBlobs.contains(hash), let client else { return }
        inFlightBlobs.insert(hash)
        defer { inFlightBlobs.remove(hash) }
        if let (data, _) = try? await client.fetchBlob(hash: hash) {
            blobCache[hash] = data
        }
    }

    public func transcribe(audioData: Data, mimeType: String) async -> String? {
        guard let client else { return nil }
        do {
            return try await client.transcribeAudio(data: audioData, mimeType: mimeType)
        } catch {
            bannerError = error.localizedDescription
            return nil
        }
    }

    // MARK: - Transcript folding (tool calls paired with results, consecutive tools grouped)

    public var transcriptItems: [TranscriptItem] {
        Self.buildTranscriptItems(from: blocks)
    }

    public static func buildTranscriptItems(from blocks: [DurableBlock]) -> [TranscriptItem] {
        var resultsByCallID: [String: BlockBody.ToolResult] = [:]
        for block in blocks {
            if case let .toolResult(result) = block.body {
                resultsByCallID[result.callId] = result
            }
        }

        var items: [TranscriptItem] = []
        var pendingTools: [ToolInvocation] = []

        func flushTools() {
            guard !pendingTools.isEmpty else { return }
            items.append(.toolGroup(id: pendingTools[0].id, tools: pendingTools))
            pendingTools = []
        }

        for block in blocks {
            switch block.body {
            case let .userMsg(msg):
                if msg.synthetic { continue }
                flushTools()
                items.append(.user(seq: block.seq, msg: msg, isSteer: false))
            case let .steer(msg):
                flushTools()
                items.append(.user(seq: block.seq, msg: msg, isSteer: true))
            case let .assistantMsg(text):
                flushTools()
                items.append(.assistant(seq: block.seq, text: text))
            case let .reasoning(text, commentary):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                flushTools()
                items.append(.reasoning(seq: block.seq, text: text, commentary: commentary))
            case let .toolCall(callId, name, argsJson):
                pendingTools.append(ToolInvocation(
                    callId: callId,
                    name: name,
                    argsJson: argsJson,
                    result: resultsByCallID[callId],
                    seq: block.seq
                ))
            case .toolResult, .approval, .plan, .unknown:
                continue
            case let .systemNote(text):
                flushTools()
                items.append(.systemNote(seq: block.seq, text: text))
            case let .compaction(summary):
                flushTools()
                items.append(.compaction(seq: block.seq, summary: summary))
            case let .shellTranscript(transcript):
                flushTools()
                items.append(.shellTranscript(seq: block.seq, transcript: transcript))
            }
        }
        flushTools()
        return items
    }

    // MARK: - Message application (public for unit tests)

    public func applyMessage(_ msg: DaemonMessage) {
        switch msg {
        case let .sessions(list):
            sessions = list
            if let sid = selectedSessionID, let selected = list.first(where: { $0.sid == sid }) {
                clearResolvedPrompts(sid: sid, state: selected.state)
                return
            }
            let preferred = activeHost?.lastSessionID.flatMap { saved in
                list.first(where: { $0.sid == saved })?.sid
            }
            if let pick = preferred ?? list.first?.sid {
                selectSession(pick)
            } else if selectedSessionID != nil {
                selectedSessionID = nil
                clearActiveTranscript()
                restartEventStream()
            }

        case let .sessionCreated(sid):
            selectSession(sid)

        case let .sessionUpsert(updated):
            let previous = sessions.first(where: { $0.sid == updated.sid })
            if previous?.state == "running" && updated.state == "idle" && updated.sid != selectedSessionID {
                unreadDone.insert(updated.sid)
            }
            sessions = MarlinFormat.upsertSession(sessions, updated)
            clearResolvedPrompts(sid: updated.sid, state: updated.state)
            if selectedSessionID == nil { selectSession(updated.sid) }

        case let .sessionRemoved(sid):
            sessions.removeAll(where: { $0.sid == sid })
            unreadDone.remove(sid)
            if selectedSessionID == sid {
                if let next = sessions.first?.sid {
                    selectSession(next)
                } else {
                    selectedSessionID = nil
                    clearActiveTranscript()
                    restartEventStream()
                }
            }

        case let .block(sid, block):
            guard sid == selectedSessionID else { return }
            insertBlock(block)
            switch block.body {
            case .userMsg, .steer:
                if !optimisticInputs.isEmpty {
                    optimisticInputs.removeFirst()
                }
            case .assistantMsg:
                liveAssistantText = ""
            case .reasoning:
                liveReasoningText = ""
                liveCommentaryText = ""
            case let .plan(items):
                planItems = items
            case let .approval(callId, _):
                if pendingApproval?.callId == callId {
                    pendingApproval = nil
                }
            default:
                break
            }

        case let .delta(sid, text, replace):
            guard sid == selectedSessionID else { return }
            if replace { liveAssistantText = text } else { liveAssistantText += text }

        case let .reasoningDelta(sid, text, commentary, replace):
            guard sid == selectedSessionID else { return }
            if replace { liveReasoningText = ""; liveCommentaryText = "" }
            if commentary {
                liveCommentaryText += text
            } else {
                liveReasoningText += text
            }

        case let .state(sid, state, pause):
            if let idx = sessions.firstIndex(where: { $0.sid == sid }) {
                let wasRunning = sessions[idx].state == "running"
                sessions[idx].state = state
                sessions[idx].running = (state == "running")
                if let pause { sessions[idx].pause = pause }
                if wasRunning && state == "idle" && sid != selectedSessionID {
                    unreadDone.insert(sid)
                }
            }
            if sid == selectedSessionID && state != "running" {
                liveAssistantText = ""
                liveReasoningText = ""
                liveCommentaryText = ""
            }
            clearResolvedPrompts(sid: sid, state: state)

        case let .metadata(sid, used, limit):
            if let idx = sessions.firstIndex(where: { $0.sid == sid }) {
                sessions[idx].contextUsed = used
                sessions[idx].contextLimit = limit
            }

        case let .runtime(sid, ms):
            if let idx = sessions.firstIndex(where: { $0.sid == sid }) { sessions[idx].guestRuntimeMs = ms }

        case let .autocompact(sid, tokens):
            if let idx = sessions.firstIndex(where: { $0.sid == sid }) { sessions[idx].autocompactTokens = tokens }

        case let .approvalReq(req):
            guard req.sid == selectedSessionID else { return }
            pendingQuestion = nil
            pendingApproval = req

        case let .questionReq(req):
            guard req.sid == selectedSessionID else { return }
            pendingApproval = nil
            pendingQuestion = req

        case let .queued(sid, items):
            guard sid == selectedSessionID else { return }
            queuedInputs = items
            if !items.isEmpty && !optimisticInputs.isEmpty {
                optimisticInputs.removeAll()
            }

        case let .replayDone(sid, hasOlder, oldest):
            guard sid == selectedSessionID else { return }
            hasOlderHistory = hasOlder
            oldestSeq = oldest ?? blocks.first?.seq
            lastReplayEnded = true

        case let .historyPage(sid, hasOlder, oldest):
            guard sid == selectedSessionID else { return }
            hasOlderHistory = hasOlder
            if let oldest { oldestSeq = oldest }

        case let .models(list):
            models = list

        case let .err(err):
            bannerError = err.msg

        case .ok, .recap, .unknown:
            break
        }
    }

    // MARK: - Internal helpers

    private func probeAndStream(host: HostConfig, candidates: [URL], token: String?) async {
        var resolvedClient: MarlinClient?
        var resolvedInfo: ConnectionInfo?
        var lastError: Error?

        for url in candidates {
            if Task.isCancelled { return }
            let candidate = MarlinClient(baseURL: url, token: token, session: urlSession)
            do {
                let info = try await candidate.checkConnection()
                resolvedClient = candidate
                resolvedInfo = info
                break
            } catch {
                lastError = error
            }
        }

        guard let resolvedClient, let resolvedInfo else {
            phase = .error(lastError?.localizedDescription ?? "Could not reach \(host.name)")
            return
        }

        guard !Task.isCancelled else { return }
        self.client = resolvedClient
        self.activeURL = resolvedClient.baseURL
        self.connectionInfo = resolvedInfo
        self.homeDir = resolvedInfo.home ?? ""

        if !resolvedInfo.paired {
            phase = .needsPairing(hostName: resolvedInfo.host ?? host.name)
            return
        }

        phase = .connected
        if selectedSessionID == nil {
            selectedSessionID = host.lastSessionID
        }
        await runEventLoop(client: resolvedClient)
    }

    private func restartEventStream() {
        guard let client, phase == .connected else { return }
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.runEventLoop(client: client)
        }
    }

    private func runEventLoop(client: MarlinClient) async {
        var backoffNs: UInt64 = 500_000_000 // 0.5s
        while !Task.isCancelled {
            let sid = selectedSessionID ?? 0
            lastReplayEnded = false
            do {
                for try await message in client.eventsStream(sid: sid) {
                    if Task.isCancelled { return }
                    if phase != .connected { phase = .connected }
                    backoffNs = 500_000_000
                    applyMessage(message)
                }
            } catch MarlinClientError.unauthenticated {
                guard !Task.isCancelled else { return }
                if let hostID = activeHost?.id {
                    hostStore.setToken(nil, for: hostID)
                }
                phase = .needsPairing(hostName: connectionInfo?.host ?? activeHost?.name ?? "Marlin")
                return
            } catch is CancellationError {
                return
            } catch {
                bannerError = "Reconnecting… (\(error.localizedDescription))"
            }

            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: backoffNs)
            backoffNs = min(backoffNs * 2, 8_000_000_000)
        }
    }

    private func clearResolvedPrompts(sid: UInt64, state: String) {
        guard sid == selectedSessionID, state != "awaiting_approval" else { return }
        pendingApproval = nil
        pendingQuestion = nil
    }

    private func clearActiveTranscript() {
        transcriptRevision &+= 1
        loadingOlderHistory = false
        blocks = []
        hasOlderHistory = false
        oldestSeq = nil
        liveAssistantText = ""
        liveReasoningText = ""
        liveCommentaryText = ""
        pendingApproval = nil
        pendingQuestion = nil
        queuedInputs = []
        optimisticInputs = []
        planItems = []
    }

    private func insertBlock(_ block: DurableBlock) {
        if let existing = blocks.firstIndex(where: { $0.seq == block.seq }) {
            blocks[existing] = block
            return
        }
        if let last = blocks.last, block.seq > last.seq {
            blocks.append(block)
        } else {
            let idx = blocks.firstIndex(where: { $0.seq > block.seq }) ?? blocks.endIndex
            blocks.insert(block, at: idx)
        }
    }

    private func prependBlocks(_ incoming: [DurableBlock]) {
        for block in incoming {
            insertBlock(block)
        }
    }

    private func handleSlashCommand(_ raw: String, sid: UInt64) async {
        guard let client else { return }
        let (cmd, arg) = MarlinFormat.parseSlashCommand(raw)
        do {
            switch cmd {
            case "/new":
                await createSession()
            case "/interrupt":
                try await client.send(.interrupt(sid: sid))
            case "/archive":
                try await client.send(.sessionArchive(sid: sid))
            case "/rename":
                guard !arg.isEmpty else {
                    bannerError = "Usage: /rename <title>"
                    return
                }
                try await client.send(.sessionRename(sid: sid, title: arg))
            case "/model":
                guard !arg.isEmpty else {
                    bannerError = "Specify a model name or use the model picker"
                    return
                }
                try await client.send(.sessionSetModel(sid: sid, model: arg))
            case "/sandbox":
                let current = selectedSession?.sandbox ?? true
                let next: Bool = switch arg.lowercased() {
                case "on", "true", "1": true
                case "off", "false", "0": false
                default: !current
                }
                try await client.send(.sessionSetSandbox(sid: sid, enabled: next))
            case "/permissions":
                let mode = arg.isEmpty ? (selectedSession?.fullAccess == true ? "default" : "full") : arg
                guard mode == "default" || mode == "full" else {
                    bannerError = "Usage: /permissions full or /permissions default"
                    return
                }
                try await client.send(.sessionSetApprovals(sid: sid, fullAccess: mode == "full"))
            case "/runtime":
                if let reply = try await client.send(.sessionRuntime(sid: sid, value: arg.isEmpty ? nil : arg)) {
                    applyMessage(reply)
                }
            case "/autocompact":
                if let reply = try await client.send(.sessionAutocompact(sid: sid, value: arg.isEmpty ? nil : arg)) {
                    applyMessage(reply)
                }
            case "/compact":
                try await client.send(.sessionCompact(sid: sid, focus: arg.isEmpty ? nil : arg))
            case "/plan":
                switch arg.lowercased() {
                case "off":
                    try await client.send(.sessionSetPlanMode(sid: sid, enabled: false))
                case "clear":
                    try await client.send(.planClear(sid: sid))
                    planItems = []
                case "":
                    let next = !(selectedSession?.planMode ?? false)
                    try await client.send(.sessionSetPlanMode(sid: sid, enabled: next))
                default:
                    try await client.send(.sessionSetPlanMode(sid: sid, enabled: true))
                    let reqID = allocRequestID()
                    try await client.send(.input(sid: sid, text: arg, requestId: reqID))
                }
            case "/reboot":
                try await client.send(.reboot(build: arg.contains("--build")))
            default:
                // Forward unrecognized slash commands to the agent as normal input
                let reqID = allocRequestID()
                try await client.send(.input(sid: sid, text: raw, requestId: reqID))
            }
        } catch {
            bannerError = error.localizedDescription
        }
    }

    private func allocRequestID() -> UInt64 {
        let id = nextRequestID
        nextRequestID &+= 1
        return id
    }
}
