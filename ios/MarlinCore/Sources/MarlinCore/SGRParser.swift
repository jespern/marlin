import Foundation

// MARK: - ANSI SGR terminal row parser (parity with src/client/webui/sgr.js)

public struct SGRColor: Equatable, Hashable, Sendable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init(hex: UInt32) {
        self.r = UInt8((hex >> 16) & 0xFF)
        self.g = UInt8((hex >> 8) & 0xFF)
        self.b = UInt8(hex & 0xFF)
    }
}

public struct SGRStyle: Equatable, Hashable, Sendable {
    public var fg: SGRColor?
    public var bg: SGRColor?
    public var bold: Bool = false
    public var dim: Bool = false
    public var italic: Bool = false
    public var underline: Bool = false
    public var strikethrough: Bool = false
    public var inverse: Bool = false
    public var hidden: Bool = false

    public init(
        fg: SGRColor? = nil,
        bg: SGRColor? = nil,
        bold: Bool = false,
        dim: Bool = false,
        italic: Bool = false,
        underline: Bool = false,
        strikethrough: Bool = false,
        inverse: Bool = false,
        hidden: Bool = false
    ) {
        self.fg = fg
        self.bg = bg
        self.bold = bold
        self.dim = dim
        self.italic = italic
        self.underline = underline
        self.strikethrough = strikethrough
        self.inverse = inverse
        self.hidden = hidden
    }
}

public struct SGRSpan: Equatable, Sendable {
    public let text: String
    public let style: SGRStyle
    public let isCursor: Bool

    public init(text: String, style: SGRStyle = .init(), isCursor: Bool = false) {
        self.text = text
        self.style = style
        self.isCursor = isCursor
    }
}

public struct SGRRow: Equatable, Sendable {
    public let spans: [SGRSpan]

    public var plainText: String {
        spans.map(\.text).joined()
    }
}

public enum SGRParser {
    public static let ansiPalette: [SGRColor] = [
        SGRColor(hex: 0x2c313a), SGRColor(hex: 0xf07178), SGRColor(hex: 0x73d091), SGRColor(hex: 0xe8c765),
        SGRColor(hex: 0x82aaff), SGRColor(hex: 0xc792ea), SGRColor(hex: 0x89ddff), SGRColor(hex: 0xc8ccd4),
        SGRColor(hex: 0x676e7b), SGRColor(hex: 0xff8b92), SGRColor(hex: 0x9be7b0), SGRColor(hex: 0xffe08a),
        SGRColor(hex: 0xa8c4ff), SGRColor(hex: 0xddb3f5), SGRColor(hex: 0xb0ebff), SGRColor(hex: 0xffffff),
    ]

    public static func xterm256(_ n: Int) -> SGRColor? {
        guard (0...255).contains(n) else { return nil }
        if n < 16 { return ansiPalette[n] }
        if n >= 232 {
            let v = UInt8(8 + (n - 232) * 10)
            return SGRColor(r: v, g: v, b: v)
        }
        let idx = n - 16
        func channel(_ v: Int) -> UInt8 { v == 0 ? 0 : UInt8(55 + v * 40) }
        return SGRColor(
            r: channel(idx / 36),
            g: channel((idx / 6) % 6),
            b: channel(idx % 6)
        )
    }

    public static func applySgr(pen: inout SGRStyle, params: Substring) {
        let groups: [[Int]]
        if params.isEmpty {
            groups = [[0]]
        } else {
            groups = params.split(separator: ";", omittingEmptySubsequences: false).map { part in
                part.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
            }
        }
        var k = 0
        while k < groups.count {
            let group = groups[k]
            let n = group.first ?? 0
            let sub = Array(group.dropFirst())
            switch n {
            case 0:
                pen = SGRStyle()
            case 1: pen.bold = true
            case 2: pen.dim = true
            case 3: pen.italic = true
            case 4:
                if sub.first == 0 { pen.underline = false } else { pen.underline = true }
            case 7: pen.inverse = true
            case 8: pen.hidden = true
            case 9: pen.strikethrough = true
            case 21, 22:
                pen.bold = false
                pen.dim = false
            case 23: pen.italic = false
            case 24: pen.underline = false
            case 27: pen.inverse = false
            case 28: pen.hidden = false
            case 29: pen.strikethrough = false
            case 30...37: pen.fg = ansiPalette[n - 30]
            case 90...97: pen.fg = ansiPalette[n - 82]
            case 40...47: pen.bg = ansiPalette[n - 40]
            case 100...107: pen.bg = ansiPalette[n - 92]
            case 39: pen.fg = nil
            case 49: pen.bg = nil
            case 38, 48, 58:
                let args: [Int] = sub.isEmpty ? groups.dropFirst(k + 1).map { $0.first ?? 0 } : sub
                var color: SGRColor?
                if args.first == 5, args.count >= 2 {
                    color = xterm256(args[1])
                    if sub.isEmpty { k += 2 }
                } else if args.first == 2 {
                    let rgb: [Int] = sub.isEmpty
                        ? Array(args.dropFirst().prefix(3))
                        : Array(args.suffix(3))
                    if rgb.count == 3, rgb.allSatisfy({ (0...255).contains($0) }) {
                        color = SGRColor(r: UInt8(rgb[0]), g: UInt8(rgb[1]), b: UInt8(rgb[2]))
                    }
                    if sub.isEmpty { k += 4 }
                }
                if n == 38, let c = color { pen.fg = c }
                if n == 48, let c = color { pen.bg = c }
            default:
                break
            }
            k += 1
        }
    }

