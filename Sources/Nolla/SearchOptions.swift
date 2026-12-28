import NollaCore
import SwiftUI

/// A form that writes a search, for those who do not know the operators by heart.
struct SearchOptions: View {
    let model: WindowModel
    @Environment(\.dismiss) private var dismiss
    @State private var from = ""
    @State private var to = ""
    @State private var subject = ""
    @State private var words = ""
    @State private var without = ""
    @State private var place = ""
    @State private var label = ""
    @State private var hasDates = false
    @State private var start = Calendar.current.date(byAdding: .month, value: -1, to: .now)!
    @State private var end = Date.now
    @State private var size = 0
    @State private var attachment = false

    var body: some View {
        Form {
            Section {
                TextField("From", text: $from)
                TextField("To", text: $to)
                TextField("Subject", text: $subject)
                TextField("Has the words", text: $words)
                TextField("Without the words", text: $without)
            }
            Section {
                Picker("In", selection: $place) {
                    Text("All Mail").tag("")
                    ForEach(["inbox", "sent", "drafts", "spam", "trash"], id: \.self) { Text($0.capitalized).tag($0) }
                    Text("Mail, Spam, and Trash").tag("anywhere")
                }
                Picker("Label", selection: $label) {
                    Text("Any").tag("")
                    ForEach(model.labels, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Between dates", isOn: $hasDates)
                if hasDates {
                    DatePicker("From", selection: $start, in: ...end, displayedComponents: .date)
                    DatePicker("Up to and including", selection: $end, in: start..., displayedComponents: .date)
                }
                Picker("Larger than", selection: $size) {
                    Text("Any Size").tag(0)
                    ForEach([1, 5, 10, 20], id: \.self) { Text("\($0) MB").tag($0) }
                }
                Toggle("Has attachments", isOn: $attachment)
            }
        }
        .formStyle(.grouped).windowSize(width: 440, height: 520)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Search") { model.searchText = query; dismiss() }.disabled(query.isEmpty).sheetTint()
            }
        }
    }

    private var query: String {
        func quoted(_ text: String) -> String {
            let plain = text.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespaces)
            return plain.contains(" ") ? "\"\(plain)\"" : plain
        }
        func day(_ date: Date) -> String {
            let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
            return "\(parts.year!)/\(parts.month!)/\(parts.day!)"
        }
        var parts: [String] = []
        for (name, value) in [("from", from), ("to", to), ("subject", subject), ("in", place)] where !quoted(value).isEmpty { parts.append("\(name):\(quoted(value))") }
        if !label.isEmpty { parts.append("label:\(label.lowercased().replacing(/[\s\/]/, with: "-"))") }
        if hasDates { parts += ["after:\(day(start))", "before:\(day(Calendar.current.date(byAdding: .day, value: 1, to: end)!))"] }
        if size > 0 { parts.append("larger:\(size)M") }
        if attachment { parts.append("has:attachment") }
        parts += without.split(separator: " ").map { "-\($0)" }
        let free = words.trimmingCharacters(in: .whitespaces)
        if !free.isEmpty { parts.append(free) }
        return parts.joined(separator: " ")
    }
}
