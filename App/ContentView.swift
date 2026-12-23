import SonioxSpeech
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var session: SessionController
    @ObservedObject private var auth = ChatGPTAuth.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingSettings = false
    @State private var typedRequest = ""
    @State private var usesScreen = false

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 6) {
                Text("Stardive")
                    .font(.largeTitle.weight(.bold))
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        Button("Settings", systemImage: "gearshape") { showingSettings = true }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .accessibilityIdentifier("settings")
                            .disabled(!session.canConfigure)
                            .padding(.trailing, 20)
                    }
                Text(session.isRunning || session.isStarting || session.isAnswering ? session.label : "Tap Talk, then leave the app and speak.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 40)

            LevelBar(level: session.isRunning ? session.level : 0)
                .frame(height: 6)
                .padding(.horizontal, 48)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Color.clear.frame(height: 0).id("reply-top")
                        if let latest = session.replies.items.first {
                            ReplyCard(item: latest)
                            if session.replies.items.count > 1 {
                                DisclosureGroup("Earlier replies") {
                                    ForEach(session.replies.items.dropFirst()) { item in
                                        ReplyCard(item: item)
                                    }
                                }
                            }
                        }
                        if !session.isRunning && !session.isStarting {
                            ReplyBannerToggle()
                        }
                        sessionControls
                    }
                    .padding(.horizontal, 20)
                }
                .onChange(of: session.replies.items.first?.id) { _, _ in
                    proxy.scrollTo("reply-top", anchor: .top)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        ReplyBanners.shared.clear()
                        if !session.replies.items.isEmpty { proxy.scrollTo("reply-top", anchor: .top) }
                    }
                }
            }

            if !session.problem.isEmpty {
                Text(session.problem)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            requestField
            talkButton
        }
        .accessibilityHidden(showingSettings)
        .sheet(isPresented: $showingSettings) {
            SettingsView()
                .disabled(!session.canConfigure)
        }
        .onChange(of: session.canConfigure) { _, idle in
            if !idle { showingSettings = false }
        }
        .onChange(of: session.actionChoice) { session.settingsDidChange() }
        .onChange(of: session.voiceChoice) { session.settingsDidChange() }
    }

    @ViewBuilder private var sessionControls: some View {
        QuickProviderControls()
            .disabled(!session.canConfigure)
        ModelPickers()
            .disabled(!session.canConfigure)

        ForEach(Array(session.utterances.enumerated()), id: \.offset) { _, text in
            Text(text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
        if session.isRunning, session.phase == .listening, !session.heard.isEmpty, session.heard != session.utterances.last {
            Text(session.heard)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
    }

    private var requestField: some View {
        VStack(alignment: .leading, spacing: 6) {
            if session.isRunning {
                Toggle("Use screen and controls", isOn: $usesScreen)
                    .font(.footnote)
            }
            HStack {
                TextField(usesScreen && session.isRunning ? "Type a command" : "Type a question",
                          text: $typedRequest)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.send)
                    .onSubmit(sendRequest)
                    .accessibilityIdentifier("typed-request")
                Button("Send", systemImage: "arrow.up.circle.fill", action: sendRequest)
                    .labelStyle(.iconOnly)
                    .disabled(typedRequest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 24)
        .disabled(session.isAnswering || session.isStarting || session.isStopping || auth.isBusy)
    }

    private func sendRequest() {
        let text = typedRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        typedRequest = ""
        Task { await session.submit(text, askOnly: !usesScreen || !session.isRunning) }
    }

    private var talkButton: some View {
        Button {
            Task {
                if session.isRunning || session.isStarting { await session.stop() } else { await session.start() }
            }
        } label: {
            Label(buttonTitle, systemImage: session.isRunning || session.isStarting ? "stop.fill" : "waveform")
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        }
        .buttonStyle(.borderedProminent)
        .tint(session.isRunning || session.isStarting ? .red : .blue)
        .disabled(session.isStopping || session.isAnswering || auth.isBusy)
        .accessibilityIdentifier("talk-button")
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
    }

    private var buttonTitle: String {
        if session.isStarting { return "Cancel" }
        if session.isStopping { return "Stopping…" }
        return session.isRunning ? "Stop" : "Talk"
    }
}

struct ModelPickers: View {
    @EnvironmentObject private var session: SessionController
    @State private var showingActions = false

    private var actionTitle: String {
        if session.actionBackend != .openRouter {
            let model = session.directModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return model.isEmpty ? session.actionBackend.defaultModel : model
        }
        switch session.actionChoice {
        case .automatic: return "Automatic"
        case .model(let id): return session.actionCatalog.model(id).name
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                if session.actionBackend == .openRouter {
                    Button {
                        showingActions = true
                    } label: {
                        HStack {
                            Label("Actions", systemImage: "hand.tap")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(actionTitle)
                                .lineLimit(2)
                                .multilineTextAlignment(.trailing)
                                .foregroundStyle(.tint)
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.trailing, 8)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("action-model")
                    .sheet(isPresented: $showingActions) {
                        ActionModelPicker(catalog: session.actionCatalog)
                    }
                    .onChange(of: session.canConfigure) { _, idle in
                        if !idle { showingActions = false }
                    }
                } else if session.actionBackend != .chatGPT {
                    LabeledContent {
                        Text(actionTitle).lineLimit(2)
                    } label: {
                        Label("Actions", systemImage: "hand.tap")
                    }
                    .frame(minHeight: 48)
                }
                Divider()
                LabeledContent {
                    Picker("Voice input", selection: $session.voiceChoice) {
                        ForEach([VoiceChoice.automatic, .soniox, .apple], id: \.self) { choice in
                            Text(choice.title).tag(choice)
                        }
                        Section("OpenRouter · Live (alpha)") {
                            options(live: true)
                        }
                        Section("OpenRouter · After a pause") {
                            options(live: false)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("voice-model")
                } label: {
                    Label("Voice input", systemImage: "waveform")
                }
                .frame(minHeight: 48)
            }
            .pickerStyle(.menu)
            .buttonStyle(.borderless)
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))

            Text(hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
        }
    }

    private func options(live: Bool) -> some View {
        ForEach(OpenRouterSpeechRecognizer.Model.allCases.filter { $0.isLive == live }, id: \.self) { model in
            let choice = VoiceChoice.openRouter(model)
            Text(choice.title).tag(choice)
        }
    }

    private var hint: String {
        if session.isRunning { return "Stop the session to change models." }
        switch session.voiceChoice {
        case .automatic: return "Automatic uses Soniox when a key is available, otherwise Apple Speech."
        case .apple: return "Apple Speech uses on-device recognition when available."
        case .soniox: return "Live transcription with your Soniox key."
        case .openRouter(let model):
            return model.isLive
                ? "Live audio goes to OpenRouter. Requires Realtime access and bills while connected."
                : "OpenRouter transcribes each command after you pause. Use the Stop button for an immediate stop."
        }
    }
}

private struct LevelBar: View {
    let level: Float

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.12))
                Capsule()
                    .fill(.cyan)
                    .frame(width: max(6, proxy.size.width * CGFloat(level)))
                    .animation(.linear(duration: 0.1), value: level)
            }
        }
    }
}
