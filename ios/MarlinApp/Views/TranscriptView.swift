import MarlinCore
import SwiftUI
import UIKit

struct TranscriptView: View {
    let sessionStore: SessionStore

    @State private var isAtBottom = true
    @State private var zoomedImageData: Data?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if sessionStore.hasOlderHistory {
                        HStack {
                            Spacer()
                            Button {
                                Task { await sessionStore.loadOlderHistory() }
                            } label: {
                                if sessionStore.loadingOlderHistory {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(MarlinTheme.accent)
                                } else {
                                    Text("Load earlier")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(MarlinTheme.accent)
                                }
                            }
                            .buttonStyle(.bordered)
                            .tint(MarlinTheme.line)
                            Spacer()
                        }
                        .padding(.top, 4)
                    }

                    ForEach(sessionStore.transcriptItems) { item in
                        TranscriptItemRow(
                            item: item,
                            sessionStore: sessionStore,
                            onZoomImage: { zoomedImageData = $0 }
                        )
                    }

                    if !sessionStore.liveReasoningText.isEmpty {
                        ReasoningBlockView(
                            text: sessionStore.liveReasoningText,
                            commentary: false,
                            streaming: true
                        )
                    }

                    if !sessionStore.liveCommentaryText.isEmpty {
                        ReasoningBlockView(
                            text: sessionStore.liveCommentaryText,
                            commentary: true,
                            streaming: true
                        )
                    }

                    if !sessionStore.liveAssistantText.isEmpty {
                        MarkdownBlocksView(text: sessionStore.liveAssistantText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    ForEach(sessionStore.optimisticInputs) { pending in
                        UserBubbleView(
                            text: pending.text.isEmpty ? "[\(pending.attachmentCount) image(s)]" : pending.text,
                            isSteer: false,
                            attachments: [],
                            sessionStore: sessionStore,
                            dimmed: true,
                            onZoomImage: { _ in }
                        )
                    }

                    ForEach(sessionStore.queuedInputs) { queued in
                        QueuedInputCard(item: queued) {
                            Task { await sessionStore.unqueue(queued.id) }
                        }
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("transcript-bottom")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .background(MarlinTheme.bg)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: sessionStore.blocks.count) { _, _ in
                if isAtBottom {
                    proxy.scrollTo("transcript-bottom", anchor: .bottom)
                }
            }
            .onChange(of: sessionStore.liveAssistantText.count) { _, _ in
                if isAtBottom {
                    proxy.scrollTo("transcript-bottom", anchor: .bottom)
                }
            }
            .onChange(of: sessionStore.selectedSessionID) { _, _ in
                isAtBottom = true
                Task { @MainActor in
                    proxy.scrollTo("transcript-bottom", anchor: .bottom)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { zoomedImageData != nil },
            set: { if !$0 { zoomedImageData = nil } }
        )) {
            if let data = zoomedImageData, let uiImage = UIImage(data: data) {
                ZoomedImageSheet(image: uiImage)
            }
        }
    }
}

private struct TranscriptItemRow: View {
    let item: TranscriptItem
    let sessionStore: SessionStore
    let onZoomImage: (Data) -> Void

    var body: some View {
        switch item {
        case let .user(_, msg, isSteer):
            UserBubbleView(
                text: msg.displayText ?? msg.text,
                isSteer: isSteer,
                attachments: msg.attachments,
                sessionStore: sessionStore,
                dimmed: false,
                onZoomImage: onZoomImage
            )

        case let .assistant(_, text):
            MarkdownBlocksView(text: text)
                .frame(maxWidth: .infinity, alignment: .leading)

        case let .reasoning(_, text, commentary):
            ReasoningBlockView(text: text, commentary: commentary, streaming: false)

        case let .toolGroup(_, tools):
            ToolGroupView(
                tools: tools,
                sessionStore: sessionStore,
                onZoomImage: onZoomImage
            )

        case let .systemNote(_, text):
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(MarlinTheme.dim)
                .padding(.vertical, 4)

        case let .compaction(_, summary):
            VStack(alignment: .leading, spacing: 4) {
                Text("CONTEXT COMPACTED")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(MarlinTheme.dim)
                if !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(MarlinTheme.dim)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MarlinTheme.panel)
            .clipShape(RoundedRectangle(cornerRadius: 8))

        case let .shellTranscript(_, transcript):
            ShellTranscriptBlockView(transcript: transcript)
        }
    }
}

private struct UserBubbleView: View {
    let text: String
    let isSteer: Bool
    let attachments: [MediaRef]
    let sessionStore: SessionStore
    let dimmed: Bool
    let onZoomImage: (Data) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isSteer {
                Text("STEER")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(MarlinTheme.yellow)
            }
            if !text.isEmpty {
                Text(text)
                    .font(.body)
                    .foregroundStyle(MarlinTheme.fg)
                    .textSelection(.enabled)
            }
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments, id: \.hash) { ref in
                            BlobImageView(
                                ref: ref,
                                sessionStore: sessionStore,
                                onTap: onZoomImage
                            )
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MarlinTheme.promptBg.opacity(dimmed ? 0.45 : 0.75))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct QueuedInputCard: View {
    let item: QueuedInput
    let onCancel: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("QUEUED")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(MarlinTheme.yellow)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                let text = item.input.displayText ?? item.input.text
                if !text.isEmpty {
                    Text(text)
                        .font(.subheadline)
                        .foregroundStyle(MarlinTheme.fg)
                }
                if !item.input.attachments.isEmpty {
                    Text(
                        item.input.attachments.enumerated().map { "[image #\($0.offset + 1)]" }.joined(separator: " ")
                    )
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(MarlinTheme.accent)
                }
            }
            Spacer(minLength: 4)
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(MarlinTheme.dim)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel queued message")
        }
        .padding(10)
        .background(MarlinTheme.panel2)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(MarlinTheme.yellow.opacity(0.35), lineWidth: 1)
        )
    }
}

