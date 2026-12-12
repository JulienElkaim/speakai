import AVFoundation
import NaturalLanguage

/// French vs English, from the text itself (the other trigger keys carry the language, this one can't).
enum LanguageGuess {
    static func detect(_ text: String) -> Lang {
        let r = NLLanguageRecognizer()
        r.languageConstraints = [.french, .english]
        // Code looks English: judge the language on the prose around it.
        let prose = text.replacingOccurrences(of: "(?s)```.*?(```|$)", with: " ", options: .regularExpression)
        r.processString(String((prose.contains(where: \.isLetter) ? prose : text).prefix(2000)))
        return r.dominantLanguage == .french ? .fr : .en
    }
}

/// Reads text aloud with the macOS speech engine (zero download). A neural engine can plug in next to it.
@MainActor
final class SystemSpeech: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private let meter: LevelMeter
    private var onFinish: (() -> Void)?
    private var decay: Timer?
    private(set) var isPaused = false
    private var spoke = false                       // did we get at least one word out?
    private var startedAt = Date()
    private var currentVoice: AVSpeechSynthesisVoice?
    private var request: (text: String, lang: Lang, rate: Double)?
    private var attempts = 0
    private var lastWordEnd = 0, textLength = 0
    private static var probe: VoiceProbe?
    private var current: AVSpeechUtterance?         // ignores late callbacks from an utterance we already replaced
    // Streamed reading (natural mode): sentences waiting for their turn while the LLM writes the following ones.
    private var queued: [String] = []
    private var streamOpen = false
    private var feed: Task<Void, Never>?

    // Some voices are listed by macOS but have no audio assets (they speak nothing). We learn which, and skip them.
    private static let mutedKey = "speakai.mutedVoices", probedKey = "speakai.probedVoices"
    static var muted: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: mutedKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: mutedKey) }
    }

    init(meter: LevelMeter) {
        self.meter = meter
        super.init()
        synth.delegate = self
    }

    // MARK: voices
    private static func rank(_ v: AVSpeechSynthesisVoice, _ lang: Lang) -> Int {
        var score = 0
        switch v.quality {
        case .premium: score += 300
        case .enhanced: score += 200
        default: score += 100
        }
        if v.identifier.contains("eloquence") { score -= 150 }                       // robotic "Eddy/Flo/Grandma" family
        if v.identifier.contains("ttsbundle.siri") { score += 10 }                 // Siri voices sound better than classic compact ones
        let preferred = lang == .fr ? ["fr-FR"] : ["en-US", "en-GB"]
        if preferred.contains(v.language) { score += 20 }
        return score
    }

    /// Usable voices for a language, best first (novelty voices like "Bells" excluded).
    static func voices(for lang: Lang) -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(lang.code) && !$0.identifier.contains("speech.synthesis.voice") && !muted.contains($0.identifier) }
            .sorted { (rank($0, lang), $1.identifier) > (rank($1, lang), $0.identifier) }
    }

    static func title(_ v: AVSpeechSynthesisVoice) -> String {
        let q: String
        switch v.quality { case .premium: q = "Premium"; case .enhanced: q = "Enhanced"; default: q = "Standard" }
        return "\(v.name) (\(v.language)) — \(q)"
    }

    static func voice(for lang: Lang, id: String) -> AVSpeechSynthesisVoice? {
        (id.isEmpty || muted.contains(id) ? nil : AVSpeechSynthesisVoice(identifier: id)) ?? voices(for: lang).first
            ?? AVSpeechSynthesisVoice(language: lang == .fr ? "fr-FR" : "en-US")
    }

    // MARK: playback
    func speak(_ text: String, lang: Lang, voiceID: String, rate: Double, done: @escaping () -> Void) {
        stop(silently: true)
        onFinish = done
        request = (text, lang, rate)
        textLength = (text as NSString).length; lastWordEnd = 0
        attempts = 0
        begin(text, lang: lang, voiceID: voiceID, rate: rate)
    }

    /// Reads sentences as they arrive. `started` fires with the first one; `done(error)` reports a stream that failed before saying anything.
    func speak(stream: AsyncThrowingStream<String, Error>, lang: Lang, voiceID: String, rate: Double,
               started: @escaping () -> Void, done: @escaping (Error?) -> Void) {
        stop(silently: true)
        onFinish = { done(nil) }
        streamOpen = true
        feed = Task { [weak self] in
            var count = 0, failure: Error?
            do {
                for try await s in stream {
                    guard let self, !Task.isCancelled else { return }
                    self.queued.append(s)
                    if count == 0 { started() }
                    count += 1
                    if self.current == nil, !self.isPaused { self.speakQueued(lang: lang, voiceID: voiceID, rate: rate) }
                }
            } catch { failure = error }
            guard let self, !Task.isCancelled else { return }
            self.streamOpen = false
            if count == 0 { self.onFinish = nil; done(failure ?? CocoaError(.featureUnsupported)); return }
            if let failure { Log.app("natural reading cut short: \(failure.localizedDescription)") }
            if self.current == nil, self.queued.isEmpty { self.complete() }
        }
        next = { [weak self] in self?.speakQueued(lang: lang, voiceID: voiceID, rate: rate) }
    }
    private var next: (() -> Void)?

    private func speakQueued(lang: Lang, voiceID: String, rate: Double) {
        guard !queued.isEmpty else { return }
        let text = queued.joined(separator: " "); queued.removeAll()      // everything ready so far in one go: smoother intonation
        request = (text, lang, rate)
        textLength = (text as NSString).length; lastWordEnd = 0; attempts = 0
        begin(text, lang: lang, voiceID: voiceID, rate: rate)
    }

    private func begin(_ text: String, lang: Lang, voiceID: String, rate: Double) {
        let u = AVSpeechUtterance(string: text)
        let v = Self.voice(for: lang, id: voiceID)
        currentVoice = v
        u.voice = v
        u.rate = min(max(AVSpeechUtteranceDefaultSpeechRate * Float(rate), AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        u.preUtteranceDelay = 0.05
        current = u
        isPaused = false; spoke = false; startedAt = Date()
        synth.speak(u)
        decay?.invalidate()
        decay = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in self?.meter.push(rms: 0.0004) }
    }

    func pause() {
        guard !isPaused else { return }
        isPaused = current == nil || !synth.isSpeaking || synth.pauseSpeaking(at: .word)      // between two sentences: just hold the next one
    }
    func resume() {
        guard isPaused else { return }
        isPaused = false
        if synth.isPaused { synth.continueSpeaking() } else if current == nil { next?() }
    }

    /// Stops playback. `silently` skips the completion callback (used when restarting).
    func stop(silently: Bool = false) {
        if silently { onFinish = nil }
        request = nil; current = nil; next = nil
        feed?.cancel(); feed = nil; queued.removeAll(); streamOpen = false
        if synth.isSpeaking || isPaused { synth.stopSpeaking(at: .immediate) }
        isPaused = false
        decay?.invalidate(); decay = nil
        meter.reset()
    }

    private func finished(_ id: ObjectIdentifier) {
        guard let current, id == ObjectIdentifier(current) else { return }
        // Ended without a single word → this voice is silent on this Mac: remember, and retry with the next best one.
        if !spoke, Date().timeIntervalSince(startedAt) < 2, let v = currentVoice, let req = request, attempts < 3 {
            Log.app("voice \(v.name) (\(v.identifier)) produced no audio → muted, trying the next one")
            Self.muted.insert(v.identifier)
            attempts += 1
            begin(req.text, lang: req.lang, voiceID: "", rate: req.rate)
            return
        }
        decay?.invalidate(); decay = nil
        meter.reset()
        Log.app(String(format: "speech finished: reached %d/%d chars in %.1fs (voice %@)", lastWordEnd, textLength, Date().timeIntervalSince(startedAt), currentVoice?.name ?? "?"))
        self.current = nil
        if !queued.isEmpty { if !isPaused { next?() }; return }
        if streamOpen { return }                    // the LLM is still writing: the next sentence starts as soon as it arrives
        complete()
    }

    private func complete() {
        decay?.invalidate(); decay = nil
        meter.reset()
        next = nil; feed = nil
        let cb = onFinish; onFinish = nil
        cb?()
    }

    // MARK: delegate (called on the main thread)
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in self?.spoke = true; self?.lastWordEnd = r.location + r.length; self?.meter.push(rms: Float.random(in: 0.025...0.085)) }   // the visualiser pulses with each word
    }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in self?.finished(id) }
    }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in self?.finished(id) }
    }
}


