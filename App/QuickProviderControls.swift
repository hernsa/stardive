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
                    Label("Using ChatGPT plan", systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                    Spacer()
                    Button("Sign out") { confirmLogout = true }
                        .font(.subheadline)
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
                    Task { await auth.signIn() }
                } label: {
                    Text("Continue with ChatGPT").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                if auth.hasRegistration {
                    Button("Use another workspace") {
                        Task { await auth.signIn(newWorkspace: true) }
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
                let token = try await auth.accessToken()
                let entries = try await ChatGPTActionModel.catalog(accessToken: token)
                try Task.checkCancellation()
                models = entries
                loadFailed = entries.isEmpty
            } catch {
                if !Task.isCancelled { loadFailed = true }
            }
        }
    }
}
