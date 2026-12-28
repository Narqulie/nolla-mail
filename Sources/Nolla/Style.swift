import NollaCore
import SwiftUI

// The look shared with Mneme: heavy rounded titles, content on standard materials with large corners, and colour
// that comes from the content. Liquid Glass stays on controls and navigation: toolbar, sidebar, open tab, toast.

enum Style {
    static let cardRadius: CGFloat = 20
    #if os(macOS)
    static let gutter: CGFloat = 20
    #else
    static let gutter: CGFloat = 8
    #endif

    static func title(_ size: CGFloat) -> Font { .system(size: size, weight: .heavy, design: .rounded) }

    /// Two colours for a person, the same on every launch (String.hashValue is not).
    static func colors(for email: String) -> [Color] {
        let hue = Double(email.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 360 }) / 360
        return [Color(hue: hue, saturation: 0.55, brightness: 0.78),
                Color(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.75, brightness: 0.45)]
    }
}

extension View {
    /// A piece of content.
    func card() -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pane(.rect(cornerRadius: Style.cardRadius))
    }
}

struct Avatar: View {
    let address: Address

    var body: some View {
        Text(address.display.prefix(1).uppercased())
            .font(.system(size: 15, weight: .bold, design: .rounded)).foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(LinearGradient(colors: Style.colors(for: address.email), startPoint: .topLeading, endPoint: .bottomTrailing), in: .circle)
            .accessibilityHidden(true)
    }
}
