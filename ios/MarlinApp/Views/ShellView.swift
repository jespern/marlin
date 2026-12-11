import MarlinCore
import SwiftUI

/// Live `!!` shell over Marlin's `/shell` WebSocket SGR frame stream.
struct ShellView: View {
    let client: MarlinClient
    let sid: UInt64
    let shellId: UInt64?
    let sessionTitle: String

    @Environment(\.dismiss) private var dismiss
    @State private var frame: ShellFrame?
    @State private var statusText = "Connecting…"
    @State private var connection: ShellConnection?
    @State private var streamTask: Task<Void, Never>?
    @State private var inputLine = ""
    @State private var ctrlArmed = false
    @State private var currentCols = 80
    @State private var currentRows = 24
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                GeometryReader { geo in
                    let dims = Self.gridSize(for: geo.size)
                    ScrollViewReader { proxy in
                        ScrollView([.vertical, .horizontal]) {
                            VStack(alignment: .leading, spacing: 0) {
                                if let frame {
                                    let rows = parsedRows(from: frame)
                                    ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                                        SGRRowText(row: row)
                                            .id(idx)
                                    }
                                } else {
                                    Text(statusText)
                                        .font(.system(size: 13, design: .monospaced))
                                        .foregroundStyle(MarlinTheme.dim)
                                        .padding(12)
                                }
                                Color.clear.frame(height: 1).id("shell-end")
                            }
                            .padding(8)
                            .frame(minWidth: geo.size.width, alignment: .leading)
                        }
                        .background(MarlinTheme.bg)
                        .onChange(of: frame?.lines.count) { _, _ in
                            proxy.scrollTo("shell-end", anchor: .bottom)
                        }
                    }
                    .onAppear {
                        currentCols = dims.cols
                        currentRows = dims.rows
                        connect(cols: dims.cols, rows: dims.rows)
                    }
                    .onChange(of: geo.size) { _, newSize in
                        let next = Self.gridSize(for: newSize)
                        guard next.cols != currentCols || next.rows != currentRows else { return }
                        currentCols = next.cols
                        currentRows = next.rows
                        Task { try? await connection?.resize(cols: next.cols, rows: next.rows) }
                    }
                }

                Divider().background(MarlinTheme.line)
                accessoryBar
                Divider().background(MarlinTheme.line)
                inputBar
            }
            .background(MarlinTheme.bg)
            .navigationTitle("$ \(sessionTitle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Text("\(currentCols)×\(currentRows)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MarlinTheme.dim)
                }
            }
            .onDisappear {
                streamTask?.cancel()
                connection?.close()
            }
        }
    }

    private var accessoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                keyChip("Esc") { sendRaw("\u{1B}") }
                keyChip("Tab") { sendRaw("\t") }
                keyChip("Ctrl", active: ctrlArmed) { ctrlArmed.toggle() }
                keyChip("^C") { sendRaw(SGRParser.ctrlChar("c")) }
                keyChip("^D") { sendRaw(SGRParser.ctrlChar("d")) }
                keyChip("^Z") { sendRaw(SGRParser.ctrlChar("z")) }
                keyChip("^L") { sendRaw(SGRParser.ctrlChar("l")) }
                keyChip("←") { sendArrow(.left) }
                keyChip("↓") { sendArrow(.down) }
                keyChip("↑") { sendArrow(.up) }
                keyChip("→") { sendArrow(.right) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(MarlinTheme.panel)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField(ctrlArmed ? "Ctrl + key…" : "Type command or keys…", text: $inputLine)
                .font(.system(.subheadline, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($inputFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(MarlinTheme.panel)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onChange(of: inputLine) { _, newValue in
                    guard ctrlArmed, let ch = newValue.last else { return }
                    ctrlArmed = false
                    inputLine = ""
                    let seq = SGRParser.ctrlChar(ch)
                    if !seq.isEmpty { sendRaw(seq) }
                }
                .onSubmit {
                    let payload = inputLine + "\r"
                    inputLine = ""
                    sendRaw(payload)
                }

            Button {
                let payload = inputLine + "\r"
                inputLine = ""
                sendRaw(payload)
            } label: {
                Text("↵")
                    .font(.system(.callout, design: .monospaced).weight(.bold))
                    .foregroundStyle(MarlinTheme.bg)
                    .frame(width: 34, height: 34)
                    .background(MarlinTheme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(MarlinTheme.bg)
    }

    private func keyChip(_ label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(active ? MarlinTheme.bg : MarlinTheme.fg)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(active ? MarlinTheme.accent : MarlinTheme.panel2)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }

    private func connect(cols: Int, rows: Int) {
        streamTask?.cancel()
        connection?.close()
        do {
            let conn = try client.openShell(
                sid: (shellId ?? 0) == 0 ? sid : nil,
                shellId: (shellId ?? 0) != 0 ? shellId : nil,
                cols: cols,
                rows: rows
            )
            self.connection = conn
            streamTask = Task {
                do {
                    for try await msg in conn.start() {
                        switch msg {
                        case let .frame(f):
                            self.frame = f
                        case .opened:
                            self.statusText = "Shell open"
                        case .exited:
                            self.statusText = "Shell exited"
                        case let .err(_, message):
                            self.statusText = message
                        case .unknown:
                            break
                        }
                    }
                } catch {
                    self.statusText = error.localizedDescription
                }
            }
        } catch {
            statusText = error.localizedDescription
        }
    }

    private func sendRaw(_ text: String) {
        Task { try? await connection?.sendInput(text) }
    }

    private func sendArrow(_ dir: SGRParser.Arrow) {
        sendRaw(SGRParser.arrowSequence(dir, appCursor: frame?.appCursor ?? false))
    }

    private func parsedRows(from frame: ShellFrame) -> [SGRRow] {
        let joined = frame.lines.joined(separator: "\n")
        let cursor: (row: Int, col: Int)? = {
            guard let cur = frame.cursor, cur.visible else { return nil }
            return (row: frame.history + cur.y, col: cur.x)
        }()
        return SGRParser.parseRows(joined, cursor: cursor)
    }

    private static func gridSize(for size: CGSize) -> (cols: Int, rows: Int) {
        let usableW = max(size.width - 16, 120)
        let usableH = max(size.height - 16, 80)
        let cols = max(24, min(200, Int(usableW / 7.8)))
        let rows = max(8, min(100, Int(usableH / 16.5)))
        return (cols, rows)
    }
}

/// Renders one parsed SGRRow with exact 16/256/truecolor ANSI styles and cursor highlight.
struct SGRRowText: View {
    let row: SGRRow

    var body: some View {
        Text(attributedRow)
            .font(.system(size: 13, design: .monospaced))
            .fixedSize(horizontal: true, vertical: false)
    }

    private var attributedRow: AttributedString {
        if row.spans.isEmpty {
            return AttributedString(" ")
        }
        var out = AttributedString()
        for span in row.spans {
            var part = AttributedString(span.text)
            let st = span.style
            let baseFg = st.fg.map(Color.init) ?? MarlinTheme.fg
            let baseBg = st.bg.map(Color.init)

            if span.isCursor {
                part.foregroundColor = MarlinTheme.bg
                part.backgroundColor = MarlinTheme.accent
            } else if st.inverse {
                part.foregroundColor = baseBg ?? MarlinTheme.bg
                part.backgroundColor = baseFg
            } else {
                part.foregroundColor = st.hidden ? .clear : (st.dim ? baseFg.opacity(0.6) : baseFg)
                if let baseBg {
                    part.backgroundColor = baseBg
                }
            }

            if st.bold && st.italic {
                part.font = .system(size: 13, weight: .bold, design: .monospaced).italic()
            } else if st.bold {
                part.font = .system(size: 13, weight: .bold, design: .monospaced)
            } else if st.italic {
                part.font = .system(size: 13, design: .monospaced).italic()
            }
            if st.underline { part.underlineStyle = .single }
            if st.strikethrough { part.strikethroughStyle = .single }
            out.append(part)
        }
        return out
    }
}
