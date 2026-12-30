import SwiftUI

/// Makes Nolla the app that mail links open in. macOS asks the user before it changes that.
struct DefaultMailApp: View {
    @State private var isDefault = Self.current

    private static var current: Bool {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "mailto:")!).flatMap { Bundle(url: $0)?.bundleIdentifier } == Bundle.main.bundleIdentifier
    }

    var body: some View {
        Section("Mail Links") {
            LabeledContent("Default mail app") {
                if isDefault { Text("Nolla") } else {
                    Button("Use Nolla") {
                        Task {
                            do { try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "mailto") } catch CocoaError.userCancelled {} catch { AppModel.shared.show(error) }
                            isDefault = Self.current
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in isDefault = Self.current }
    }
}
