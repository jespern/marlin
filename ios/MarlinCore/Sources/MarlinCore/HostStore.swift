import Foundation
import Observation

// MARK: - Host Configuration & Persistence

public struct HostConfig: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var bonjourInstance: String?
    public var lanURLString: String?
    public var remoteURLString: String?
    public var lastSessionID: UInt64?

    public init(
        id: String = UUID().uuidString,
        name: String,
        bonjourInstance: String? = nil,
        lanURLString: String? = nil,
        remoteURLString: String? = nil,
        lastSessionID: UInt64? = nil
    ) {
        self.id = id
        self.name = name
        self.bonjourInstance = bonjourInstance
        self.lanURLString = lanURLString
        self.remoteURLString = remoteURLString
        self.lastSessionID = lastSessionID
    }

    public var lanURL: URL? {
        lanURLString.flatMap(URL.init(string:))
    }

    public var remoteURL: URL? {
        remoteURLString.flatMap(URL.init(string:))
    }

    /// Ordered connection candidates: LAN first (lowest latency on local Wi-Fi),
    /// then configured remote/HTTPS URL, deduplicated.
    public var candidateURLs: [URL] {
        var urls: [URL] = []
        if let lan = lanURL {
            urls.append(lan)
        }
        if let remote = remoteURL, !urls.contains(remote) {
            urls.append(remote)
        }
        return urls
    }

    public var primaryURL: URL? {
        candidateURLs.first
    }

    public var subtitle: String {
        if let lan = lanURLString, let remote = remoteURLString, lan != remote {
            return "\(lan) · \(remote)"
        }
        return lanURLString ?? remoteURLString ?? "unconfigured"
    }
}

// MARK: - Device Token Store Abstraction

public protocol TokenStore: Sendable {
    func token(for hostID: String) -> String?
    func setToken(_ token: String?, for hostID: String)
}

public final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init(initial: [String: String] = [:]) {
        self.storage = initial
    }

    public func token(for hostID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[hostID]
    }

    public func setToken(_ token: String?, for hostID: String) {
        lock.lock()
        defer { lock.unlock() }
        if let token, !token.isEmpty {
            storage[hostID] = token
        } else {
            storage.removeValue(forKey: hostID)
        }
    }
}

// MARK: - Host Store

@MainActor
@Observable
public final class HostStore {
    private static let hostsKey = "marlin.ios.hosts.v1"
    private static let activeHostKey = "marlin.ios.activeHostID.v1"

    public private(set) var hosts: [HostConfig] = []
    public var activeHostID: String? {
        didSet {
            defaults.set(activeHostID, forKey: Self.activeHostKey)
        }
    }

    private let defaults: UserDefaults
    private let tokenStore: TokenStore

    public init(
        defaults: UserDefaults = .standard,
        tokenStore: TokenStore = InMemoryTokenStore()
    ) {
        self.defaults = defaults
        self.tokenStore = tokenStore
        if let data = defaults.data(forKey: Self.hostsKey),
           let decoded = try? JSONDecoder().decode([HostConfig].self, from: data)
        {
            self.hosts = decoded
        }
        self.activeHostID = defaults.string(forKey: Self.activeHostKey)
    }

    public var activeHost: HostConfig? {
        guard let activeHostID else { return hosts.first }
        return hosts.first(where: { $0.id == activeHostID }) ?? hosts.first
    }

    public func host(for id: String) -> HostConfig? {
        hosts.first(where: { $0.id == id })
    }

    public func token(for hostID: String) -> String? {
        tokenStore.token(for: hostID)
    }

    public func setToken(_ token: String?, for hostID: String) {
        tokenStore.setToken(token, for: hostID)
    }

    public func isPaired(_ hostID: String) -> Bool {
        guard let tok = tokenStore.token(for: hostID) else { return false }
        return !tok.isEmpty
    }

    @discardableResult
    public func upsertFromBonjour(_ peer: BonjourPeer) -> HostConfig {
        let lan = peer.lanURL?.absoluteString
        let remote = peer.remoteURL?.absoluteString
        if let idx = hosts.firstIndex(where: { existing in
            if existing.bonjourInstance == peer.id { return true }
            if let lan, existing.lanURLString == lan { return true }
            if let remote, existing.remoteURLString == remote { return true }
            return false
        }) {
            var updated = hosts[idx]
            updated.bonjourInstance = peer.id
            if let lan { updated.lanURLString = lan }
            if let remote { updated.remoteURLString = remote }
            hosts[idx] = updated
            save()
            return updated
        }

        let displayName = peer.name.split(separator: "@").last.map(String.init) ?? peer.name
        let created = HostConfig(
            id: "bonjour:\(peer.id)",
            name: displayName,
            bonjourInstance: peer.id,
            lanURLString: lan,
            remoteURLString: remote
        )
        hosts.append(created)
        save()
        return created
    }

    @discardableResult
    public func addManualHost(
        name: String,
        urlString: String,
        remoteURLString: String? = nil
    ) -> HostConfig? {
        guard let primary = Self.normalizeBaseURL(urlString) else { return nil }
        let secondary = remoteURLString.flatMap(Self.normalizeBaseURL)
        let isLocal = Self.looksLikeLocalURL(primary)
        let lan = isLocal ? primary : nil
        let remote = isLocal ? secondary : primary
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = URL(string: primary)?.host ?? primary

        let created = HostConfig(
            name: cleanName.isEmpty ? fallbackName : cleanName,
            lanURLString: lan,
            remoteURLString: remote
        )
        hosts.append(created)
        save()
        return created
    }

    public func updateHost(_ host: HostConfig) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
            save()
        }
    }

    public func setLastSession(_ sid: UInt64?, for hostID: String) {
        guard let idx = hosts.firstIndex(where: { $0.id == hostID }) else { return }
        if hosts[idx].lastSessionID == sid { return }
        hosts[idx].lastSessionID = sid
        save()
    }

    public func removeHost(id: String) {
        hosts.removeAll(where: { $0.id == id })
        tokenStore.setToken(nil, for: id)
        if activeHostID == id {
            activeHostID = hosts.first?.id
        }
        save()
    }

    public nonisolated static func normalizeBaseURL(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") {
            let scheme = looksLikeLocalHost(s) ? "http://" : "https://"
            s = scheme + s
        }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        guard let url = URL(string: s), let scheme = url.scheme,
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url.absoluteString
    }

    private nonisolated static func looksLikeLocalHost(_ hostPort: String) -> Bool {
        let bare = hostPort.split(separator: "/").first.map(String.init) ?? hostPort
        let host = bare.split(separator: ":").first.map(String.init) ?? bare
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        if host.hasPrefix("10.") || host.hasPrefix("192.168.") || host.hasPrefix("100.") {
            return true
        }
        return false
    }

    private nonisolated static func looksLikeLocalURL(_ urlString: String) -> Bool {
        guard let host = URL(string: urlString)?.host else { return false }
        return looksLikeLocalHost(host)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: Self.hostsKey)
        }
    }
}
