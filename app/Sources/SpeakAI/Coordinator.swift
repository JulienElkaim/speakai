import Cocoa
import AVFoundation

/// The voice state machine:  idle → listening(lang) → processing → idle   |   idle → speaking(lang) → idle
@MainActor
final class Coordinator: ObservableObject {
    enum State: Equatable { case idle, listening(Lang), paused(Lang), processing, speaking(Lang) }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastText: String = ""
    @Published private(set) var speechPaused = false

    let settings: SettingsStore
    let server: ServerManager
    let recorder = AudioRecorder()
    let hotkeys = HotkeyManager()
    let inserter = TextInserter()
    let island: IslandController
    let speech: SystemSpeech
    let neural: NeuralSpeech
    private var neuralActive = false
    private var waitingPhase: IslandPhase = .speaking     // what the island shows when reading resumes: still preparing, or speaking
    let selection: SelectionReader
    private var capturingSelection = false
    private var maxRecordingWork: DispatchWorkItem?
    private var processTask: Task<Void, Never>?

    init(settings: SettingsStore, server: ServerManager) {
        self.settings = settings
        self.server = server
        self.island = IslandController(meter: recorder.meter)
        self.speech = SystemSpeech(meter: recorder.meter)
        self.neural = NeuralSpeech(meter: recorder.meter, server: server)
        self.selection = SelectionReader(inserter: inserter)
        hotkeys.onTrigger = { [weak self] lang in self?.trigger(lang) }
        hotkeys.onReadAloud = { [weak self] in self?.readAloud() }
        hotkeys.onEscape = { [weak self] in self?.cancel() }
        hotkeys.onSpace = { [weak self] in self?.togglePause() }
        applyConfig()
    }

    var config: AppConfig { settings.config }

    func applyConfig() {
        hotkeys.enShortcut = config.enShortcut
        hotkeys.frShortcut = config.frShortcut
        hotkeys.ttsShortcut = config.ttsShortcut
        if config.enabled { hotkeys.start() } else { hotkeys.stop() }
    }

    // MARK: trigger handling
    func trigger(_ lang: Lang) {
        guard config.enabled else { return }
        switch state {
        case .idle: start(lang)
        case .listening(let current):
            if current == lang { stop(lang) } else { switchLanguage(to: lang) }
        case .paused(let current):
            if current == lang { stop(lang) } else { state = .paused(lang); island.setLang(lang); beep("Pop") }
        case .processing: NSSound.beep()
        case .speaking: stopSpeaking(); start(lang)          // a dictation key interrupts the reading
        }
    }

    // MARK: read aloud
    /// F17 (configurable): read the current text selection aloud; press again to stop.
    func readAloud() {
        guard config.enabled, !capturingSelection else { return }
        switch state {
        case .speaking: stopSpeaking(); return
        case .idle: break
        default: NSSound.beep(); return
        }
        capturingSelection = true
        // A cloned voice needs its engine in memory (≈ 30 s cold): start loading it right away, while we read the selection.
        let warm = [config.ttsVoiceFr, config.ttsVoiceEn].first(where: VoiceLibrary.isClone)
        if let warm, !server.ttsLoaded { server.ttsWarmup(voice: warm) }
        Task { @MainActor in
            defer { capturingSelection = false }
            guard let text = await selection.read() else {
                island.show(.notice("No text selected"), lang: .en)
                island.close(after: 1.8)
                return
            }
            speakText(text, lang: LanguageGuess.detect(text), natural: config.ttsNatural)
        }
    }

    /// Reads a short sample with the configured voice (Settings → Read aloud).
    func previewVoice(_ lang: Lang) {
        guard state == .idle else { return }
        speakText(lang == .fr ? "Bonjour, voici la voix utilisée pour lire vos textes à voix haute."
                              : "Hello, this is the voice used to read your texts aloud.", lang: lang)
    }

