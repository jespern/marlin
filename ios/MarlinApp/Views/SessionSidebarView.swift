import MarlinCore
import SwiftUI

struct SessionSidebarView: View {
    let hostStore: HostStore
    let sessionStore: SessionStore
    let onOpenHosts: () -> Void

    var body: some View {
        List(selection: Binding(
            get: { sessionStore.selectedSessionID },
            set: { sid in
                if let sid { sessionStore.selectSession(sid) }
            }
        )) {
            ForEach(sessionStore.sessions) { session in
                SessionRow(
                    session: session,
                    mark: MarlinFormat.sessionMark(session, unreadDone: sessionStore.unreadDone),
                    homeDir: sessionStore.homeDir,
                    isSelected: session.sid == sessionStore.selectedSessionID
                )
                .tag(session.sid)
                .listRowBackground(
                    session.sid == sessionStore.selectedSessionID
                        ? MarlinTheme.panel2
                        : MarlinTheme.bg
                )
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button("Archive", role: .destructive) {
                        Task { await sessionStore.archiveSession(session.sid) }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(MarlinTheme.bg)
        .navigationTitle(sessionStore.activeHost?.name ?? "Marlin")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: onOpenHosts) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(connectionDotColor)
                            .frame(width: 7, height: 7)
                        Text(sessionStore.activeHost?.name ?? "Hosts")
                            .font(.system(.caption, design: .monospaced).weight(.medium))
                            .foregroundStyle(MarlinTheme.fg)
                            .lineLimit(1)
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await sessionStore.createSession() }
                } label: {
                    Image(systemName: "plus")
                        .foregroundStyle(MarlinTheme.accent)
                }
                .disabled(sessionStore.phase != .connected)
                .accessibilityLabel("New Session")
            }
        }
    }

    private var connectionDotColor: Color {
        switch sessionStore.phase {
        case .connected: return MarlinTheme.green
        case .connecting: return MarlinTheme.yellow
        case .needsPairing: return MarlinTheme.yellow
        case .error: return MarlinTheme.red
        case .disconnected: return MarlinTheme.dim
        }
    }
}

private struct SessionRow: View {
    let session: SessionSummary
    let mark: MarlinFormat.SessionMark
    let homeDir: String
    let isSelected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if session.parentSid != nil {
                Text("└")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(MarlinTheme.dim)
                    .padding(.leading, 8)
            }

            Text(mark.symbol)
                .font(.system(.callout, design: .monospaced).weight(.bold))
                .foregroundStyle(MarlinTheme.markColor(mark.kind))
                .frame(width: 14, alignment: .center)

            VStack(alignment: .leading, spacing: 3) {
                Text(session.title.isEmpty ? "Untitled" : session.title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(MarlinTheme.fg)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if !session.model.isEmpty {
                        Text(MarlinFormat.shortModel(session.model))
                            .foregroundStyle(MarlinTheme.dim)
                    }
                    let cwd = MarlinFormat.displayCwd(MarlinFormat.sessionCwd(session), homeDir: homeDir)
                    if !cwd.isEmpty {
                        Text(cwd)
                            .foregroundStyle(MarlinTheme.dim.opacity(0.8))
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }
}
