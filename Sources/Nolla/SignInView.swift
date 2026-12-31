import NollaCore
import SwiftUI

struct SignInView: View {
    @Environment(AppModel.self) private var app
    @State private var address = AppModel.shared.serverURL?.absoluteString ?? ""
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Platform.appIcon.resizable().frame(width: 96, height: 96).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Sign in to your mail server").font(Style.title(26))
                Text("Nolla reads mail through your own Inbox Zero server.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            TextField("Server", text: $address, prompt: Text("mail.example.com")).textFieldStyle(.roundedBorder).controlSize(.large)
                .onSubmit { signIn("google") }
                #if os(iOS)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
            #if os(macOS)
            let buttons = HStackLayout()
            #else
            let buttons = VStackLayout(alignment: .leading, spacing: 12)
            #endif
            buttons {
                Button("Sign In with Google") { signIn("google") }.buttonStyle(.glassProminent).filledTint()
                Button("Sign In with Microsoft") { signIn("microsoft") }.buttonStyle(.glass)
                if busy || app.erasing { ProgressView().controlSize(.small) }
            }
            .controlSize(.large).disabled(busy || address.isEmpty)
            if app.erasing { Text("Erasing the mail on this \(Platform.device)…").foregroundStyle(.secondary) }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
        .disabled(app.erasing)
        .frame(maxWidth: 400)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 460)
        #else
        .padding(24)
        #endif
        .navigationTitle("Sign In")
        .overlay(alignment: .bottom) { ToastView() }
    }

    private func signIn(_ provider: String) {
        guard let server = AppModel.server(from: address) else {
            problem = "Enter the address of your server, for example mail.example.com. It has to use https."
            return
        }
        problem = nil
        busy = true
        Task {
            defer { busy = false }
            do { try await app.signIn(server: server, provider: provider) } catch { app.show(error) }
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage(AppModel.remoteImagesKey) private var remoteImages = false
    @AppStorage(AppModel.notificationsKey) private var notifications = true
    @AppStorage(AppModel.languageKey) private var language = ""
    @State private var confirming = false
    @State private var loss = ""

    var body: some View {
        Form {
            Section("Reading") {
                Toggle("Always load remote images", isOn: $remoteImages)
                Text("Senders can see when and where you open mail with remote images.").font(.callout).foregroundStyle(.secondary)
                Picker("Translate mail to", selection: $language) {
                    Text("System Language").tag("")
                    Divider()
                    ForEach(["fi", "sv", "en", "de", "fr", "es", "it", "nl", "da", "nb", "et", "pl", "pt", "uk", "ja", "zh"], id: \.self) {
                        Text(Locale.current.localizedString(forLanguageCode: $0)?.capitalized ?? $0).tag($0)
                    }
                }
            }
            if let database = app.service?.database, !app.accounts.isEmpty { SignatureSettings(database: database) }
            AppearanceSettings()
            Section("Notifications") {
                Toggle("Notify about new mail", isOn: $notifications)
                if let service = app.service, notifications { NotificationSettings(service: service) }
            }
            #if os(macOS)
            DefaultMailApp()
            #endif
            if app.signedIn, let server = app.serverURL {
                Section("Server") {
                    LabeledContent("Address", value: server.host() ?? server.absoluteString)
                    Link("Rules, tabs and accounts in the web app", destination: server)
                    Button("Sign Out…") { Task { loss = await app.lossAtSignOut(); confirming = true } }
                }
            }
        }
        .formStyle(.grouped).windowSize(width: 460)
        #if os(macOS)
        .fixedSize(horizontal: false, vertical: true)
        #endif
        .confirmationDialog("Sign out of Nolla?", isPresented: $confirming) {
            Button("Sign Out", role: .destructive) { Task { await app.signOut(erase: true) } }
        } message: {
            Text("The copy of your mail on this \(Platform.device) is deleted. Mail on the server stays." + loss)
        }
    }
}
