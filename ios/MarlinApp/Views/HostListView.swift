import MarlinCore
import SwiftUI

struct HostListView: View {
    let hostStore: HostStore
    let sessionStore: SessionStore
    let discovery: BonjourDiscovery

    @Environment(\.dismiss) private var dismiss
    @State private var showAddManual = false
    @State private var manualName = ""
    @State private var manualURL = ""
    @State private var manualRemoteURL = ""
    @State private var manualError: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if discovery.peers.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(MarlinTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Scanning local network (_marlin._tcp)…")
                                    .font(.subheadline)
                                    .foregroundStyle(MarlinTheme.fg)
                                Text(discovery.stateText)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(MarlinTheme.dim)
                            }
                        }
                        .listRowBackground(MarlinTheme.panel)
                    } else {
                        ForEach(discovery.peers) { peer in
                            Button {
                                connectToPeer(peer)
                            } label: {
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(peer.preferredURL != nil ? MarlinTheme.green : MarlinTheme.yellow)
                                        .frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.name)
                                            .font(.system(.body, design: .monospaced).weight(.medium))
                                            .foregroundStyle(MarlinTheme.fg)
                                        if let url = peer.preferredURL {
                                            Text(url.absoluteString)
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(MarlinTheme.dim)
                                        } else {
                                            Text("Web bridge not enabled on LAN — run /web enable")
                                                .font(.caption2)
                                                .foregroundStyle(MarlinTheme.yellow)
                                        }
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 2) {
                                        Text("\(peer.sessions)s")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(MarlinTheme.accent)
                                        if !peer.version.isEmpty {
                                            Text("v\(peer.version)")
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(MarlinTheme.dim)
                                        }
                                    }
                                }
                            }
                            .disabled(peer.preferredURL == nil)
                            .listRowBackground(MarlinTheme.panel)
                        }
                    }
                } header: {
                    Text("Nearby Macs (Bonjour)")
                        .foregroundStyle(MarlinTheme.dim)
                }

                if !hostStore.hosts.isEmpty {
                    Section {
                        ForEach(hostStore.hosts) { host in
                            Button {
                                sessionStore.connect(to: host)
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: hostStore.isPaired(host.id) ? "lock.fill" : "lock.open")
                                        .font(.caption)
                                        .foregroundStyle(
                                            hostStore.isPaired(host.id) ? MarlinTheme.green : MarlinTheme.dim
                                        )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(host.name)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(MarlinTheme.fg)
                                        Text(host.subtitle)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(MarlinTheme.dim)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if sessionStore.activeHost?.id == host.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(MarlinTheme.accent)
                                    }
                                }
                            }
                            .listRowBackground(MarlinTheme.panel)
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                let host = hostStore.hosts[idx]
                                if sessionStore.activeHost?.id == host.id {
                                    sessionStore.disconnect()
                                }
                                hostStore.removeHost(id: host.id)
                            }
                        }
                    } header: {
                        Text("Saved Hosts")
                            .foregroundStyle(MarlinTheme.dim)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(MarlinTheme.bg)
            .navigationTitle("Marlin Hosts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        manualName = ""
                        manualURL = ""
                        manualRemoteURL = ""
                        manualError = nil
                        showAddManual = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showAddManual) {
                addManualSheet
            }
        }
    }

    private func connectToPeer(_ peer: BonjourPeer) {
        let host = hostStore.upsertFromBonjour(peer)
        sessionStore.connect(to: host)
        dismiss()
    }

    private var addManualSheet: some View {
        NavigationStack {
            Form {
                Section("Host") {
                    TextField("Name (e.g. victory)", text: $manualName)
                        .autocorrectionDisabled()
                    TextField("URL (e.g. victory.local:7373 or marlin.example.com)", text: $manualURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Optional fallback remote URL", text: $manualRemoteURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .listRowBackground(MarlinTheme.panel)

                if let manualError {
                    Text(manualError)
                        .font(.caption)
                        .foregroundStyle(MarlinTheme.red)
                        .listRowBackground(MarlinTheme.panel)
                }
            }
            .scrollContentBackground(.hidden)
            .background(MarlinTheme.bg)
            .navigationTitle("Add Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showAddManual = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        let remote = manualRemoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard let host = hostStore.addManualHost(
                            name: manualName,
                            urlString: manualURL,
                            remoteURLString: remote.isEmpty ? nil : remote
                        ) else {
                            manualError = "Enter a valid hostname or URL."
                            return
                        }
                        showAddManual = false
                        sessionStore.connect(to: host)
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct PairingView: View {
    let hostName: String
    let sessionStore: SessionStore

    @State private var code = ""
    @State private var submitting = false
    @State private var errorMessage: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.shield")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(MarlinTheme.accent)

            VStack(spacing: 6) {
                Text("Pair with \(hostName)")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(MarlinTheme.fg)
                Text("Run /web pair in Marlin on \(hostName) and enter the 6-digit code.")
                    .font(.subheadline)
                    .foregroundStyle(MarlinTheme.dim)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }

            TextField("000000", text: $code)
                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                .multilineTextAlignment(.center)
                .keyboardType(.numberPad)
                .focused($focused)
                .padding(.vertical, 12)
                .frame(maxWidth: 220)
                .background(MarlinTheme.panel)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(MarlinTheme.line, lineWidth: 1)
                )
                .onChange(of: code) { _, newValue in
                    let digits = newValue.filter(\.isNumber)
                    if digits != newValue { code = String(digits.prefix(6)) }
                    if digits.count == 6 && !submitting {
                        submit()
                    }
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(MarlinTheme.red)
            }

            Button {
                submit()
            } label: {
                if submitting {
                    ProgressView()
                        .tint(MarlinTheme.bg)
                        .frame(minWidth: 120)
                } else {
                    Text("Pair Device")
                        .fontWeight(.semibold)
                        .frame(minWidth: 120)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(MarlinTheme.accent)
            .foregroundStyle(MarlinTheme.bg)
            .disabled(code.count < 6 || submitting)
        }
        .padding(24)
        .onAppear { focused = true }
    }

    private func submit() {
        submitting = true
        errorMessage = nil
        let submitted = code
        Task {
            do {
                try await sessionStore.pair(code: submitted)
            } catch {
                errorMessage = error.localizedDescription
            }
            submitting = false
        }
    }
}
