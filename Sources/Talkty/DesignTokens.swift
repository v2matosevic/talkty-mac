import SwiftUI

/// Visual language ported from the Windows app: Zinc palette, 12 px radius,
/// accent green (idle) / red (recording) / purple (processing). SF Pro + SF Mono
/// replace Segoe UI + Cascadia Code.
enum Theme {
    static let bg            = Color(hex: 0x101113)   // zinc-950
    static let card          = Color(hex: 0x1C1D22)   // zinc-900
    static let cardElevated  = Color(hex: 0x282930)
    static let border        = Color(hex: 0x2E2F36)   // zinc-800
    static let textPrimary   = Color(hex: 0xF5F5F7)   // zinc-200
    static let textMuted     = Color(hex: 0xA1A1AA)   // zinc-400
    static let textFaint     = Color(hex: 0x92939F)   // zinc-500

    static let green         = Color(hex: 0x71DBAE)   // idle / ready / copied
    static let red           = Color(hex: 0xFF706B)   // recording
    static let purple        = Color(hex: 0xAC98FF)   // transcribing
    static let purpleAlt     = Color(hex: 0x9C86FC)
    static let orange        = Color(hex: 0xFFCA70)   // loading

    static let radius: CGFloat = 12

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Color {
    init(hex: UInt, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}