private struct ReasoningBlockView: View {
    let text: String
    let commentary: Bool
    let streaming: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                    Text(commentary ? "commentary" : (streaming ? "thinking…" : "thinking"))
                        .font(.system(.caption, design: .monospaced))
                    Spacer()
                }
                .foregroundStyle(MarlinTheme.dim)
            }
            .buttonStyle(.plain)

            if expanded || commentary {
                Text(text)
                    .font(commentary ? .subheadline : .system(.caption, design: .monospaced))
                    .foregroundStyle(MarlinTheme.dim)
                    .textSelection(.enabled)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(MarlinTheme.line)
                            .frame(width: 2)
                    }
            }
        }
    }
}

private struct ToolGroupView: View {
    let tools: [ToolInvocation]
    let sessionStore: SessionStore
    let onZoomImage: (Data) -> Void

    @State private var expandedIDs: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(tools) { tool in
                let isExpanded = expandedIDs.contains(tool.id)
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        if isExpanded {
                            expandedIDs.remove(tool.id)
                        } else {
                            expandedIDs.insert(tool.id)
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Text(statusSymbol(for: tool))
                                .font(.system(.caption, design: .monospaced).weight(.bold))
                                .foregroundStyle(statusColor(for: tool))
                            Text(tool.name)
                                .font(.system(.caption, design: .monospaced).weight(.semibold))
                                .foregroundStyle(MarlinTheme.fg)
                            if !tool.summary.isEmpty {
                                Text(tool.summary)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(MarlinTheme.dim)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10))
                                .foregroundStyle(MarlinTheme.dim)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(MarlinTheme.panel)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)

