import SwiftUI

/// One of Apple's symbols by name, or the one that Apple lacks: a paper plane with a clock.
struct Symbol: View {
    static let sendLater = "send.later"
    let name: String

    var body: some View {
        if name == Self.sendLater {
            Image(systemName: "paperplane")
                .overlay(alignment: .bottomTrailing) {
                    // The clock stands free of the plane, as the badges of Apple's own symbols do.
                    ZStack {
                        Circle().scale(1.3).blendMode(.destinationOut)
                        Image(systemName: "clock.fill").resizable().scaledToFit()
                    }
                    .scaleEffect(0.58, anchor: .bottomTrailing).offset(x: 3, y: 2)
                }
                .compositingGroup()
                .accessibilityHidden(true)
        } else { Image(systemName: name) }
    }
}
