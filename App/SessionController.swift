import ActionModels
import AgentLoop
import AVFoundation
import Combine
import Foundation
import RunnerClient
import SonioxSpeech
import StardiveProtocol

/// One voice session: microphone and speech in, actions on the phone, Dynamic Island out.
@MainActor
final class SessionController: ObservableObject {
    typealias Phase = StardiveActivityAttributes.Phase

    enum Failure: Error, CustomStringConvertible {
        case microphoneDenied
        case noModelKey
        case missingKey(String)
        case signInRequired

        var description: String {
            switch self {
            case .signInRequired: "Tap Continue with ChatGPT to connect your plan."
            case .microphoneDenied: "Microphone access was denied."
            case .noModelKey: "Add an API key for your actions provider in Settings."
            case .missingKey(let provider): "Missing \(provider) API key. Add it in Settings or choose another model."
            }
        }
    }

    static let shared = SessionController()

    let actionCatalog = ActionCatalog()
    @Published var actionBackend = ActionBackend(rawValue: UserDefaults.standard.string(forKey: "actionBackend") ?? "") ?? .openRouter {
        didSet {
            UserDefaults.standard.set(actionBackend.rawValue, forKey: "actionBackend")
            settingsDidChange()
        }
    }
    @Published var directModels = UserDefaults.standard.dictionary(forKey: "directActionModels") as? [String: String] ?? [:] {
        didSet {
            UserDefaults.standard.set(directModels, forKey: "directActionModels")
            settingsDidChange()
        }
    }
    var directModel: String {
        directModels[actionBackend.rawValue] ?? ""
    }