    /// `natural`: the local LLM first rewrites the text for the ear (lists, code, tables…). Otherwise it is read exactly as written.
    private func speakText(_ text: String, lang: Lang, natural: Bool = false) {
        guard state == .idle else { return }
        state = .speaking(lang); speechPaused = false
        Log.app("read aloud: lang=\(lang.code) chars=\(text.count)\(natural ? " natural" : "")")
        hotkeys.escapeArmed = true; hotkeys.spaceArmed = true
        let voice = lang == .fr ? config.ttsVoiceFr : config.ttsVoiceEn
        let body = String(text.prefix(20_000))
        waitingPhase = natural ? .vocalizing : .preparing
        if VoiceLibrary.isClone(voice) {
            neuralActive = true
            island.show(waitingPhase, lang: lang)
            neural.speak(body, lang: lang, voice: voice, rate: config.ttsRate, natural: natural,
                         started: { [weak self] in self?.speechStarted() },
                         done: { [weak self] error in
                guard let self, case .speaking = self.state else { return }
                if let error {                       // the cloned voice failed: fall back to the system voice instead of staying silent
                    Log.app("neural voice failed (\(error)) → system voice")
                    self.neuralActive = false
                    self.speakWithSystemVoice(body, lang: lang, voiceID: "", natural: natural)
                } else { self.endSpeaking(closeAfter: 0.35) }
            })
        } else {
            neuralActive = false
            island.show(natural ? waitingPhase : .speaking, lang: lang)
            speakWithSystemVoice(body, lang: lang, voiceID: voice, natural: natural)
        }
    }

    private func speakWithSystemVoice(_ text: String, lang: Lang, voiceID: String, natural: Bool) {
        let asWritten: () -> Void = { [weak self] in
            guard let self else { return }
            self.speechStarted()
            self.speech.speak(text, lang: lang, voiceID: voiceID, rate: self.config.ttsRate) { [weak self] in self?.endSpeaking(closeAfter: 0.35) }
        }
        guard natural else { return asWritten() }
        speech.speak(stream: server.vocalize(text, lang: lang), lang: lang, voiceID: voiceID, rate: config.ttsRate,
                     started: { [weak self] in self?.speechStarted() },
                     done: { [weak self] error in
            guard let self, case .speaking = self.state else { return }
            if let error {                           // never stay silent: read the original text instead
                Log.app("natural reading failed (\(error.localizedDescription)) → reading as written")
                asWritten()
            } else { self.endSpeaking(closeAfter: 0.35) }
        })
    }

    /// The first words are ready. If the user paused while waiting, stay paused until they resume.
    private func speechStarted() {
        waitingPhase = .speaking
        if !speechPaused { island.update(.speaking) }
    }

    func stopSpeaking() {
        Log.app("read aloud: stopped by user")
        neural.stop(silently: true)
        speech.stop(silently: true)
        endSpeaking(closeAfter: 0)
    }

    private func endSpeaking(closeAfter delay: TimeInterval) {
        guard case .speaking = state else { return }
        Log.app("read aloud: ended")
        hotkeys.escapeArmed = false; hotkeys.spaceArmed = false
        speechPaused = false
        state = .idle
        island.close(after: delay)
    }

    /// Space: freeze the recording (mic released) so you can think, then pick up where you left off.
    func togglePause() {
        switch state {
        case .listening(let l):
            recorder.pause()
            state = .paused(l)
            island.update(.paused)
            beep("Pop")
        case .paused(let l):
            do { try recorder.start(keep: true) } catch {
                island.update(.error("Can't open the microphone")); cancel(); return
            }
            state = .listening(l)
            island.update(.listening)
            server.warmup(stt: true, llm: config.refineEnabled)   // in case the models went to sleep meanwhile
            beep("Tink")
        case .speaking:
            if speechPaused { neuralActive ? neural.resume() : speech.resume(); speechPaused = false; island.update(waitingPhase) }
            else { neuralActive ? neural.pause() : speech.pause(); speechPaused = true; island.update(.paused) }
        default: break
        }
    }

