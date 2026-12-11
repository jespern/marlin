import Foundation
import Testing
@testable import MarlinCore

@Suite("Bonjour & HostStore")
struct BonjourHostStoreTests {
    @Test("Parses RFC 6763 length-prefixed TXT records and resolves LAN/remote URLs")
    func txtParsingAndURLs() {
        let entries = ["v=0.3.1", "user=jesper", "sessions=4", "web_port=7373", "web_host=marlin.example.com"]
        var raw = Data()
        for entry in entries {
            let bytes = Data(entry.utf8)
            raw.append(UInt8(bytes.count))
            raw.append(bytes)
        }
        let dict = BonjourPeer.parseTXTRecord(raw)
        #expect(dict["v"] == "0.3.1")
        #expect(dict["web_port"] == "7373")
        #expect(dict["web_host"] == "marlin.example.com")

        let peer = BonjourPeer.fromTXT(instanceName: "jesper@victory", txt: dict)
        #expect(peer.sessions == 4)
        #expect(peer.lanURL?.absoluteString == "http://victory.local:7373")
        #expect(peer.remoteURL?.absoluteString == "https://marlin.example.com")
        #expect(peer.preferredURL == peer.lanURL)
    }

    @Test("HostStore merges Bonjour updates without wiping existing remote URL or token")
    @MainActor
    func hostStoreMergeAndPersistence() {
        let suite = "marlin.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let tokens = InMemoryTokenStore()
        let store = HostStore(defaults: defaults, tokenStore: tokens)

        let peer1 = BonjourPeer.fromTXT(
            instanceName: "jesper@victory",
            txt: ["web_port": "7373", "web_host": "marlin.example.com"]
        )
        let saved = store.upsertFromBonjour(peer1)
        store.setToken("secret-token", for: saved.id)

        // Later advertisement without web_host keeps previously known remote URL
        let peer2 = BonjourPeer.fromTXT(
            instanceName: "jesper@victory",
            txt: ["web_port": "7474"]
        )
        let merged = store.upsertFromBonjour(peer2)
        #expect(store.hosts.count == 1)
        #expect(merged.id == saved.id)
        #expect(merged.lanURLString == "http://victory.local:7474")
        #expect(merged.remoteURLString == "https://marlin.example.com")
        #expect(store.token(for: merged.id) == "secret-token")
    }

    @Test("normalizeBaseURL picks http for local hosts and https for public domains")
    func urlNormalization() {
        #expect(HostStore.normalizeBaseURL("victory.local:7373/") == "http://victory.local:7373")
        #expect(HostStore.normalizeBaseURL("marlin.example.com/") == "https://marlin.example.com")
        #expect(HostStore.normalizeBaseURL("http://192.168.1.10:8080") == "http://192.168.1.10:8080")
        #expect(HostStore.normalizeBaseURL("   ") == nil)
    }
}
