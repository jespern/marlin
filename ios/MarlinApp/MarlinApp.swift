import MarlinCore
import SwiftUI

@main
struct MarlinApp: App {
    @State private var hostStore: HostStore
    @State private var sessionStore: SessionStore
    @State private var discovery = BonjourDiscovery()
    @State private var showHostsSheet = false
    @State private var showShellSheet = false

    init() {
        let hosts = HostStore(tokenStore: KeychainTokenStore())
        _hostStore = State(initialValue: hosts)
        _sessionStore = State(initialValue: SessionStore(hostStore: hosts))
    }

    var body: some Scene {
        WindowGroup {
            RootWorkspaceView(
                hostStore: hostStore,
                sessionStore: sessionStore,
                discovery: discovery,
                showHostsSheet: $showHostsSheet,
                showShellSheet: $showShellSheet
            )
            .preferredColorScheme(.dark)
            .tint(MarlinTheme.accent)
            .onAppear {
                discovery.start()
                if let host = hostStore.activeHost, sessionStore.phase == .disconnected {
                    sessionStore.connect(to: host)
                } else if hostStore.hosts.isEmpty {
                    showHostsSheet = true
                }
            }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Session") {
                    Task { await sessionStore.createSession() }
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("Switch Host…") {
                    showHostsSheet = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Open Live Shell") {
                    if sessionStore.selectedSessionID != nil {
                        showShellSheet = true
                    }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("Interrupt Turn") {
                    Task { await sessionStore.interrupt() }
                }
                .keyboardShortcut(".", modifiers: .command)
            }

            CommandMenu("Sessions") {
                ForEach(Array(sessionStore.sessions.prefix(9).enumerated()), id: \.element.sid) { index, session in
                    Button(session.title.isEmpty ? "Session \(index + 1)" : session.title) {
                        sessionStore.selectSession(session.sid)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
        }
    }
}

struct RootWorkspaceView: View {
    let hostStore: HostStore
    let sessionStore: SessionStore
    let discovery: BonjourDiscovery
    @Binding var showHostsSheet: Bool
    @Binding var showShellSheet: Bool

    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showModelPicker = false
    @State private var showRenameAlert = false
    @State private var renameDraft = ""

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SessionSidebarView(
                hostStore: hostStore,
                sessionStore: sessionStore,
                onOpenHosts: { showHostsSheet = true }
            )
        } detail: {
            detailContent
        }
        .navigationSplitViewStyle(.balanced)
        .background(MarlinTheme.bg.ignoresSafeArea())
        .sheet(isPresented: $showHostsSheet) {
            HostListView(
                hostStore: hostStore,
                sessionStore: sessionStore,
                discovery: discovery
            )
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showShellSheet) {
            if let sid = sessionStore.selectedSessionID, let client = sessionStore.currentClient {
                ShellView(
                    client: client,
                    sid: sid,
                    shellId: sessionStore.selectedSession?.shellId,
                    sessionTitle: sessionStore.selectedSession?.title ?? "shell"
                )
                .preferredColorScheme(.dark)
            }
        }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet(sessionStore: sessionStore)
                .preferredColorScheme(.dark)
        }
        .alert("Rename Session", isPresented: $showRenameAlert) {
            TextField("Title", text: $renameDraft)
            Button("Save") {
                if let sid = sessionStore.selectedSessionID {
                    let title = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !title.isEmpty {
                        Task { await sessionStore.renameSession(sid, title: title) }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        ZStack {
            MarlinTheme.bg.ignoresSafeArea()

            switch sessionStore.phase {
            case .disconnected:
                emptyState(
                    icon: "network",
                    title: "No Host Connected",
                    subtitle: "Pick a Marlin host discovered on your LAN or add a remote URL.",
                    actionTitle: "Choose Host",
                    action: { showHostsSheet = true }
                )

            case .connecting:
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(MarlinTheme.accent)
                    Text("Connecting to \(sessionStore.activeHost?.name ?? "Marlin")…")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(MarlinTheme.dim)
                }

            case let .needsPairing(hostName):
                PairingView(hostName: hostName, sessionStore: sessionStore)

            case let .error(message):
                emptyState(
                    icon: "exclamationmark.triangle",
                    title: "Connection Failed",
                    subtitle: message,
                    actionTitle: "Retry",
                    action: {
                        if let host = sessionStore.activeHost {
                            sessionStore.connect(to: host)
                        } else {
                            showHostsSheet = true
                        }
                    }
                )

            case .connected:
                if let session = sessionStore.selectedSession {
                    VStack(spacing: 0) {
                        if let err = sessionStore.bannerError {
                            ErrorBanner(message: err) { sessionStore.dismissError() }
                        }

                        if !sessionStore.planItems.isEmpty {
                            PlanBarView(items: sessionStore.planItems)
                        }

                        TranscriptView(sessionStore: sessionStore)

                        if let approval = sessionStore.pendingApproval {
                            ApprovalCardView(approval: approval) { decision in
                                Task { await sessionStore.respondApproval(approval, decision: decision) }
                            }
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                        }

                        if let question = sessionStore.pendingQuestion {
                            QuestionCardView(question: question) { answer in
                                Task { await sessionStore.respondQuestion(question, answer: answer) }
                            }
                            .id(question.questionId)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                        }

                        ComposerView(
                            sessionStore: sessionStore,
                            onOpenModelPicker: { showModelPicker = true }
                        )
                    }
                    .navigationTitle(session.title.isEmpty ? "Marlin" : session.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .principal) {
                            VStack(spacing: 1) {
                                Text(session.title.isEmpty ? "Untitled" : session.title)
                                    .font(.system(.subheadline, design: .default).weight(.semibold))
                                    .foregroundStyle(MarlinTheme.fg)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    if !session.model.isEmpty {
                                        Text(MarlinFormat.shortModel(session.model))
                                            .foregroundStyle(MarlinTheme.accent)
                                    }
                                    let cwd = MarlinFormat.displayCwd(
                                        MarlinFormat.sessionCwd(session),
                                        homeDir: sessionStore.homeDir
                                    )
                                    if !cwd.isEmpty {
                                        Text("· \(cwd)")
                                            .foregroundStyle(MarlinTheme.dim)
                                    }
                                }
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                            }
                        }

                        ToolbarItemGroup(placement: .topBarTrailing) {
                            Button {
                                showShellSheet = true
                            } label: {
                                Text("$")
                                    .font(.system(.callout, design: .monospaced).weight(.bold))
                                    .foregroundStyle(
                                        (session.shellId ?? 0) != 0 ? MarlinTheme.blue : MarlinTheme.fg
                                    )
                            }
                            .accessibilityLabel("Live Shell")

                            Menu {
                                Button("Switch Model…") { showModelPicker = true }
                                Button("Rename Session…") {
                                    renameDraft = session.title
                                    showRenameAlert = true
                                }
                                Button(session.sandbox == false ? "Enable Sandbox" : "Disable Sandbox") {
                                    Task { await sessionStore.sendPrompt(text: "/sandbox") }
                                }
                                Button(session.fullAccess == true ? "Default Approvals" : "Full Access") {
                                    Task { await sessionStore.sendPrompt(text: "/permissions") }
                                }
                                Button("Compact Context") {
                                    Task { await sessionStore.sendPrompt(text: "/compact") }
                                }
                                Divider()
                                Button("Hosts…") { showHostsSheet = true }
                                Button("Archive Session", role: .destructive) {
                                    Task { await sessionStore.archiveSession(session.sid) }
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .foregroundStyle(MarlinTheme.dim)
                            }
                        }
                    }
                } else {
                    emptyState(
                        icon: "terminal",
                        title: "No Active Session",
                        subtitle: "Start a new session on \(sessionStore.activeHost?.name ?? "this host").",
                        actionTitle: "New Session",
                        action: { Task { await sessionStore.createSession() } }
                    )
                }
            }
        }
    }

    private func emptyState(
        icon: String,
        title: String,
        subtitle: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(MarlinTheme.dim)
            Text(title)
                .font(.headline)
                .foregroundStyle(MarlinTheme.fg)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(MarlinTheme.dim)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button(actionTitle, action: action)
                .buttonStyle(.borderedProminent)
                .tint(MarlinTheme.accent)
                .foregroundStyle(MarlinTheme.bg)
        }
        .padding(24)
    }
}

private struct ErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(MarlinTheme.red)
            Text(message)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(MarlinTheme.fg)
                .lineLimit(2)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(MarlinTheme.dim)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(MarlinTheme.delBg)
        .overlay(alignment: .bottom) {
            Divider().background(MarlinTheme.red.opacity(0.4))
        }
    }
}