    private func start(_ lang: Lang) {
        Task { @MainActor in
            guard await AudioRecorder.requestMic() else {
                island.show(.error("Microphone access needed"), lang: lang)
                island.close(after: 3)
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                return
            }
            guard state == .idle else { return }
            do { try recorder.start() } catch {
                island.show(.error("Can't open the microphone"), lang: lang)
                island.close(after: 3)
                return
            }
            state = .listening(lang)
            hotkeys.escapeArmed = true
            hotkeys.spaceArmed = true
            island.show(.listening, lang: lang)
            beep("Tink")
            inserter.primeFrontmostApp()
            // Load the models while the user is still talking.
            server.warmup(stt: true, llm: config.refineEnabled)
            let w = DispatchWorkItem { [weak self] in
                if case .listening(let l) = self?.state { self?.stop(l) }
                else if case .paused(let l) = self?.state { self?.stop(l) }
            }
            maxRecordingWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: w)
        }
    }

    private func switchLanguage(to lang: Lang) {
        state = .listening(lang)
        island.setLang(lang)
        beep("Pop")
    }

    /// Esc: drop the recording, or abort transcription / reformulation in flight.
    func cancel() {
        switch state {
        case .listening, .paused:
            maxRecordingWork?.cancel()
            recorder.stop()
            hotkeys.escapeArmed = false; hotkeys.spaceArmed = false
            state = .idle
            island.close()
        case .processing:
            processTask?.cancel(); processTask = nil
            hotkeys.escapeArmed = false
            state = .idle
            island.update(.notice("Cancelled"))
            island.close(after: 0.8)
        case .speaking: stopSpeaking()
        case .idle: break
        }
    }

    private func stop(_ lang: Lang) {
        maxRecordingWork?.cancel()
        hotkeys.spaceArmed = false
        let samples = recorder.stop()
        state = .processing
        beep("Pop")
        processTask = Task { await process(samples, lang: lang) }
    }

    // MARK: pipeline
    private func finish(after delay: TimeInterval) {
        hotkeys.escapeArmed = false
        state = .idle
        island.close(after: delay)
    }

    private func fail(_ message: String, lang: Lang, notice: Bool = false) {
        island.update(notice ? .notice(message) : .error(message))
        finish(after: 2.2)
    }

    private func process(_ raw: [Float], lang: Lang) async {
        let audio = AudioRecorder.trimSilence(raw)
        guard Double(audio.count) / 16_000 > 0.3, AudioRecorder.rms(audio) > 0.004 else {
            return fail("No speech detected", lang: lang, notice: true)
        }
        do {
            if !server.isRunning {
                island.update(.loading)
                try await server.waitUntilReady()
            }
            island.update(.transcribing)
            let text = try await server.transcribe(audio, lang: lang)
            guard !Task.isCancelled else { return }
            guard !text.isEmpty else { return fail("Didn't catch that", lang: lang, notice: true) }

            var final = text
            let words = text.split(whereSeparator: \.isWhitespace).count
            if config.refineEnabled, words >= config.minWordsToRefine {
                island.update(.reformulating)
                if let r = try? await server.refine(text, lang: lang), !r.isEmpty { final = r }
                guard !Task.isCancelled else { return }
            }
            lastText = final

            island.update(.writing)
            hotkeys.escapeArmed = false   // too late to cancel once we start typing
            let result = await inserter.insert(final, config: config)
            switch result {
            case .pasted: island.update(.done); finish(after: 0.9)
            case .copied: island.update(.copied); finish(after: 2.4)
            }
        } catch {
            guard !Task.isCancelled else { return }
            fail("Voice engine unavailable", lang: lang)
        }
    }

    func copyLast() {
        guard !lastText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastText, forType: .string)
    }

    private func beep(_ name: String) {
        guard config.sounds else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }
}
