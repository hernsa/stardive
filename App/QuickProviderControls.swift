import ActionModels
import SwiftUI

struct ProviderPickerRow: View {
    @EnvironmentObject private var session: SessionController
    @ObservedObject private var auth = ChatGPTAuth.shared

    var body: some View {
        LabeledContent {
            Picker("Actions provider", selection: $session.actionBackend) {
                ForEach(ActionBackend.allCases, id: \.self) { backend in
                    Text(backend.title).tag(backend)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .accessibilityIdentifier("actions-provider")
        } label: {
            Label("Provider", systemImage: "square.stack.3d.up")
        }
        .disabled(auth.isBusy || !session.canConfigure)
    }
}

struct QuickProviderControls: View {
    @EnvironmentObject private var session: SessionController
    @State private var editing = false
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ProviderPickerRow()
            Divider()
            if let provider = session.actionBackend.keyProvider {
                Button {
                    saved = SecretStore.get(provider.account) != nil
                    editing = true
                } label: {
                    Label(saved ? "Manage \(provider.rawValue) key" : "Add \(provider.rawValue) key",
                          systemImage: saved ? "key.fill" : "key")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .sheet(isPresented: $editing) {
                    NavigationStack {
                        KeyEditor(provider: provider, saved: $saved)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { editing = false }
                                }
                            }
                    }
                }
            } else {
                ChatGPTControls()
            }
        }
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .onChange(of: session.actionBackend, initial: true) { _, backend in
            saved = backend.keyProvider.flatMap { SecretStore.get($0.account) } != nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .providerKeysChanged)) { _ in
            saved = session.actionBackend.keyProvider.flatMap { SecretStore.get($0.account) } != nil
        }
    }
}

extension Notification.Name {
    static let providerKeysChanged = Notification.Name("Stardive.ProviderKeysChanged")
}

struct ChatGPTControls: View {
    @EnvironmentObject private var session: SessionController
    @ObservedObject private var auth = ChatGPTAuth.shared
    @State private var models: [ChatGPTActionModel.Entry] = []
    @State private var loadFailed = false
    @State private var reload = 0
    @State private var rename = false
    @State private var label = ""
    @State private var confirmLogout = false

    private var selection: Binding<String> {
        Binding(get: { session.directModels[ActionBackend.chatGPT.rawValue] ?? "" },
                set: { session.directModels[ActionBackend.chatGPT.rawValue] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if auth.signingOut {
                ProgressView("Signing out…")
            } else if auth.isBusy {
                HStack {
                    ProgressView()
                    Text("Signing in…")
                    Spacer()
                    Button("Cancel") { auth.cancel() }
                }
            } else if auth.isSignedIn {
                HStack {
                    Label(auth.isCodex ? "Codex browser (legacy)" : "Using ChatGPT plan", systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                    Spacer()
                    Button("Sign out") { confirmLogout = true }
                        .font(.subheadline)
                }
                Button {
                    label = auth.activeLabel
                    rename = true
                } label: {
                    Label(auth.activeLabel, systemImage: "pencil")
                }
                .disabled(auth.isCodex)
                .alert("Name this workspace", isPresented: $rename) {
                    TextField("Workspace name", text: $label)
                    Button("Save") { auth.rename(label) }
                        .disabled(label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  auth.labels.contains(label.trimmingCharacters(in: .whitespacesAndNewlines)) ||
                                  label.count > 40)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Choose a unique name for this iPhone. This won’t rename anything in ChatGPT.")
                }
                Picker("Actions", selection: selection) {
                    Text("Automatic").tag("")
                    if !selection.wrappedValue.isEmpty,
                       !models.contains(where: { $0.slug == selection.wrappedValue }) {
                        Text(selection.wrappedValue).tag(selection.wrappedValue)
                    }
                    ForEach(models, id: \.slug) { model in
                        Text(model.displayName).tag(model.slug)
                    }
                }
                .pickerStyle(.menu)
                if loadFailed {
                    Text("Couldn’t load plan models. Check your connection and workspace access.")
                        .font(.footnote)
                    Button("Retry") { reload += 1 }
                }
            } else {
                Button {
                    Task { await auth.signIn(savedLabel: auth.activeLabel) }
                } label: {
                    Text("Continue with ChatGPT").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button("Codex browser (legacy)") {
                    selection.wrappedValue = ""
                    Task { await auth.signIn(legacy: true) }
                }
                .buttonStyle(.bordered)
                Text("Legacy sign-in may appear as Codex in your browser. Use it only if you started this login in Stardive.")
                    .font(.footnote).foregroundStyle(.secondary)
                if !auth.labels.isEmpty {
                    Text("Last used · \(auth.activeLabel)").font(.footnote)
                    Menu("Use another workspace") {
                        ForEach(auth.labels, id: \.self) { name in
                            Button(name) { Task { await auth.signIn(savedLabel: name) } }
                        }
                        Button("Add workspace") { Task { await auth.signIn() } }
                    }
                }
                Text("Allow plan usage when prompted. OpenAI receives your commands and screen content during actions. Voice input is configured separately.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error = auth.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        .buttonStyle(.borderless)
        .confirmationDialog("Sign out on this iPhone?", isPresented: $confirmLogout) {
            Button("Sign out", role: .destructive) {
                auth.signOut()
                selection.wrappedValue = ""
            }
        }
        .onChange(of: auth.isSignedIn) { session.settingsDidChange() }
        .task(id: auth.isSignedIn ? reload : -1) {
            models = []
            loadFailed = false
            guard auth.isSignedIn else { return }
            do {
                let route = auth.route
                let token = try await auth.accessToken(for: auth.sessionID)
                let entries = try await ChatGPTActionModel.catalog(accessToken: token, route: route)
                try Task.checkCancellation()
                models = entries
                loadFailed = entries.isEmpty
            } catch {
                if !Task.isCancelled { loadFailed = true }
            }
        }
    }
}
