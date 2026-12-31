import NollaCore
import SwiftUI

/// The single keys and their menu equivalents, from Help > Keyboard Shortcuts or the ? key.
struct ShortcutsView: View {
    private let moves = [("J, K", "Next, previous conversation"), ("⇧J, ⇧K", "Select more conversations"),
                         ("⇥, ⇧⇥", "Next, previous tab"), ("⏎", "Open or close a bundle"), ("⎋", "Clear the search or selection"), ("⌘K", "Command palette"), ("⌥⌘F", "Search options"), ("⌘J", "Assistant"), ("⌘G, ⇧⌘G", "Next, previous hit in a conversation"), ("⌥⌘⏎", "Continue writing, in a message")]

    var body: some View {
        Form {
            Section("Move Around") { ForEach(moves, id: \.0) { row($0.1, $0.0) } }
            Section("Act on Mail") {
                ForEach(MailAction.allCases, id: \.self) { action in row(action.title, action.hint) }
            }
        }
        .formStyle(.grouped).frame(width: 420, height: 620)
    }

    private func row(_ title: String, _ keys: String) -> some View {
        LabeledContent(title) { Text(keys).font(.body.monospaced()) }
    }
}