private struct PlanBarView: View {
    let items: [PlanItem]
    @State private var expanded = false

    private var doneCount: Int {
        items.filter { $0.status == "done" || $0.status == "completed" }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("PLAN")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(MarlinTheme.accent)
                    Text("\(doneCount)/\(items.count)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MarlinTheme.dim)
                    if let current = items.first(where: { $0.status == "in_progress" }) {
                        Text(current.content)
                            .font(.caption)
                            .foregroundStyle(MarlinTheme.fg)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(MarlinTheme.dim)
                }
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(items) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Text(symbol(for: item.status))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(color(for: item.status))
                            Text(item.content)
                                .font(.caption)
                                .foregroundStyle(item.status == "done" ? MarlinTheme.dim : MarlinTheme.fg)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(MarlinTheme.panel)
        .overlay(alignment: .bottom) {
            Divider().background(MarlinTheme.line)
        }
    }

    private func symbol(for status: String) -> String {
        switch status {
        case "done", "completed": return "✓"
        case "in_progress": return "●"
        case "failed": return "×"
        default: return "·"
        }
    }

    private func color(for status: String) -> Color {
        switch status {
        case "done", "completed": return MarlinTheme.green
        case "in_progress": return MarlinTheme.accent
        case "failed": return MarlinTheme.red
        default: return MarlinTheme.dim
        }
    }
}

private struct ModelPickerSheet: View {
    let sessionStore: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return sessionStore.models }
        return sessionStore.models.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered, id: \.self) { model in
                    Button {
                        Task { await sessionStore.setModel(model) }
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(MarlinFormat.shortModel(model))
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(MarlinTheme.fg)
                                Text(model)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(MarlinTheme.dim)
                            }
                            Spacer()
                            if sessionStore.selectedSession?.model == model {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(MarlinTheme.accent)
                            }
                        }
                    }
                    .listRowBackground(MarlinTheme.panel)
                }
            }
            .scrollContentBackground(.hidden)
            .background(MarlinTheme.bg)
            .searchable(text: $query, prompt: "Filter models")
            .task { await sessionStore.loadModels() }
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}
