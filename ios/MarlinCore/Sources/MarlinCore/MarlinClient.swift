import Foundation

// MARK: - Errors

public enum MarlinClientError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL
    case unauthenticated
    case badStatus(Int, String)
    case network(String)
    case daemon(String)
    case decode(String)
    case shellClosed

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid Marlin host URL"
        case .unauthenticated: return "This device is not paired with Marlin"
        case let .badStatus(code, message):
            return message.isEmpty ? "HTTP \(code)" : message
        case let .network(message): return message
        case let .daemon(message): return message
        case let .decode(message): return "Protocol decode error: \(message)"
        case .shellClosed: return "Shell connection closed"
        }
    }
}

// MARK: - HTTP / SSE / WebSocket Client

public struct MarlinClient: Sendable {
    public let baseURL: URL
    public let token: String?
    private let session: URLSession

    public init(baseURL: URL, token: String? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    public func withToken(_ newToken: String?) -> MarlinClient {
        MarlinClient(baseURL: baseURL, token: newToken, session: session)
    }

    // MARK: - REST Endpoints

    public func checkConnection() async throws -> ConnectionInfo {
        let req = try makeRequest(path: "/connection")
        let (data, http) = try await perform(req)
        guard (200..<300).contains(http.statusCode) else {
            throw Self.statusError(http.statusCode, data)
        }
        do {
            return try JSONDecoder().decode(ConnectionInfo.self, from: data)
        } catch {
            throw MarlinClientError.decode(error.localizedDescription)
        }
    }

    public func pair(code: String) async throws -> PairResponse {
        struct PairRequest: Encodable { let code: String }
        var req = try makeRequest(path: "/pair", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(PairRequest(code: code))
        let (data, http) = try await perform(req)
        guard (200..<300).contains(http.statusCode) else {
            throw Self.statusError(http.statusCode, data)
        }
        do {
            return try JSONDecoder().decode(PairResponse.self, from: data)
        } catch {
            throw MarlinClientError.decode(error.localizedDescription)
        }
    }

    @discardableResult
    public func send(_ message: ClientMessage) async throws -> DaemonMessage? {
        var req = try makeRequest(path: "/send", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try message.encode()
        let (data, http) = try await perform(req)
        if http.statusCode == 401 {
            throw MarlinClientError.unauthenticated
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.statusError(http.statusCode, data)
        }
        guard !data.isEmpty else { return nil }
        let message = try DaemonMessage.decode(from: data)
        if case let .err(error) = message { throw MarlinClientError.daemon(error.msg) }
        return message
    }

    public func fetchBlob(hash: String) async throws -> (data: Data, mimeType: String?) {
        let req = try makeRequest(
            path: "/blob",
            query: [URLQueryItem(name: "hash", value: hash)]
        )
        let (data, http) = try await perform(req)
        if http.statusCode == 401 {
            throw MarlinClientError.unauthenticated
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.statusError(http.statusCode, data)
        }
        return (data, http.value(forHTTPHeaderField: "Content-Type"))
    }

    public func transcribeAudio(data: Data, mimeType: String) async throws -> String {
        struct Reply: Decodable { let text: String }
        var req = try makeRequest(path: "/transcribe", method: "POST")
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 120
        let (replyData, http) = try await perform(req)
        if http.statusCode == 401 {
            throw MarlinClientError.unauthenticated
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.statusError(http.statusCode, replyData)
        }
        do {
            return try JSONDecoder().decode(Reply.self, from: replyData).text
        } catch {
            throw MarlinClientError.decode(error.localizedDescription)
        }
    }

    // MARK: - SSE Streams (/events & /history)

    public func eventsStream(sid: UInt64) -> AsyncThrowingStream<DaemonMessage, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var req = try self.makeRequest(
                        path: "/events",
                        query: [URLQueryItem(name: "sid", value: String(sid))]
                    )
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    req.timeoutInterval = TimeInterval.infinity

                    let (bytes, response) = try await self.session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw MarlinClientError.network("Non-HTTP response")
                    }
                    if http.statusCode == 401 {
                        throw MarlinClientError.unauthenticated
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        throw MarlinClientError.badStatus(http.statusCode, "SSE stream rejected")
                    }

                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard let payload = Self.parseSSEDataLine(line) else { continue }
                        if let msg = try? DaemonMessage.decode(from: payload) {
                            continuation.yield(msg)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func historyPage(
        sid: UInt64,
        before: UInt64
    ) async throws -> (blocks: [DurableBlock], hasOlder: Bool, oldestSeq: UInt64?) {
        var req = try makeRequest(
            path: "/history",
            query: [
                URLQueryItem(name: "sid", value: String(sid)),
                URLQueryItem(name: "before", value: String(before)),
            ]
        )
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (data, http) = try await perform(req)
        if http.statusCode == 401 {
            throw MarlinClientError.unauthenticated
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.statusError(http.statusCode, data)
        }

        var blocks: [DurableBlock] = []
        var hasOlder = false
        var oldestSeq: UInt64?
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            guard let payload = Self.parseSSEDataLine(String(line)),
                  let msg = try? DaemonMessage.decode(from: payload)
            else { continue }
            switch msg {
            case let .block(_, block):
                blocks.append(block)
            case let .historyPage(_, older, seq), let .replayDone(_, older, seq):
                hasOlder = older
                oldestSeq = seq
            default:
                break
            }
        }
        return (blocks, hasOlder, oldestSeq)
    }

    // MARK: - Live Shell WebSocket (/shell)

    public func openShell(
        sid: UInt64? = nil,
        shellId: UInt64? = nil,
        command: String? = nil,
        cols: Int,
        rows: Int
    ) throws -> ShellConnection {
        var query: [URLQueryItem] = [
            URLQueryItem(name: "cols", value: String(max(10, cols))),
            URLQueryItem(name: "rows", value: String(max(4, rows))),
        ]
        if let shellId, shellId != 0 {
            query.append(URLQueryItem(name: "shell_id", value: String(shellId)))
        } else if let sid {
            query.append(URLQueryItem(name: "sid", value: String(sid)))
            if let command, !command.isEmpty {
                query.append(URLQueryItem(name: "command", value: command))
            }
        } else {
            throw MarlinClientError.invalidURL
        }

        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw MarlinClientError.invalidURL
        }
        comps.scheme = (comps.scheme == "https") ? "wss" : "ws"
        comps.path = Self.joinPath(comps.path, "/shell")
        comps.queryItems = query
        guard let wsURL = comps.url else {
            throw MarlinClientError.invalidURL
        }

        var req = URLRequest(url: wsURL)
        if let token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let task = session.webSocketTask(with: req)
        return ShellConnection(task: task)
    }

    // MARK: - Helpers

    public static func parseSSEDataLine(_ line: String) -> Data? {
        guard line.hasPrefix("data:") else { return nil }
        var body = line.dropFirst(5)
        if body.first == " " {
            body = body.dropFirst()
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Data(trimmed.utf8)
    }

    private func makeRequest(
        path: String,
        query: [URLQueryItem] = [],
        method: String = "GET"
    ) throws -> URLRequest {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw MarlinClientError.invalidURL
        }
        comps.path = Self.joinPath(comps.path, path)
        if !query.isEmpty {
            comps.queryItems = query
        }
        guard let url = comps.url else {
            throw MarlinClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw MarlinClientError.network("Non-HTTP response")
            }
            return (data, http)
        } catch let err as MarlinClientError {
            throw err
        } catch {
            throw MarlinClientError.network(error.localizedDescription)
        }
    }