    public static func parseRows(_ text: String, cursor: (row: Int, col: Int)? = nil) -> [SGRRow] {
        var rows: [SGRRow] = []
        var pen = SGRStyle()
        var currentSpans: [SGRSpan] = []
        var run = ""
        var col = 0
        var row = 0

        func flush() {
            guard !run.isEmpty else { return }
            currentSpans.append(SGRSpan(text: run, style: pen, isCursor: false))
            run = ""
        }

        func endRow() {
            flush()
            if let cur = cursor, row == cur.row, col <= cur.col {
                if cur.col > col {
                    currentSpans.append(SGRSpan(text: String(repeating: " ", count: cur.col - col), style: pen, isCursor: false))
                }
                currentSpans.append(SGRSpan(text: " ", style: pen, isCursor: true))
            }
            rows.append(SGRRow(spans: currentSpans))
            currentSpans = []
            col = 0
            row += 1
        }

        let scalars = text.unicodeScalars
        var i = scalars.startIndex
        while i < scalars.endIndex {
            let sc = scalars[i]
            if sc.value == 0x1B {
                let next = scalars.index(after: i)
                guard next < scalars.endIndex else { break }
                if scalars[next] == "[" {
                    var j = scalars.index(after: next)
                    let paramStart = j
                    while j < scalars.endIndex && !(scalars[j].value >= 0x40 && scalars[j].value <= 0x7E) {
                        j = scalars.index(after: j)
                    }
                    if j < scalars.endIndex && scalars[j] == "m" {
                        flush()
                        applySgr(pen: &pen, params: Substring(scalars[paramStart..<j]))
                    }
                    i = j < scalars.endIndex ? scalars.index(after: j) : scalars.endIndex
                } else if scalars[next] == "]" {
                    var j = scalars.index(after: next)
                    while j < scalars.endIndex {
                        if scalars[j].value == 0x07 {
                            j = scalars.index(after: j)
                            break
                        }
                        if scalars[j].value == 0x1B {
                            let afterEsc = scalars.index(after: j)
                            if afterEsc < scalars.endIndex && scalars[afterEsc] == "\\" {
                                j = scalars.index(after: afterEsc)
                                break
                            }
                        }
                        j = scalars.index(after: j)
                    }
                    i = j
                } else {
                    i = scalars.index(after: next)
                }
                continue
            }
            if sc == "\r" {
                i = scalars.index(after: i)
                continue
            }
            if sc == "\n" {
                endRow()
                i = scalars.index(after: i)
                continue
            }
            let ch = String(sc)
            if let cur = cursor, row == cur.row, col == cur.col {
                flush()
                currentSpans.append(SGRSpan(text: ch, style: pen, isCursor: true))
            } else {
                run.append(ch)
            }
            col += 1
            i = scalars.index(after: i)
        }
        endRow()
        return rows
    }

    public enum Arrow: String, Sendable { case up, down, right, left }

    public static func arrowSequence(_ dir: Arrow, appCursor: Bool = false) -> String {
        let code: String = switch dir {
        case .up: "A"
        case .down: "B"
        case .right: "C"
        case .left: "D"
        }
        return "\u{1B}" + (appCursor ? "O" : "[") + code
    }

    public static func ctrlChar(_ ch: Character) -> String {
        guard let ascii = String(ch).uppercased().unicodeScalars.first, ascii.value < 128 else { return "" }
        return String(UnicodeScalar(ascii.value & 0x1F)!)
    }
}
