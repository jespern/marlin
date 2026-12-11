import MarlinCore
import SwiftUI

/// Palette matching src/client/webui/styles.css.
enum MarlinTheme {
    static let bg = Color(hex: 0x17191D)
    static let panel = Color(hex: 0x1E2126)
    static let panel2 = Color(hex: 0x24282E)
    static let line = Color(hex: 0x2C313A)
    static let fg = Color(hex: 0xE8EAEE)
    static let dim = Color(hex: 0x8B93A1)
    static let accent = Color(hex: 0x89DDFF)
    static let green = Color(hex: 0x73D091)
    static let yellow = Color(hex: 0xE8C765)
    static let red = Color(hex: 0xF07178)
    static let blue = Color(hex: 0x82AAFF)
    static let code = Color(hex: 0x8AA6BF)
    static let codeBg = Color(hex: 0x2D3035)
    static let promptBg = Color(hex: 0x42454B)
    static let addBg = Color(hex: 0x1F3729)
    static let delBg = Color(hex: 0x3B2429)

    static func markColor(_ kind: MarlinFormat.MarkKind) -> Color {
        switch kind {
        case .running: return accent
        case .approval: return yellow
        case .err: return red
        case .done: return green
        case .shell: return blue
        case .paused: return yellow
        case .idle: return dim
        }
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }

    init(_ sgr: SGRColor) {
        self.init(
            .sRGB,
            red: Double(sgr.r) / 255.0,
            green: Double(sgr.g) / 255.0,
            blue: Double(sgr.b) / 255.0,
            opacity: 1.0
        )
    }
}
