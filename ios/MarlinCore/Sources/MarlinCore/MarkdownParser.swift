import Foundation

// MARK: - Markdown + Unified Diff block parser (coloured +/- diffs + code fences)

public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bulletList([String])
    case orderedList([String])
    case blockquote(String)
    case codeBlock(language: String, code: String)
    case diffBlock(filename: String?, lines: [DiffLine])
    case rule
}

public struct DiffLine: Equatable, Sendable {
    public enum Kind: Sendable {
        case meta
        case hunk
        case add
        case remove
        case context
    }

    public let kind: Kind
    public let text: String

    public init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

public enum MarkdownParser {
    public static func parse(_ source: String) -> [MarkdownBlock] {
        let rawLines = source.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var i = 0

        while i < rawLines.count {
            let line = rawLines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block (including unclosed streaming fences)
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < rawLines.count {
                    if rawLines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(rawLines[i])
                    i += 1
                }
                let joined = codeLines.joined(separator: "\n")
                if lang.lowercased() == "diff" || (lang.isEmpty && looksLikeUnifiedDiff(codeLines)) {
                    blocks.append(makeDiffBlock(codeLines))
                } else {
                    blocks.append(.codeBlock(language: lang, code: joined))
                }
                continue
            }

            // Horizontal rule
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.rule)
                i += 1
                continue
            }

            // ATX heading
            if let heading = parseHeading(trimmed) {
                blocks.append(heading)
                i += 1
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoted: [String] = []
                while i < rawLines.count {
                    let t = rawLines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    var body = String(t.dropFirst())
                    if body.hasPrefix(" ") { body.removeFirst() }
                    quoted.append(body)
                    i += 1
                }
                blocks.append(.blockquote(quoted.joined(separator: "\n")))
                continue
            }

            // Unordered list
            if isBullet(trimmed) {
                var items: [String] = []
                while i < rawLines.count {
                    let t = rawLines[i].trimmingCharacters(in: .whitespaces)
                    guard isBullet(t) else { break }
                    items.append(String(t.dropFirst(2)))
                    i += 1
                }
                blocks.append(.bulletList(items))
                continue
            }

            // Ordered list
            if let firstItem = stripOrderedPrefix(trimmed) {
                var items: [String] = [firstItem]
                i += 1
                while i < rawLines.count {
                    let t = rawLines[i].trimmingCharacters(in: .whitespaces)
                    guard let nextItem = stripOrderedPrefix(t) else { break }
                    items.append(nextItem)
                    i += 1
                }
                blocks.append(.orderedList(items))
                continue
            }

            // Plain paragraph (stops at block boundary)
            var para: [String] = []
            while i < rawLines.count {
                let l = rawLines[i]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("```") || parseHeading(t) != nil || t.hasPrefix(">") || isBullet(t) || stripOrderedPrefix(t) != nil || t == "---" || t == "***" || t == "___" {
                    break
                }
                para.append(l)
                i += 1
            }
            if !para.isEmpty {
                blocks.append(.paragraph(para.joined(separator: "\n")))
            }
        }

        return blocks
    }

    public static func looksLikeUnifiedDiff(_ lines: [String]) -> Bool {
        var hasHunk = false
        var hasHeader = false
        var hasChange = false
        for line in lines {
            if line.hasPrefix("@@ ") { hasHunk = true }
            if line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("diff --git ") { hasHeader = true }
            if (line.hasPrefix("+") && !line.hasPrefix("+++")) || (line.hasPrefix("-") && !line.hasPrefix("---")) {
                hasChange = true
            }
        }
        return (hasHunk && hasChange) || (hasHeader && hasChange)
    }

    public static func makeDiffBlock(_ lines: [String]) -> MarkdownBlock {
        var filename: String?
        var out: [DiffLine] = []
        for line in lines {
            if line.hasPrefix("+++ ") {
                let raw = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                let cleaned = raw.hasPrefix("b/") ? String(raw.dropFirst(2)) : raw
                if cleaned != "/dev/null" { filename = cleaned }
                out.append(DiffLine(kind: .meta, text: line))
            } else if line.hasPrefix("--- ") || line.hasPrefix("diff --git ") || line.hasPrefix("index ") {
                out.append(DiffLine(kind: .meta, text: line))
            } else if line.hasPrefix("@@") {
                out.append(DiffLine(kind: .hunk, text: line))
            } else if line.hasPrefix("+") {
                out.append(DiffLine(kind: .add, text: line))
            } else if line.hasPrefix("-") {
                out.append(DiffLine(kind: .remove, text: line))
            } else {
                out.append(DiffLine(kind: .context, text: line))
            }
        }
        return .diffBlock(filename: filename, lines: out)
    }

    private static func parseHeading(_ line: String) -> MarkdownBlock? {
        var level = 0
        for ch in line {
            if ch == "#" { level += 1 } else { break }
        }
        guard (1...6).contains(level) else { return nil }
        let rest = line.dropFirst(level)
        guard rest.first == " " else { return nil }
        return .heading(level: level, text: String(rest.dropFirst()).trimmingCharacters(in: .whitespaces))
    }

    private static func isBullet(_ line: String) -> Bool {
        line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ")
    }

    private static func stripOrderedPrefix(_ line: String) -> String? {
        guard let dot = line.firstIndex(of: "."), dot > line.startIndex else { return nil }
        let digits = line[..<dot]
        guard digits.allSatisfy(\.isNumber) else { return nil }
        let afterDot = line.index(after: dot)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        return String(line[line.index(after: afterDot)...])
    }
}
