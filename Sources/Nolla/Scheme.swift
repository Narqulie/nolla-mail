import SwiftUI

/// An accent, the ground behind the mail, and two lights on it.
nonisolated enum Scheme: String, CaseIterable, Codable, Identifiable {
    case standard, synthwave, aurora, ember, graphite, paper

    var id: Self { self }
    var name: String { rawValue.capitalized }

    struct Colors { var accent, ground, high, low: Color }

    func colors(_ mode: ColorScheme) -> Colors? {
        func pick(dark: (Int, Int, Int, Int), light: (Int, Int, Int, Int)) -> Colors {
            let c = mode == .dark ? dark : light
            return Colors(accent: Color(hex: c.0), ground: Color(hex: c.1), high: Color(hex: c.2), low: Color(hex: c.3))
        }
        return switch self {
        case .standard: nil
        // The palette of the Synthwave 84 editor theme.
        case .synthwave: pick(dark: (0xFF7EDB, 0x2A2139, 0xFF2CE0, 0x36F9F6), light: (0x7B2FFF, 0xFBF7FF, 0xFF7EDB, 0x2EE2FA))
        case .aurora: pick(dark: (0x5EE6A8, 0x0B1A20, 0x1FBF8F, 0x7A5CFF), light: (0x0B7A55, 0xF3FAF8, 0x4FD8A8, 0x9C8CFF))
        case .ember: pick(dark: (0xFF9A52, 0x1D1210, 0xE0451F, 0x7A1F3D), light: (0xB8430F, 0xFFF9F5, 0xFF9A52, 0xF0668A))
        case .graphite: pick(dark: (0xB9C6D3, 0x1B1D20, 0x6C7B8A, 0x3C444D), light: (0x46525E, 0xF4F5F6, 0xA9B5C0, 0xC9D0D6))
        case .paper: pick(dark: (0x9DB7E8, 0x211E19, 0x8A744C, 0x4C5A70), light: (0x2B4C8C, 0xFAF6EC, 0xE2CF9E, 0xBCCBE4))
        }
    }
}

extension Color {
    nonisolated init(hex: Int) { self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255) }
}