    @Published var actionChoice = ActionChoice(rawValue: UserDefaults.standard.string(forKey: "actionModel") ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(actionChoice.rawValue, forKey: "actionModel") }
    }
    @Published var voiceChoice = VoiceChoice(rawValue: UserDefaults.standard.string(forKey: "voiceModel") ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(voiceChoice.rawValue, forKey: "voiceModel") }
    }
    @Published var watchesScreen = UserDefaults.standard.bool(forKey: "watchesScreen") {
        didSet { UserDefaults.standard.set(watchesScreen, forKey: "watchesScreen") }
    }
    @Published var skipActionCountdowns = UserDefaults.standard.bool(forKey: "skipActionCountdowns") {
        didSet { UserDefaults.standard.set(skipActionCountdowns, forKey: "skipActionCountdowns") }
    }
    @Published private(set) var isStarting = false
    @Published private(set) var isStopping = false
    @Published private(set) var isRunning = false
    var canConfigure: Bool { !isRunning && !isStarting && !isStopping && !isAnswering }
    @Published private(set) var phase: Phase = .listening
    @Published private(set) var label = "Idle"
    @Published private(set) var heard = ""
    @Published private(set) var utterances: [String] = []
    @Published private(set) var isAnswering = false
    @Published private(set) var replies = SessionReplies()
    @Published private(set) var problem = ""
    @Published private(set) var level: Float = 0

    private let mic = MicCapture()
    private var appleSpeech: SpeechPipeline?
    private var inputMonitor: AudioInputMonitor?
    private var speechTask: Task<Void, Never>?
    private var speechName = "off"
    private let island = IslandController()
    private var recognizer: (any SpeechRecognizing)?
    private var loop: AgentLoop?
    private var phone: RunnerClient?
    private var work: [Task<Void, Never>] = []
    private var meter: Timer?
    private var startup: Task<Void, Error>?
    private var startedAt: Date?
    private var modelName = ""
    private var lastTask: TaskMetrics?
    private var log = SessionLog()

    private init() {
        NotificationCenter.default.addObserver(forName: .stardiveStopRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.stop() }
        }
        NotificationCenter.default.addObserver(forName: .stardiveCancelRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.loop?.cancelPendingConfirmation() }
        }
    }

    // MARK: - Lifecycle

    func settingsDidChange() {
        if canConfigure { problem = "" }
    }

    /// `listening: false` starts a test session: the microphone runs only to keep the app alive
    /// in the background, and nothing it picks up is recognised or sent anywhere.
    func start(listening: Bool = true) async {
        guard canConfigure else { return }
        isStarting = true
        defer {
            startup = nil
            isStarting = false
        }
        problem = ""
        utterances = []
        replies = SessionReplies()
        ReplyBanners.shared.clear()
        lastTask = nil
        log.add("session started")
        phase = .thinking
        label = "Starting"
        heard = ""
        let startup = Task {
            let model = try makeModel()
            if listening { try prepareSpeech() }
            guard await AVAudioApplication.requestRecordPermission() else { throw Failure.microphoneDenied }
            try Task.checkCancellation()
            await island.start(.init(phase: .thinking, label: "Starting", heard: ""))
            try Task.checkCancellation()
            let phone = try await connectRunner()
            try Task.checkCancellation()
            self.phone = phone
            var config = AgentLoopConfig()
            if skipActionCountdowns { config.confirmationSeconds = 0 }
            if watchesScreen { config.glanceFreshness = 1.4 }
            let loop = AgentLoop(phone: LoggedPhone(phone: phone, log: log), model: model, config: config)
            self.loop = loop
            modelName = model.name
            if listening {
                try await startListening(loop: loop)
            } else {
                try mic.start()
                log.add("test session: speech is not recognised")
            }
            follow(loop)
            if watchesScreen, listening {
                work.append(Task { [weak self] in
                    while !Task.isCancelled, let self, self.loop === loop {
                        await loop.refreshScreenContext()
                        try? await Task.sleep(for: .milliseconds(850))
                    }
                })
            }
        }
        self.startup = startup
        do {
            try await startup.value
            if startup.isCancelled { throw CancellationError() }
        } catch {
            if !startup.isCancelled { problem = describe(error) }
            await teardown()
            await island.end()
            label = "Idle"
            return
        }

        isRunning = true
        monitorInput(listening: listening)
        startedAt = .now
        if !island.lastError.isEmpty { problem = island.lastError }
        meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                let stats = self.mic.stats
                self.inputMonitor?.check(buffers: stats.buffers)
                if self.inputMonitor?.paused == false, self.level != stats.level {
                    self.level = stats.level
                }
            }
        }
    }

    func stop() async {
        if let startup {
            startup.cancel()
            await recognizer?.stop()
            return
        }
        guard isRunning else { return }
        isStopping = true
        defer { isStopping = false }
        isRunning = false
        await teardown()
        level = 0
        label = "Idle"
        await island.end()
    }

    private func teardown() async {
        meter?.invalidate()
        meter = nil
        inputMonitor?.stop()
        inputMonitor = nil
        work.forEach { $0.cancel() }
        work = []
        let recognizer = detachInput()
        speechName = "off"
        let previous = loop
        loop = nil
        phone = nil
        await previous?.stop()
        await recognizer?.stop()
    }

    private func detachInput() -> (any SpeechRecognizing)? {
        speechTask?.cancel()
        speechTask = nil
        mic.stop()
        appleSpeech?.stop()
        appleSpeech = nil
        let previous = recognizer
        recognizer = nil
        return previous
    }

    private func monitorInput(listening: Bool) {
        inputMonitor = AudioInputMonitor(engine: { [weak self] in self?.mic.engine }, pause: { [weak self] in
            guard let self, let loop = self.loop else { return }
            // Never join the start of a command from the old route to speech after the gap.
            let previous = self.detachInput()
            self.level = 0
            self.show(.thinking, "Mic paused", heard: "Waiting for microphone input.")
            Task {
                await loop.stop()
                await previous?.stop()
            }
        }, resume: { [weak self] in
            guard let self, self.isRunning, let loop = self.loop else { throw CancellationError() }
            if listening {
                try self.prepareSpeech()
                try await self.startListening(loop: loop)
            } else {
                try self.mic.start()
            }
            self.show(.listening, "Listening", heard: "")
        }, fail: { [weak self] message in
            guard let self, let loop = self.loop else { return }
            self.problem = message
            Task { [weak self] in
                guard self?.loop === loop else { return }
                await self?.stop()
            }
        })
    }

    // MARK: - Parts

    /// Only Automatic may send a request to a different model after a failure.
    private func makeModel() throws -> any ActionModel {
        let log = log
        func logged(_ model: ChatCompletionsActionModel) -> LoggedActionModel {
            LoggedActionModel(model: model, log: log)
        }
        if actionBackend == .chatGPT {
            let auth = ChatGPTAuth.shared
            guard auth.isSignedIn else { throw Failure.signInRequired }
            let sessionID = auth.sessionID
            return RetryingActionModel(ChatGPTActionModel(model: directModel, route: auth.route) {
                try await auth.accessToken(for: sessionID)
            })
        }
        if actionBackend != .openRouter {
            guard let provider = actionBackend.keyProvider, let key = SecretStore.get(provider.account) else {
                throw Failure.missingKey(actionBackend.rawValue)
            }
            guard let config = actionBackend.configuration(apiKey: key, model: directModel) else {
                throw Failure.noModelKey
            }
            return RetryingActionModel(logged(ChatCompletionsActionModel(config)))
        }
        let primary: (any ActionModel)?
        let secondary: (any ActionModel)?
        if let openRouter = SecretStore.get(.openrouter) {
            let models = actionCatalog.actionModels(for: actionChoice, apiKey: openRouter)
            primary = RetryingActionModel(logged(models.primary))
            secondary = models.fallback.map(logged)
        } else {
            guard actionChoice == .automatic else { throw Failure.missingKey("OpenRouter") }
            primary = SecretStore.get(.cerebras).map { RetryingActionModel(logged(.inkling(apiKey: $0))) }
            secondary = SecretStore.get(.gmi).map { logged(.terra(apiKey: $0)) }
        }
        switch (primary, secondary) {
        case let (primary?, secondary?): return FallbackActionModel(primary: primary, secondary: secondary)
        case let (model?, nil), let (nil, model?): return model
        case (nil, nil): throw Failure.noModelKey
        }
    }

    /// Uses the stored pairing with the on-phone runner, or asks the user to approve a new one.
    private func connectRunner() async throws -> RunnerClient {
        if let stored = SecretStore.get(.runner),
           let credentials = try? JSONDecoder().decode(RunnerCredentials.self, from: Data(stored.utf8)) {
            let client = RunnerClient(credentials: credentials)
            do {
                _ = try await client.call("device_info")
                return client
            } catch RunnerError.unauthorized {
                // The runner no longer knows this key; pair again below.
                SecretStore.remove(.runner)
            }
        }
        show(.confirming, "Pairing", heard: "Allow the pairing request notification from the runner.")
        let client = RunnerClient(credentials: nil)
        let credentials = try await client.pair(clientName: "Stardive")
        SecretStore.set(String(decoding: try JSONEncoder().encode(credentials), as: UTF8.self), for: .runner)
        show(.thinking, "Starting", heard: "")
        return client
    }

    private func prepareSpeech() throws {
        switch voiceChoice {
        case .automatic, .soniox:
            if let key = SecretStore.get(.soniox) {
                recognizer = SonioxSpeechRecognizer(apiKey: key)
                speechName = "soniox"
            } else if voiceChoice == .soniox {
                throw Failure.missingKey("Soniox")
            } else {
                speechName = "apple"
            }
        case .apple:
            speechName = "apple"
        case .openRouter(let model):
            guard let key = SecretStore.get(.openrouter) else { throw Failure.missingKey("OpenRouter") }
            recognizer = OpenRouterSpeechRecognizer(apiKey: key, model: model)
            speechName = model.rawValue
        }
    }

    private func startListening(loop: AgentLoop) async throws {
        guard let recognizer else {
            try await SpeechPipeline.requestPermissions()
            try Task.checkCancellation()
            let appleSpeech = SpeechPipeline()
            self.appleSpeech = appleSpeech
            appleSpeech.onPartial = { [weak self, weak appleSpeech] text in
                Task { @MainActor in
                    guard let appleSpeech, self?.appleSpeech === appleSpeech else { return }
                    await self?.receive(.partial(text), from: loop)
                }
            }
            appleSpeech.onUtterance = { [weak self, weak appleSpeech] text in
                Task { @MainActor in
                    guard let appleSpeech, self?.appleSpeech === appleSpeech else { return }
                    await self?.receive(.utterance(text), from: loop)
                }
            }
            try mic.start(.native(appleSpeech.append))
            try appleSpeech.start()
            return
        }
        try await recognizer.start(sampleRate: MicCapture.outputSampleRate)
        try Task.checkCancellation()
        speechTask = Task { [weak self] in
            for await event in recognizer.events {
                guard !Task.isCancelled else { break }
                await self?.receive(event, from: loop)
            }
        }
        try mic.start(.pcm16 { audio in recognizer.append(pcm16: audio) })
    }

    private func follow(_ loop: AgentLoop) {
        work.append(Task { [weak self] in
            for await status in loop.statuses {
                guard !Task.isCancelled else { break }
                self?.apply(status)
            }
        })
        work.append(Task { [weak self] in
            for await metrics in loop.metrics {
                guard !Task.isCancelled else { break }
                self?.lastTask = metrics
                let early = metrics.startedEarlyBy > 0
                    ? String(format: ", started %.2f s before the sentence ended (%d early calls)", metrics.startedEarlyBy, metrics.earlyModelCalls)
                    : ""
                self?.log.add("task \(metrics.outcome): \(metrics.actions) actions, \(metrics.modelCalls) model calls, \(String(format: "%.2f", metrics.totalTime)) s after the sentence\(early)")
            }
        })
    }

    // MARK: - Events

    private func receive(_ event: SpeechEvent, from loop: AgentLoop) async {
        guard self.loop === loop else { return }
        switch event {
        case .partial(let text):
            if phase == .listening { show(.listening, "Listening", heard: text) }
            await loop.handle(partial: text)
        case .utterance(let text):
            utterances.append(text)
            log.add("heard: \(text)")
            await loop.handle(utterance: text)
        case .failed(let reason):
            log.add("speech failed: \(reason)")
            problem = reason
            await stop()
        }
    }

    func submit(_ text: String, askOnly: Bool) async {
        guard !isAnswering, !isStarting, !isStopping else { return }
        if isRunning, let loop {
            if askOnly {
                utterances.append(text)
                await loop.handle(question: text)
            } else {
                await inject(utterance: text)
            }
            return
        }
        guard askOnly else { return }
        isAnswering = true
        label = "Thinking"
        utterances.append(text)
        defer {
            label = "Idle"
            isAnswering = false
        }
        do {
            let answer = try await AgentLoop.answer(text, model: makeModel())
            replies.receive(.init(phase: .acting, label: "Answering", detail: answer))
            replies.receive(.init(phase: .done, label: "Done", detail: answer))
        } catch {
            replies.receive(.init(phase: .error, label: "Model Error", detail: describe(error)))
        }
    }

    /// Sends text through the loop as if it had been spoken. For tests.
    func inject(utterance text: String) async {
        guard let loop, !text.isEmpty else { return }
        utterances.append(text)
        log.add("injected: \(text)")
        await loop.handle(utterance: text)
    }

    /// Sends an unfinished transcript through the loop as if the user were still speaking. For tests.
    func inject(partial text: String) async {
        guard let loop, !text.isEmpty else { return }
        if phase == .listening { show(.listening, "Listening", heard: text) }
        await loop.handle(partial: text)
    }

    /// What the session sees on the phone right now: the numbered element list the model would
    /// get, and how long the read took. For tests.
    func look() async -> [String: Any] {
        guard let phone else { return ["error": "no session is running"] }
        let began = Date()
        do {
            let seen = try await phone.observe(includeImage: true)
            return [
                "took_ms": Int(Date().timeIntervalSince(began) * 1000),
                "app": seen.appBundleID,
                "size": [seen.width, seen.height],
                "image_bytes": seen.jpeg?.count ?? 0,
                "elements": seen.elements.map { "\($0.index) \($0.kind) \"\($0.label)\" at \(Int($0.x + $0.width / 2)),\(Int($0.y + $0.height / 2))" },
            ]
        } catch {
            return ["error": String(describing: error)]
        }
    }

    func cancelConfirmation() async {
        await loop?.cancelPendingConfirmation()
    }

    private func apply(_ status: AgentStatus) {
        guard inputMonitor?.paused != true else { return }
        if let item = replies.receive(status) {
            ReplyBanners.shared.send(item)
        }
        let phase = Phase(rawValue: status.phase.rawValue) ?? .listening
        let detail = status.detail.isEmpty ? (utterances.last ?? "") : status.detail
        show(phase, status.label, heard: detail, countdown: status.countdown.map { Int($0.rounded(.up)) })
    }

    private func show(_ phase: Phase, _ label: String, heard: String, countdown: Int? = nil) {
        self.phase = phase
        self.label = label
        self.heard = heard
        island.set(.init(phase: phase, label: label, heard: String(heard.prefix(220)), countdown: countdown))
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    // MARK: - Status

    var recentTaps: [String] { log.recentTaps }

    func clearTaps() { log.clearTaps() }

    /// A snapshot for the debug server and for tests.
    func status() -> [String: Any] {
        let audio = mic.stats
        var result: [String: Any] = [
            "running": isRunning,
            "phase": phase.rawValue,
            "label": label,
            "heard": heard,
            "utterances": utterances,
            "problem": problem,
            "audio_buffers": audio.buffers,
            "audio_level": audio.level,
            "model": modelName,
            "speech": speechName,
            "island_showing": island.isShowing,
            "island_updates": island.updatesSent,
            "island_error": island.lastError,
            "uptime_s": startedAt.map { Date.now.timeIntervalSince($0) } ?? 0,
            "app_state": AppState.current,
            "secrets": SecretStore.present,
            "log": log.recent,
        ]
        if let task = lastTask {
            result["last_task"] = [
                "instruction": task.instruction,
                "outcome": "\(task.outcome)",
                "first_action_emitted_s": task.firstActionEmittedAfter ?? -1,
                "first_action_performed_s": task.firstActionPerformedAfter ?? -1,
                "model_calls": task.modelCalls,
                "early_model_calls": task.earlyModelCalls,
                "started_early_by_s": task.startedEarlyBy,
                "actions": task.actions,
                "total_s": task.totalTime,
                "model_first_action_ms": task.modelTimings.map(\.firstActionMs),
                "model_first_token_ms": task.modelTimings.map(\.firstTokenMs),
            ] as [String: Any]
        }
        return result
    }
}
