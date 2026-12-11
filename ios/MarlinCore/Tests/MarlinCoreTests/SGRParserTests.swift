import Testing
@testable import MarlinCore

@Suite("SGR Terminal Parser")
struct SGRParserTests {
    @Test("Parses 16-color, 256-color, and truecolor SGR codes with colon and semicolon forms")
    func parsesColorsAndAttributes() {
        let line = "\u{1B}[1;32mOK\u{1B}[0m \u{1B}[38;2;255;128;0mRGB\u{1B}[38:5:196m256\u{1B}[0m"
        let rows = SGRParser.parseRows(line)
        #expect(rows.count == 1)
        let spans = rows[0].spans
        #expect(spans.count == 4)
        #expect(spans[0].text == "OK")
        #expect(spans[0].style.bold == true)
        #expect(spans[0].style.fg == SGRParser.ansiPalette[2])

        #expect(spans[1].text == " ")
        #expect(spans[1].style.fg == nil)

        #expect(spans[2].text == "RGB")
        #expect(spans[2].style.fg == SGRColor(r: 255, g: 128, b: 0))

        #expect(spans[3].text == "256")
        #expect(spans[3].style.fg == SGRParser.xterm256(196))
    }

    @Test("Cursor overlay highlights cell at cursor column and appends trailing space if past end")
    func cursorOverlay() {
        let rows = SGRParser.parseRows("abc", cursor: (row: 0, col: 1))
        let spans = rows[0].spans
        #expect(spans.map(\.text) == ["a", "b", "c"])
        #expect(spans[1].isCursor == true)
        #expect(spans[0].isCursor == false)

        let pastEnd = SGRParser.parseRows("hi", cursor: (row: 0, col: 4))[0].spans
        #expect(pastEnd.last?.isCursor == true)
        #expect(pastEnd.last?.text == " ")
        #expect(pastEnd.map(\.text).joined() == "hi   ")
    }

    @Test("Arrow and control sequences match terminal conventions")
    func terminalKeys() {
        #expect(SGRParser.arrowSequence(.up, appCursor: false) == "\u{1B}[A")
        #expect(SGRParser.arrowSequence(.up, appCursor: true) == "\u{1B}OA")
        #expect(SGRParser.ctrlChar("c") == "\u{03}")
        #expect(SGRParser.ctrlChar("D") == "\u{04}")
    }
}
