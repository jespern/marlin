import Foundation
import Network
import Observation

// MARK: - Bonjour LAN discovery (`_marlin._tcp`)

public struct BonjourPeer: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String?
    public let version: String
    public let user: String
    public let sessions: Int
    public let webPort: UInt16?
    public let webHost: String?

    public init(
        id: String,
        name: String,
        host: String? = nil,
        version: String = "",
        user: String = "",
        sessions: Int = 0,
        webPort: UInt16? = nil,
        webHost: String? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.version = version
        self.user = user
        self.sessions = sessions
        self.webPort = webPort
        self.webHost = webHost
    }

    /// Direct LAN HTTP URL when the daemon advertises a LAN-listening `web_port`
    /// and a resolvable `.local` host.
    public var lanURL: URL? {
        guard let port = webPort, port > 0, let rawHost = host, !rawHost.isEmpty else { return nil }
        let cleaned = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        return URL(string: "http://\(cleaned):\(port)")
    }

    /// Configured remote/public HTTPS URL when `web_host` is advertised in TXT.
    public var remoteURL: URL? {
        guard let wh = webHost, !wh.isEmpty else { return nil }
        if wh.hasPrefix("https://") || wh.hasPrefix("http://") {
            return URL(string: wh)
        }
        let cleaned = wh.hasSuffix(".") ? String(wh.dropLast()) : wh
        if cleaned.hasSuffix(".local"), let port = webPort, port > 0 {
            return URL(string: "http://\(cleaned):\(port)")
        }
        return URL(string: "https://\(cleaned)")
    }

    /// Best connectable URL for this Bonjour peer (prefers direct LAN when available).
    public var preferredURL: URL? {
        lanURL ?? remoteURL
    }

    public static func fromTXT(
        instanceName: String,
        host: String? = nil,
        txt: [String: String]
    ) -> BonjourPeer {
        let version = txt["v"] ?? ""
        let user = txt["user"] ?? ""
        let sessions = Int(txt["sessions"] ?? "") ?? 0
        let webPort = UInt16(txt["web_port"] ?? "")
        let webHost = txt["web_host"].flatMap { $0.isEmpty ? nil : $0 }
        let inferredHost: String? = host ?? {
            // `user@host` -> `host.local` fallback before NWConnection resolves target
            let bare = instanceName.split(separator: "@").last.map(String.init) ?? instanceName
            guard !bare.isEmpty else { return nil }
            return bare.contains(".") ? bare : "\(bare).local"
        }()
        return BonjourPeer(
            id: instanceName,
            name: instanceName,
            host: inferredHost,
            version: version,
            user: user,
            sessions: sessions,
            webPort: webPort,
            webHost: webHost
        )
    }

    /// Parse raw RFC 6763 length-prefixed TXT bytes (`[len]k=v...`).
    public static func parseTXTRecord(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        var i = data.startIndex
        while i < data.endIndex {
            let length = Int(data[i])
            i = data.index(after: i)
            guard length > 0, i + length <= data.endIndex else {
                if length == 0 { continue }
                break
            }
            let slice = data[i..<(i + length)]
            i += length
            guard let entry = String(data: slice, encoding: .utf8),
                  let eq = entry.firstIndex(of: "=")
            else { continue }
            let key = String(entry[..<eq])
            let val = String(entry[entry.index(after: eq)...])
            result[key] = val
        }
        return result
    }
}

@MainActor
@Observable
public final class BonjourDiscovery {
    public static let serviceType = "_marlin._tcp"

    public private(set) var peers: [BonjourPeer] = []
    public private(set) var stateText: String = "idle"

    private var browser: NWBrowser?

    public init() {}

    public func start() {
        stop()
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: Self.serviceType, domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)
        browser.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch newState {
                case .ready: self.stateText = "browsing LAN"
                case .failed(let err): self.stateText = "discovery error: \(err.localizedDescription)"
                case .waiting(let err): self.stateText = "waiting: \(err.localizedDescription)"
                case .cancelled: self.stateText = "stopped"
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let parsed: [BonjourPeer] = results.compactMap { result in
                guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                var dict: [String: String] = [:]
                if case let .bonjour(txt) = result.metadata {
                    for key in ["v", "user", "sessions", "web_port", "web_host"] {
                        if let val = txt[key] { dict[key] = val }
                    }
                }
                return BonjourPeer.fromTXT(instanceName: name, txt: dict)
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            Task { @MainActor [weak self] in
                self?.peers = parsed
            }
        }
        self.browser = browser
        browser.start(queue: DispatchQueue(label: "wtf.marlin.bonjour"))
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }
}
