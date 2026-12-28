import SwiftUI

/// Colours and glass, with a card that shows them while the slider moves.
struct AppearanceSettings: View {
    private let store = ThemeStore()
    @Environment(\.colorScheme) private var mode

    var body: some View {
        Section("Appearance") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 50), spacing: 2)], spacing: 10) {
                ForEach(Scheme.allCases) { scheme in
                    Button { store.theme.scheme = scheme } label: { swatch(scheme) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(scheme.name) colours")
                        .accessibilityAddTraits(store.theme.scheme == scheme ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)
            sample
            VStack(alignment: .leading, spacing: 4) {
                Text("Milkiness")
                Slider(value: Binding {
                    store.theme.milkiness
                } set: {
                    // The middle is the standard glass, so it is easy to find again.
                    store.theme.milkiness = abs($0 - Theme.middle) < 0.03 ? Theme.middle : $0
                }) { Text("Milkiness") } minimumValueLabel: { Text("Clear") } maximumValueLabel: { Text("Milky") }
                    .labelsHidden()
            }
            Text("Milkiness changes cards, the open tab and messages at the foot of the window. The system's own bars and buttons keep their look.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func swatch(_ scheme: Scheme) -> some View {
        let colors = scheme.colors(mode), chosen = store.theme.scheme == scheme
        return VStack(spacing: 5) {
            ZStack {
                Circle().fill(colors?.ground ?? (mode == .dark ? .black : .white))
                if let colors { Circle().fill(LinearGradient(colors: [colors.high.opacity(0.55), colors.low.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing)) }
                Circle().fill(colors?.accent ?? .blue).frame(width: 14, height: 14)
                Circle().strokeBorder(.separator)
            }
            .frame(width: 38, height: 38)
            .padding(3)
            .overlay { if chosen { Circle().strokeBorder(.tint, lineWidth: 2) } }
            Text(scheme.name).font(.caption).foregroundStyle(chosen ? .primary : .secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity).contentShape(.rect)
    }

    private var sample: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(.tint).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            VStack(alignment: .leading, spacing: 2) {
                Text("Aino Virtanen").fontWeight(.semibold)
                Text("Lunch on Thursday")
                Text("Does half past eleven suit you?").font(.callout).foregroundStyle(.secondary)
            }
        }
        .card().padding(14)
        .background { Wash() }
        .clipShape(.rect(cornerRadius: 12))
        .accessibilityHidden(true)
    }
}