/// Silently renders a voice to buffers (nothing is played) to find out whether it really produces audio.
private final class VoiceProbe {
    private let synth = AVSpeechSynthesizer()

    func test(_ v: AVSpeechSynthesisVoice, done: @escaping (Bool) -> Void) {
        var frames = 0, finished = false
        let u = AVSpeechUtterance(string: v.language.hasPrefix("fr") ? "Bonjour, ceci est un test." : "Hello, this is a test.")
        u.voice = v
        func finish() { if !finished { finished = true; done(frames > 2000) } }
        synth.write(u) { buf in
            DispatchQueue.main.async {
                guard let b = buf as? AVAudioPCMBuffer else { return }
                if b.frameLength > 0 { frames += Int(b.frameLength) } else { finish() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish() }
    }
}

extension SystemSpeech {
    /// Background check (once per voice) that hides silent voices from the pickers and the automatic choice.
    static func pruneSilentVoices() {
        var probed = Set(UserDefaults.standard.stringArray(forKey: probedKey) ?? [])
        var queue = AVSpeechSynthesisVoice.speechVoices().filter {
            ($0.language.hasPrefix("fr") || $0.language.hasPrefix("en")) &&
            !$0.identifier.contains("speech.synthesis.voice") && !$0.identifier.contains("eloquence") && !probed.contains($0.identifier)
        }
        let p = VoiceProbe(); probe = p
        func next() {
            guard !queue.isEmpty else { probe = nil; return }
            let v = queue.removeFirst()
            p.test(v) { ok in
                probed.insert(v.identifier)
                UserDefaults.standard.set(Array(probed), forKey: probedKey)
                if !ok { muted.insert(v.identifier); Log.app("voice \(v.name) (\(v.language)) is silent on this Mac → hidden") }
                next()
            }
        }
        next()
    }
}
