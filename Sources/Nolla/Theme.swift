import SwiftUI

/// The user's choice of colours and glass. The standard scheme with milkiness in the middle is Nolla's own look.
struct Theme: Equatable {
    var scheme = Scheme.standard
    /// From clear glass, where the colour behind shines through, to milk glass.
    var milkiness = Self.middle

    static let middle = 0.5

    /// How much of the frosted material is left. Below a quarter, text on a card would stand on bare colour.
    var frost: Double { min(1, 0.25 + milkiness * 1.5) }
    var milk: Double { max(0, milkiness - Self.middle) * 1.7 }

    /// What the user asked of the whole system comes first.
    func shown(opaque: Bool, highContrast: Bool) -> Theme {
        highContrast ? Theme() : opaque ? Theme(scheme: scheme) : self
    }
}

/// An accent, the ground behind the mail, and two lights on it.
enum Scheme: String, CaseIterable, Identifiable {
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
    init(hex: Int) { self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255) }
}

extension EnvironmentValues { @Entry var theme = Theme() }

/// Where the choice is kept, on this device only.
struct ThemeStore: DynamicProperty {
    @AppStorage private var scheme: Scheme
    @AppStorage private var milkiness: Double

    init(_ store: UserDefaults = .standard) {
        _scheme = AppStorage(wrappedValue: .standard, "themeScheme", store: store)
        _milkiness = AppStorage(wrappedValue: Theme.middle, "themeMilkiness", store: store)
    }

    var theme: Theme {
        get { Theme(scheme: scheme, milkiness: min(1, max(0, milkiness))) }
        nonmutating set { (scheme, milkiness) = (newValue.scheme, newValue.milkiness) }
    }
}

/// Brings the theme to a window.
struct Themed: ViewModifier {
    private let store = ThemeStore()
    @Environment(\.colorScheme) private var mode
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque

    func body(content: Content) -> some View {
        let theme = store.theme.shown(opaque: opaque, highContrast: contrast == .increased)
        return content.modifier(Ground(theme: theme)).environment(\.theme, theme).tint(theme.scheme.colors(mode)?.accent)
    }
}

/// One colour behind a whole window. The panes have none of their own.
private struct Ground: ViewModifier {
    let theme: Theme
    func body(content: Content) -> some View {
        #if os(macOS)
        // The standard scheme has the window's own background. The environment does not reach a container background.
        if theme.scheme == .standard { content } else { content.containerBackground(for: .window) { Wash().environment(\.theme, theme) }.toolbarBackgroundVisibility(.hidden, for: .windowToolbar) }
        #else
        content
        #endif
    }
}

/// The colour behind a list or a conversation. Nothing in the standard scheme.
struct Wash: View {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var mode

    var body: some View {
        if let colors = theme.scheme.colors(mode) {
            ZStack {
                colors.ground
                LinearGradient(stops: [.init(color: colors.high.opacity(mode == .dark ? 0.32 : 0.3), location: 0), .init(color: .clear, location: 0.55)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                LinearGradient(stops: [.init(color: colors.low.opacity(mode == .dark ? 0.24 : 0.26), location: 0), .init(color: .clear, location: 0.5)],
                               startPoint: .bottomTrailing, endPoint: .topLeading)
            }
            .ignoresSafeArea()
        }
    }
}

private struct Washed: ViewModifier {
    @Environment(\.theme) private var theme
    func body(content: Content) -> some View {
        let bare = content.scrollContentBackground(theme.scheme == .standard ? .automatic : .hidden)
        #if os(macOS)
        bare
        #else
        // A screen of an iPhone is its own window.
        bare.background { Wash() }
        #endif
    }
}

/// Filled controls have white labels, and the accents of the dark schemes are too light for that.
private struct FilledTint: ViewModifier {
    let own: Color?
    @Environment(\.theme) private var theme
    func body(content: Content) -> some View { content.tint(own ?? theme.scheme.colors(.light)?.accent) }
}

private struct LinkButton: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var mode
    func body(content: Content) -> some View {
        if let colors = theme.scheme.colors(mode) { content.buttonStyle(.plain).foregroundStyle(colors.accent) } else { content.buttonStyle(.link) }
    }
}

private struct WashedRow: ViewModifier {
    @Environment(\.theme) private var theme
    func body(content: Content) -> some View {
        #if os(macOS)
        content
        #else
        // Rows of an iPhone's list are opaque.
        content.listRowBackground(theme.scheme == .standard ? nil : Color.clear)
        #endif
    }
}

private struct Pane<S: Shape>: ViewModifier {
    let shape: S
    let glass: Bool
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var mode

    func body(content: Content) -> some View {
        // In dark mode a paler shade of the ground: white milk would take the contrast from the text.
        let milk = mode == .light ? .white : theme.scheme.colors(mode)?.ground.mix(with: .white, by: 0.13) ?? Color(white: 0.24)
        let milky = content.background(milk.opacity(theme.milk), in: shape)
        if glass { milky.glassEffect(.regular, in: shape) } else if theme.scheme == .standard {
            // The system's material.
            milky.background(theme.frost == 1 ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(.regularMaterial.opacity(theme.frost)), in: shape)
        } else {
            // Over one smooth colour a pane of glass is a paler shade of it, with light on its rim. Real glass for every message would cost too much.
            milky.background(.white.opacity(theme.frost * (mode == .dark ? 0.08 : 0.6)), in: shape)
                .overlay { shape.stroke(.white.opacity(mode == .dark ? 0.12 : 0.7), lineWidth: 0.5) }
        }
    }
}

/// The glass a whole column stands on.
private struct Column: ViewModifier {
    private static let gap: CGFloat = 4
    /// Runs parallel to the round buttons in the corners.
    private static let radius: CGFloat = 22
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var mode
    func body(content: Content) -> some View {
        #if os(macOS)
        if let ground = theme.scheme.colors(mode)?.ground {
            content
                .clipShape(.rect(bottomLeadingRadius: Self.radius, bottomTrailingRadius: Self.radius))
                .padding([.horizontal, .bottom], Self.gap)
                .background {
                    // Dark glass lights up what is behind it, and grey text needs some of that taken back.
                    ground.opacity(mode == .dark ? 0.45 : 0).clipShape(.rect(cornerRadius: Self.radius))
                        .pane(.rect(cornerRadius: Self.radius), glass: true).padding(Self.gap).ignoresSafeArea(edges: .vertical)
                }
        } else { content }
        #else
        content
        #endif
    }
}

extension View {
    /// Puts a column of the window on a panel of glass, with the background around it.
    func column() -> some View { modifier(Column()) }
    /// Lets the scheme's colour show behind a list or other scrolling content.
    func washed() -> some View { modifier(Washed()) }
    /// The accent for a control that is filled with it.
    func filledTint(_ own: Color? = nil) -> some View { modifier(FilledTint(own: own)) }
    /// The button of a sheet that Return presses. Only the Mac fills it.
    func sheetTint() -> some View {
        #if os(macOS)
        filledTint()
        #else
        self
        #endif
    }
    /// A button that reads as a link, in the scheme's accent.
    func linkButton() -> some View { modifier(LinkButton()) }
    func washedRow() -> some View { modifier(WashedRow()) }
    /// A surface of Nolla's own: frosted, or glass where it floats over text.
    func pane(_ shape: some Shape, glass: Bool = false) -> some View { modifier(Pane(shape: shape, glass: glass)) }
}
