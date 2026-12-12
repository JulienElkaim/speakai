import Foundation
import Combine

enum Lang: String, Codable, CaseIterable {
    case en, fr
    var code: String { rawValue }
    var badge: String { rawValue.uppercased() }
    var name: String { self == .fr ? "French" : "English" }
}

enum InsertionMode: String, Codable, CaseIterable, Identifiable {
    case smart, paste, clipboard
    var id: String { rawValue }
    var title: String {
        switch self {
        case .smart: return "Smart — type if a text field is focused, else copy"
        case .paste: return "Always paste at the cursor"
        case .clipboard: return "Always copy to clipboard only"
        }
    }
}

struct AppConfig: Codable, Equatable {
    var enabled = true
    var enShortcut = Shortcut.defaultEN   // F18
    var frShortcut = Shortcut.defaultFR   // F19
    var ttsShortcut = Shortcut.defaultTTS // F17: read the selection aloud
    var ttsVoiceFr = ""                   // AVSpeechSynthesisVoice identifier, empty = best installed
    var ttsVoiceEn = ""
    var ttsRate = 1.0                     // 1.0 = normal speed
    var ttsNatural = false                // "Make it naturally vocal": a local LLM rewrites the text for the ear before reading
    var ttsIdleMinutes = 5                // unload the cloned-voice engine after this many idle minutes (0 = never)
    var sttModel = "mlx-community/whisper-large-v3-turbo-q4"
    var refineEnabled = true
    var llmModel = "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    var minWordsToRefine = 3
    var idleUnloadMinutes = 10
    var vocabulary: [String] = []
    var insertion: InsertionMode = .smart
    var restoreClipboard = true
    var sounds = false
    var port = 47615
    /// Custom system prompt for the reformulation model; empty = built-in default (server/default_prompt.txt).
    var systemPrompt = ""
    /// Include the built-in few-shot examples (they override style instructions in a custom prompt).
    var useExamples = true
    /// Apps where we always paste even when Accessibility can't see a text field (terminals, Electron…).
    var pasteApps: [String] = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.anthropic.claudefordesktop",
        "com.openai.chat", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "md.obsidian",
    ]

    init() {}

    private enum LegacyKeys: String, CodingKey { case enKey, frKey }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = AppConfig()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? def.enabled
        ttsShortcut = try c.decodeIfPresent(Shortcut.self, forKey: .ttsShortcut) ?? def.ttsShortcut
        ttsVoiceFr = try c.decodeIfPresent(String.self, forKey: .ttsVoiceFr) ?? def.ttsVoiceFr
        ttsVoiceEn = try c.decodeIfPresent(String.self, forKey: .ttsVoiceEn) ?? def.ttsVoiceEn
        ttsRate = try c.decodeIfPresent(Double.self, forKey: .ttsRate) ?? def.ttsRate
        ttsNatural = try c.decodeIfPresent(Bool.self, forKey: .ttsNatural) ?? def.ttsNatural
        ttsIdleMinutes = try c.decodeIfPresent(Int.self, forKey: .ttsIdleMinutes) ?? def.ttsIdleMinutes
        // v1 configs stored a bare key code (en_key / fr_key): migrate them to shortcuts.
        let legacy = try d.container(keyedBy: LegacyKeys.self)
        func legacyShortcut(_ k: LegacyKeys) throws -> Shortcut? {
            try legacy.decodeIfPresent(Int.self, forKey: k).map { Shortcut(keyCode: $0, modifiers: 0, label: Shortcut.keyNames[$0]) }
        }
        enShortcut = try c.decodeIfPresent(Shortcut.self, forKey: .enShortcut) ?? legacyShortcut(.enKey) ?? def.enShortcut
        frShortcut = try c.decodeIfPresent(Shortcut.self, forKey: .frShortcut) ?? legacyShortcut(.frKey) ?? def.frShortcut
        sttModel = try c.decodeIfPresent(String.self, forKey: .sttModel) ?? def.sttModel
        refineEnabled = try c.decodeIfPresent(Bool.self, forKey: .refineEnabled) ?? def.refineEnabled
        llmModel = try c.decodeIfPresent(String.self, forKey: .llmModel) ?? def.llmModel
        minWordsToRefine = try c.decodeIfPresent(Int.self, forKey: .minWordsToRefine) ?? def.minWordsToRefine
        idleUnloadMinutes = try c.decodeIfPresent(Int.self, forKey: .idleUnloadMinutes) ?? def.idleUnloadMinutes
        vocabulary = try c.decodeIfPresent([String].self, forKey: .vocabulary) ?? def.vocabulary
        insertion = try c.decodeIfPresent(InsertionMode.self, forKey: .insertion) ?? def.insertion
        restoreClipboard = try c.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? def.restoreClipboard
        sounds = try c.decodeIfPresent(Bool.self, forKey: .sounds) ?? def.sounds
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? def.port
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? def.systemPrompt
        useExamples = try c.decodeIfPresent(Bool.self, forKey: .useExamples) ?? def.useExamples
        pasteApps = try c.decodeIfPresent([String].self, forKey: .pasteApps) ?? def.pasteApps
    }
}