                    if isExpanded {
                        VStack(alignment: .leading, spacing: 8) {
                            if !tool.argsJson.isEmpty {
                                Text(tool.argsJson)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(MarlinTheme.code)
                                    .textSelection(.enabled)
                            }
                            if let result = tool.result {
                                if !result.inlineBody.isEmpty {
                                    ToolOutputView(bodyText: result.inlineBody)
                                }
                                if !result.attachments.isEmpty {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(result.attachments, id: \.hash) { ref in
                                                BlobImageView(
                                                    ref: ref,
                                                    sessionStore: sessionStore,
                                                    onTap: onZoomImage
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(MarlinTheme.codeBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }

    private func statusSymbol(for tool: ToolInvocation) -> String {
        if !tool.isDone { return "●" }
        return tool.isError ? "×" : "✓"
    }

    private func statusColor(for tool: ToolInvocation) -> Color {
        if !tool.isDone { return MarlinTheme.accent }
        return tool.isError ? MarlinTheme.red : MarlinTheme.green
    }
}

private struct ToolOutputView: View {
    let bodyText: String

    var body: some View {
        let blocks = MarkdownParser.parse("```\n\(bodyText)\n```")
        if case let .diffBlock(filename, lines) = blocks.first {
            DiffBlockView(filename: filename, lines: lines)
        } else {
            Text(bodyText)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(MarlinTheme.fg.opacity(0.9))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ShellTranscriptBlockView: View {
    let transcript: BlockBody.ShellTranscript

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("$")
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .foregroundStyle(MarlinTheme.blue)
                Text(transcript.ran ?? transcript.command ?? "shell")
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(MarlinTheme.fg)
                    .lineLimit(1)
                Spacer()
                Text(MarlinFormat.shellExitLabel(transcript))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(transcript.exitCode == 0 ? MarlinTheme.green : MarlinTheme.dim)
            }

            let source = transcript.styled ?? transcript.text
            if !source.isEmpty {
                let rows = SGRParser.parseRows(source)
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        SGRRowText(row: row)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MarlinTheme.bg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(10)
        .background(MarlinTheme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(MarlinTheme.line, lineWidth: 1)
        )
    }
}

// MARK: - Markdown & Diff Rendering

struct MarkdownBlocksView: View {
    let text: String

    var body: some View {
        let blocks = MarkdownParser.parse(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case let .heading(level, content):
                    inlineText(content)
                        .font(headingFont(level))
                        .foregroundStyle(MarlinTheme.fg)
                        .padding(.top, level == 1 ? 6 : 3)

                case let .paragraph(content):
                    inlineText(content)
                        .font(.body)
                        .foregroundStyle(MarlinTheme.fg)

                case let .bulletList(items):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 8) {
                                Text("•")
                                    .foregroundStyle(MarlinTheme.dim)
                                inlineText(item)
                                    .font(.body)
                                    .foregroundStyle(MarlinTheme.fg)
                            }
                        }
                    }

                case let .orderedList(items):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                            HStack(alignment: .top, spacing: 8) {
                                Text("\(idx + 1).")
                                    .font(.system(.subheadline, design: .monospaced))
                                    .foregroundStyle(MarlinTheme.dim)
                                inlineText(item)
                                    .font(.body)
                                    .foregroundStyle(MarlinTheme.fg)
                            }
                        }
                    }

                case let .blockquote(content):
                    inlineText(content)
                        .font(.body)
                        .foregroundStyle(MarlinTheme.dim)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(MarlinTheme.accent.opacity(0.6))
                                .frame(width: 2)
                        }

                case let .codeBlock(language, code):
                    CodeBlockView(language: language, code: code)

                case let .diffBlock(filename, lines):
                    DiffBlockView(filename: filename, lines: lines)

                case .rule:
                    Divider().background(MarlinTheme.line)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inlineText(_ raw: String) -> Text {
        if let attr = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(raw)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3.weight(.bold)
        case 2: return .headline.weight(.semibold)
        default: return .subheadline.weight(.semibold)
        }
    }
}

private struct CodeBlockView: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MarlinTheme.dim)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    Text(copied ? "copied" : "copy")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(copied ? MarlinTheme.green : MarlinTheme.dim)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(MarlinTheme.panel2)

            Text(code)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(MarlinTheme.code)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .background(MarlinTheme.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(MarlinTheme.line, lineWidth: 1)
        )
    }
}

/// Coloured monospace +/- diff block matching Jesper's preference.
struct DiffBlockView: View {
    let filename: String?
    let lines: [DiffLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let filename, !filename.isEmpty {
                Text(filename)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MarlinTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(MarlinTheme.panel2)
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(lineColor(line.kind))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 1.5)
                        .background(lineBackground(line.kind))
                }
            }
            .padding(.vertical, 4)
        }
        .background(MarlinTheme.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(MarlinTheme.line, lineWidth: 1)
        )
    }

    private func lineColor(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .add: return MarlinTheme.green
        case .remove: return MarlinTheme.red
        case .hunk: return MarlinTheme.accent
        case .meta: return MarlinTheme.dim
        case .context: return MarlinTheme.fg.opacity(0.85)
        }
    }

    private func lineBackground(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .add: return MarlinTheme.addBg
        case .remove: return MarlinTheme.delBg
        default: return .clear
        }
    }
}

// MARK: - Inline Image Blob Loader

private struct BlobImageView: View {
    let ref: MediaRef
    let sessionStore: SessionStore
    let onTap: (Data) -> Void

    var body: some View {
        Group {
            if let data = sessionStore.blobCache[ref.hash], let uiImage = UIImage(data: data) {
                Button { onTap(data) } label: {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 120, height: 90)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(MarlinTheme.line, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(MarlinTheme.panel)
                    .frame(width: 120, height: 90)
                    .overlay {
                        ProgressView()
                            .controlSize(.small)
                            .tint(MarlinTheme.dim)
                    }
                    .task(id: ref.hash) {
                        await sessionStore.loadBlobIfNeeded(hash: ref.hash)
                    }
            }
        }
    }
}

private struct ZoomedImageSheet: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                MarlinTheme.bg.ignoresSafeArea()
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