    private static func joinPath(_ base: String, _ suffix: String) -> String {
        let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        let trimmedSuffix = suffix.hasPrefix("/") ? suffix : "/" + suffix
        return trimmedBase + trimmedSuffix
    }

    private static func statusError(_ code: Int, _ data: Data) -> MarlinClientError {
        if code == 401 { return .unauthenticated }
        if let msg = try? DaemonMessage.decode(from: data), case let .err(err) = msg {
            return .badStatus(code, err.msg)
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return .badStatus(code, text)
    }
}

// MARK: - Live Shell WebSocket Connection

public final class ShellConnection: @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    public init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    public func start() -> AsyncThrowingStream<ShellServerMessage, Error> {
        task.resume()
        let wsTask = self.task
        return AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    while !Task.isCancelled {
                        let message = try await wsTask.receive()
                        let data: Data
                        switch message {
                        case let .string(text):
                            data = Data(text.utf8)
                        case let .data(raw):
                            data = raw
                        @unknown default:
                            continue
                        }
                        if let parsed = try? ShellServerMessage.decode(from: data) {
                            continuation.yield(parsed)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                reader.cancel()
                wsTask.cancel(with: .goingAway, reason: nil)
            }
        }
    }

    public func sendInput(_ text: String) async throws {
        struct Payload: Encodable { let input: String }
        let data = try JSONEncoder().encode(Payload(input: text))
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await task.send(.string(str))
    }

    public func resize(cols: Int, rows: Int) async throws {
        struct Size: Encodable { let cols: Int; let rows: Int }
        struct Payload: Encodable { let resize: Size }
        let data = try JSONEncoder().encode(Payload(resize: .init(cols: max(10, cols), rows: max(4, rows))))
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await task.send(.string(str))
    }

    public func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}