/// Persists the config as JSON (snake_case, shared with the Python server) and publishes changes.
final class SettingsStore: ObservableObject {
    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SpeakAI", isDirectory: true)
    static let file = dir.appendingPathComponent("config.json")

    @Published var config: AppConfig {
        didSet { if config != oldValue { save() } }
    }
    private var lastSeen: Data?        // bytes of the file as we last wrote / read them
    private var watcher: Timer?

    init() {
        var loaded = AppConfig()
        if let data = try? Data(contentsOf: Self.file) {
            let dec = JSONDecoder(); dec.keyDecodingStrategy = .convertFromSnakeCase
            if var c = try? dec.decode(AppConfig.self, from: data) {
                // v1 default was the full-precision turbo (1.6 GB); the 4-bit build is as accurate at 0.5 GB.
                if c.sttModel == "mlx-community/whisper-large-v3-turbo" { c.sttModel = AppConfig().sttModel }
                loaded = c
            }
        }
        config = loaded
        save()
        // Voice Lab (a separate process) edits this file to set your voice: pick those changes up.
        watcher = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.reloadIfChangedExternally() }
    }

    private func reloadIfChangedExternally() {
        guard let data = try? Data(contentsOf: Self.file), data != lastSeen else { return }
        lastSeen = data
        let dec = JSONDecoder(); dec.keyDecodingStrategy = .convertFromSnakeCase
        if let c = try? dec.decode(AppConfig.self, from: data), c != config { config = c }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.keyEncodingStrategy = .convertToSnakeCase
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(config) { try? data.write(to: Self.file, options: .atomic); lastSeen = data }
    }
}

/// Where the project (venv + python server) lives; baked into Info.plist by scripts/build_app.sh.
enum Paths {
    static var root: String {
        (Bundle.main.object(forInfoDictionaryKey: "SpeakAIRoot") as? String)
            ?? FileManager.default.currentDirectoryPath
    }
    static var python: String { root + "/.venv/bin/python" }
    static var serverScript: String { root + "/server/server.py" }
    static var logDir: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/SpeakAI")
    }
    static var serverLog: URL { logDir.appendingPathComponent("server.log") }
}

/// Smoothed microphone level (0…1), written from the audio thread, read per-frame by the visualiser.
final class LevelMeter {
    private(set) var value: Float = 0
    func push(rms: Float) {
        let db = 20 * log10(max(rms, 1e-6))
        let n = min(max((db + 52) / 36, 0), 1)       // -52 dB … -16 dB → 0…1
        let k: Float = n > value ? 0.55 : 0.12        // fast attack, slow release
        value += (n - value) * k
    }
    func reset() { value = 0 }
}

enum Log {
    static func app(_ msg: String) {
        let f = Paths.logDir.appendingPathComponent("app.log")
        try? FileManager.default.createDirectory(at: Paths.logDir, withIntermediateDirectories: true)
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: f) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: f, atomically: true, encoding: .utf8) }
    }
}

/// The built-in reformulation prompt: one file shared with the Python server, so there is a single source of truth.
enum DefaultPrompt {
    static let text: String = ((try? String(contentsOfFile: Paths.root + "/server/default_prompt.txt", encoding: .utf8)) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Voices cloned from your own recordings (made in Voice Lab, stored in voices/clips/<id>/).
struct CloneVoice: Identifiable, Equatable {
    let id: String          // "c01"
    let lang: Lang
    let seconds: Double
    let label: String
    var voiceID: String { "clone:\(id)" }
    var title: String { "★ \(label.isEmpty ? "My voice" : label) — \(id) · \(lang.badge) · \(Int(seconds.rounded())) s" }
}

enum VoiceLibrary {
    static let dir = URL(fileURLWithPath: Paths.root + "/voices/clips")

    static func clips() -> [CloneVoice] {
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("c") }.sorted()
        return ids.compactMap { id in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(id + "/meta.json")),
                  let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return CloneVoice(id: id, lang: Lang(rawValue: m["lang"] as? String ?? "fr") ?? .fr, seconds: m["duration_s"] as? Double ?? 0,
                              label: (m["label"] as? String ?? "").trimmingCharacters(in: .whitespaces))
        }
    }

    static func isClone(_ voiceID: String) -> Bool { voiceID.hasPrefix("clone:") }
}
