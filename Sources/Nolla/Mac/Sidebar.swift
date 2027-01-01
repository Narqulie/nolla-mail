import NollaCore
import SwiftUI

struct Sidebar: View {
    @Bindable var model: WindowModel
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var mode
    @Environment(AppModel.self) private var app
    @AppStorage("labelsExpanded") private var labelsExpanded = true
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        List(selection: Binding { model.isSearching ? nil : model.place } set: { place in
            guard let place else { return }
            model.searchText = ""
            model.place = place
        }) {
            Section {
                ForEach(Mailbox.allCases, id: \.self) { box in
                    Label(box.title, systemImage: box.icon)
                        .badge(box == .inbox ? model.unread[""] ?? 0 : 0)
                        .tag(Place.mailbox(box))
                    if box == .sent { Label { Text("Send Later") } icon: { Self.sendLater }.tag(Place.scheduled) }
                    if box == .all { Label("Attachments", systemImage: "paperclip").tag(Place.attachments) }
                }.listItemTint(tint)
            }
            Section(isExpanded: $labelsExpanded) {
                ForEach(model.labels, id: \.self) { Label($0, systemImage: "tag").tag(Place.label($0)) }.listItemTint(tint)
            } header: {
                HStack {
                    Text("Labels")
                    Spacer()
                    Button("New Label", systemImage: "plus") { naming = true }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("New Label")
                }
            }
        }
        .alert("New Label", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Create") {
                if let new = model.newLabel(name, apply: false) { model.createLabel(new, apply: false) }
                name = ""
            }
            Button("Cancel", role: .cancel) { name = "" }
        } message: {
            Text(model.accounts.count > 1 ? "It is made in \(model.accounts[0].account.email). Open another account to make it there." : "Use a slash to put it under another label.")
        }
        .safeAreaBar(edge: .top) { if app.accounts.count > 1 { accountMenu } }
        .safeAreaBar(edge: .bottom) { statusLine }
    }

    /// The sidebar shows no icon but an image. As a template it takes the colour of the others.
    private static let sendLater: Image = {
        // A view with a name: of "some View" the compiler cannot tell whether it may leave the main actor.
        struct Icon: View { var body: some View { Symbol(name: Symbol.sendLater).font(.system(size: 15)).padding(.trailing, 3).padding(.bottom, 2) } }
        let renderer = ImageRenderer(content: Icon())
        renderer.scale = 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true
        return Image(nsImage: image)
    }()

    private var tint: ListItemTint? { theme.scheme.colors(mode).map { .fixed($0.accent) } }

    private var accountMenu: some View {
        Menu {
            Button("All Accounts") { model.show(account: nil) }
            Divider()
            ForEach(app.accounts) { state in Button(state.account.email) { model.show(account: state.id) } }
        } label: {
            Text(app.accounts.first { $0.id == model.accountId }?.account.email ?? "All Accounts").lineLimit(1)
        }
        .menuStyle(.button).buttonStyle(.bordered).controlSize(.large)
        .padding(.horizontal, 12).padding(.bottom, 4)
    }

    /// Background work only. What needs the user is said above the list, since the foot of a window is easily off screen.
    @ViewBuilder private var statusLine: some View {
        let shown = model.accounts.compactMap { state in app.status[state.id].map { (state.account.email, $0) } }
        VStack(alignment: .leading, spacing: 6) {
            ForEach(shown, id: \.0) { email, status in
                switch status {
                case .ready, .problem, .offline: EmptyView()
                case .syncing:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Getting mail for \(email)")
                    }
                }
            }
            if shown.contains(where: { $0.1 == .offline }) { Label("Offline. Changes are sent later.", systemImage: "wifi.slash") }
        }
        .font(.subheadline).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}
