import Testing
@testable import MarlinCore

@Suite("Markdown & Diff Parser")
struct MarkdownParserTests {
    @Test("Parses headings, lists, blockquotes, and fenced code")
    func parsesStructuredMarkdown() {
        let md = """
        # Title

        Intro paragraph.

        - first
        - second

        > a quote

        ```swift
        let x = 1
        ```
        """
        let blocks = MarkdownParser.parse(md)
        #expect(blocks.count == 5)
        if case let .heading(level, text) = blocks[0] {
            #expect(level == 1)
            #expect(text == "Title")
        } else {
            Issue.record("Expected heading")
        }
        if case let .bulletList(items) = blocks[2] {
            #expect(items == ["first", "second"])
        } else {
            Issue.record("Expected bullet list")
        }
        if case let .codeBlock(lang, code) = blocks[4] {
            #expect(lang == "swift")
            #expect(code == "let x = 1")
        } else {
            Issue.record("Expected code block")
        }
    }

    @Test("Detects unified diffs inside fenced code blocks and extracts filename")
    func detectsUnifiedDiffs() {
        let md = """
        ```diff
        --- a/src/main.zig
        +++ b/src/main.zig
        @@ -1,2 +1,2 @@
        -old line
        +new line
         context
        ```
        """
        let blocks = MarkdownParser.parse(md)
        #expect(blocks.count == 1)
        guard case let .diffBlock(filename, lines) = blocks[0] else {
            Issue.record("Expected .diffBlock")
            return
        }
        #expect(filename == "src/main.zig")
        #expect(lines.contains(where: { $0.kind == .remove && $0.text == "-old line" }))
        #expect(lines.contains(where: { $0.kind == .add && $0.text == "+new line" }))
        #expect(lines.contains(where: { $0.kind == .hunk }))
    }

    @Test("Handles unclosed streaming code fences gracefully")
    func handlesStreamingFence() {
        let blocks = MarkdownParser.parse("```zig\nconst a = 1;")
        #expect(blocks.count == 1)
        if case let .codeBlock(lang, code) = blocks[0] {
            #expect(lang == "zig")
            #expect(code == "const a = 1;")
        } else {
            Issue.record("Expected code block for unclosed fence")
        }
    }
}
