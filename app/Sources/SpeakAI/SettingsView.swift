import SwiftUI
import AVFoundation
import ServiceManagement

struct SettingsView: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var server: ServerManager
    @ObservedObject var lab: LabManager
    var previewVoice: (Lang) -> Void = { _ in }
    @State private var clips = VoiceLibrary.clips()
    @State private var vocabText = ""
    @State private var promptText = ""
    @State private var loginEnabled = SMAppService.mainApp.status == .enabled
    @State private var axOK = HotkeyManager.accessibilityGranted
    @State private var micOK = AudioRecorder.micStatus == .authorized
    private let tick = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    private let sttModels = [
        ("Whisper large-v3-turbo 4-bit — best balance, 0.5 GB (default)", "mlx-community/whisper-large-v3-turbo-q4"),
        ("Whisper large-v3-turbo full precision — 1.6 GB, same accuracy", "mlx-community/whisper-large-v3-turbo"),
        ("Whisper small 4-bit — tiny but much worse in French", "mlx-community/whisper-small-mlx-4bit"),
    ]
    private let llmModels = [
        ("Qwen3 4B Instruct — best quality, ~2.8 GB peak (default)", "mlx-community/Qwen3-4B-Instruct-2507-4bit"),
        ("Spokenly Cleanup 1 (0.6B) — ultra light & fast (~0.9 GB), rougher wording", "cserb/Spokenly-Cleanup-1-MLX-8bit"),
        ("Qwen3.5 2B — lighter (~1.7 GB), misses some self-corrections", "mlx-community/Qwen3.5-2B-MLX-4bit"),
    ]

    var body: some View {
        Form {
            Section("Triggers") {
                ShortcutRow(title: "English dictation", shortcut: $store.config.enShortcut, fallback: .defaultEN)
                ShortcutRow(title: "French dictation", shortcut: $store.config.frShortcut, fallback: .defaultFR)
                if let clash = shortcutClash {
                    Label(clash, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                }
                Text("Click a field, then press the keys themselves: a single key (F1–F20), a key with modifiers (⌃⌥K), or two or three modifiers together (⌃⌥ — fires when you release them). Esc cancels the recording.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Press once to start listening, press again to stop. Press the other language's shortcut to switch on the fly. Space pauses / resumes. Esc cancels (even during transcription).")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Speech recognition") {
                Picker("Model", selection: $store.config.sttModel) {
                    ForEach(sttModels, id: \.1) { Text($0.0).tag($0.1) }
                    if !sttModels.contains(where: { $0.1 == store.config.sttModel }) { Text(store.config.sttModel).tag(store.config.sttModel) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Custom words").font(.callout)
                    TextEditor(text: $vocabText)
                        .font(.body).frame(height: 56)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                        .onChange(of: vocabText) { _, v in
                            store.config.vocabulary = v.split(whereSeparator: { ",\n".contains($0) })
                                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        }
                    Text("Names, jargon and anglicisms to help recognition (comma separated).").font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Reformulation (removes “euh…”, “no wait I meant…”)") {
                Toggle("Clean up with a local LLM", isOn: $store.config.refineEnabled)
                Picker("Model", selection: $store.config.llmModel) {
                    ForEach(llmModels, id: \.1) { Text($0.0).tag($0.1) }
                    if !llmModels.contains(where: { $0.1 == store.config.llmModel }) { Text(store.config.llmModel).tag(store.config.llmModel) }
                }.disabled(!store.config.refineEnabled)
                Stepper("Skip for texts shorter than \(store.config.minWordsToRefine) words", value: $store.config.minWordsToRefine, in: 1...20)
                    .disabled(!store.config.refineEnabled)
                DisclosureGroup("System prompt") {
                    VStack(alignment: .leading, spacing: 8) {
                        TextEditor(text: $promptText)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(height: 220)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                            .onChange(of: promptText) { _, v in
                                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                                store.config.systemPrompt = (t == DefaultPrompt.text || t.isEmpty) ? "" : t
                            }
                        HStack {
                            Button("Reset to default") {
                                promptText = DefaultPrompt.text
                                store.config.systemPrompt = ""
                                store.config.useExamples = true
                            }
                            .disabled(store.config.systemPrompt.isEmpty && store.config.useExamples)
                            Spacer()
                            Text(store.config.systemPrompt.isEmpty ? "Default prompt" : "Custom prompt")
                                .font(.caption).foregroundStyle(store.config.systemPrompt.isEmpty ? Color.secondary : Color.orange)
                        }
                        Toggle("Keep the built-in examples", isOn: $store.config.useExamples)
                        Text("The examples (French & English, with hesitations and corrections) are sent after the prompt and take precedence over style instructions. Turn them off if you want your prompt to have full control. Spokenly Cleanup 1 uses its own fixed format and ignores all of this.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                }
                .disabled(!store.config.refineEnabled)
            }

            Section("Output") {
                Picker("Insert text", selection: $store.config.insertion) {
                    ForEach(InsertionMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Restore my clipboard after pasting", isOn: $store.config.restoreClipboard)
                Toggle("Start / stop sounds", isOn: $store.config.sounds)
            }

            Section("Read aloud (text to speech)") {
                ShortcutRow(title: "Read the selected text", shortcut: $store.config.ttsShortcut, fallback: .defaultTTS)
                Toggle("Make it naturally vocal", isOn: $store.config.ttsNatural)
                Text("A local AI rewrites the text for the ear before reading: lists become sentences, code and tables are summed up, links and symbols are said in plain words. Plain prose is read as is. Also in the menu-bar menu. It uses the reformulation model above — except Spokenly Cleanup 1, which can only clean up dictation: Qwen3 4B is then loaded for reading (~2.5 GB, unloaded when idle).")
                    .font(.caption).foregroundStyle(.secondary)
                voicePicker("French voice", lang: .fr, selection: $store.config.ttsVoiceFr)
                voicePicker("English voice", lang: .en, selection: $store.config.ttsVoiceEn)
                HStack {
                    Text("Speed")
                    Slider(value: $store.config.ttsRate, in: 0.6...1.6, step: 0.05)
                    Text(String(format: "%.2f×", store.config.ttsRate)).font(.callout.monospacedDigit()).frame(width: 52, alignment: .trailing)
                }
                HStack {
                    Button("Test French") { previewVoice(.fr) }
                    Button("Test English") { previewVoice(.en) }
                    Spacer()
                }
                Picker("Unload the cloned voice after", selection: $store.config.ttsIdleMinutes) {
                    Text("2 minutes idle").tag(2); Text("5 minutes idle").tag(5); Text("10 minutes idle").tag(10)
                    Text("30 minutes idle").tag(30); Text("Never").tag(0)
                }
                HStack {
                    Button("Open Voice Lab…") { lab.open() }
                    Button("Open drop folder") {
                        let dir = URL(fileURLWithPath: Paths.root + "/voices/inbox")
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(dir)
                    }
                    Text(lab.running ? "running" : "").font(.caption).foregroundStyle(.green)
                    Spacer()
                    if lab.running { Button("Stop Lab") { lab.stop() } }
                }
                Text("Voice Lab: record clips of your voice — or drop audio files into it or into the drop folder (they are imported automatically) — hear the result, then click “Use as my French / English voice” — it appears in the lists above (★). The cloned voice needs ~1.7 GB while reading and is unloaded when idle; the first reading after that takes ~30 s to start (the island shows “Preparing voice…”).")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Select text anywhere and press the shortcut: the language (French / English) is detected automatically. Press it again, or Esc, to stop; Space pauses. System voices: for a more natural one, System Settings › Accessibility › Spoken Content › System Voice › Manage Voices.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Memory") {
                Picker("Unload models after", selection: $store.config.idleUnloadMinutes) {
                    Text("Never").tag(0)
                    Text("5 minutes idle").tag(5); Text("10 minutes idle").tag(10)
                    Text("30 minutes idle").tag(30); Text("1 hour idle").tag(60)
                }
                memoryGauge
                VStack(alignment: .leading, spacing: 5) {
                    memoryRow("Speech model", loaded: server.sttLoaded, mb: Double(server.sttMB))
                    memoryRow("Cleanup model", loaded: server.llmLoaded, mb: Double(server.llmMB))
                    if server.vocalMB > 0 { memoryRow("Natural reading model", loaded: server.vocalLoaded, mb: Double(server.vocalMB)) }
                    memoryRow("Read-aloud voice (cloned)", loaded: server.ttsLoaded, mb: Double(server.ttsMB))
                    memoryRow("Voice engine (total, with runtime)", loaded: server.isRunning, mb: server.serverMB + Double(server.ttsMB), bold: true)
                    memoryRow("Menu-bar app", loaded: true, mb: server.appMB)
                }
                HStack {
                    Text("Live, as macOS counts it (GPU memory included). Models go to sleep when idle.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Free now") { server.unload() }
                        .disabled(!(server.sttLoaded || server.llmLoaded || server.vocalLoaded))
                }
            }

            Section("System") {
                Toggle("Launch at login", isOn: $loginEnabled)
                    .onChange(of: loginEnabled) { _, on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { loginEnabled = SMAppService.mainApp.status == .enabled }
                    }
                permissionRow("Accessibility (hotkeys + typing)", ok: axOK) { HotkeyManager.requestAccessibility() }
                permissionRow("Microphone", ok: micOK) {
                    Task { _ = await AudioRecorder.requestMic(); micOK = AudioRecorder.micStatus == .authorized
                        if !micOK { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!) } }
                }
                HStack {
                    Text("Voice engine"); Spacer()
                    Text(engineText).foregroundStyle(.secondary)
                    Button("Restart") { server.restart() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 880)
        .onAppear {
            vocabText = store.config.vocabulary.joined(separator: ", ")
            promptText = store.config.systemPrompt.isEmpty ? DefaultPrompt.text : store.config.systemPrompt
        }
        .onReceive(tick) { _ in
            axOK = HotkeyManager.accessibilityGranted
            micOK = AudioRecorder.micStatus == .authorized
            Task { await server.refreshStats() }   // live memory numbers
            clips = VoiceLibrary.clips(); lab.refresh()
        }
    }

    private var shortcutClash: String? {
        let all = [store.config.enShortcut, store.config.frShortcut, store.config.ttsShortcut]
        for i in 0..<all.count { for j in (i + 1)..<all.count {
            if all[i] == all[j] { return "Two actions use the same shortcut — pick different ones." }
            if all[i].keyCode == nil && all[j].keyCode == nil &&
                (all[i].modifiers & all[j].modifiers == all[i].modifiers || all[i].modifiers & all[j].modifiers == all[j].modifiers) {
                return "One modifier-only shortcut contains another — they would clash."
            }
        } }
        return nil
    }

    private var engineText: String {
        switch server.status {
        case .running: return "running"
        case .starting: return "starting…"
        case .stopped: return "stopped"
        case .failed(let e): return e
        }
    }

    private func voicePicker(_ title: String, lang: Lang, selection: Binding<String>) -> some View {
        let known = clips.contains { $0.voiceID == selection.wrappedValue }
        return Picker(title, selection: selection) {
            Text("Automatic (best system voice)").tag("")
            if VoiceLibrary.isClone(selection.wrappedValue) && !known {
                Text("⚠︎ Missing clip (\(selection.wrappedValue.dropFirst(6)))").tag(selection.wrappedValue)
            }
            if !clips.isEmpty {
                Section("Your voices — cloned") {
                    // clips recorded in this language first
                    ForEach(clips.sorted { ($0.lang == lang ? 0 : 1, $0.id) < ($1.lang == lang ? 0 : 1, $1.id) }) { Text($0.title).tag($0.voiceID) }
                }
            }
            Section("System voices") {
                ForEach(SystemSpeech.voices(for: lang), id: \.identifier) { Text(SystemSpeech.title($0)).tag($0.identifier) }
            }
        }
    }

    private var totalMB: Double { server.serverMB + Double(server.ttsMB) + server.appMB }

    private var memoryGauge: some View {
        let physical = Double(ProcessInfo.processInfo.physicalMemory) / 1_048_576
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("SpeakAI memory").font(.callout)
                Spacer()
                Text("\(Self.fmt(totalMB))  ·  \(String(format: "%.1f", totalMB / physical * 100))% of \(Int((physical / 1024).rounded())) GB")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            ProgressView(value: min(totalMB / physical, 1))
                .tint(totalMB > 4000 ? .orange : .accentColor)
        }
    }

    private func memoryRow(_ title: String, loaded: Bool, mb: Double, bold: Bool = false) -> some View {
        HStack(spacing: 8) {
            statusDot(loaded && mb > 0 || (title.hasPrefix("Menu") && loaded))
            Text(title).fontWeight(bold ? .semibold : .regular)
            Spacer()
            Text(loaded && mb > 0 ? Self.fmt(mb) : "asleep")
                .font(.system(.body, design: .rounded).monospacedDigit()).foregroundStyle(loaded && mb > 0 ? Color.primary : Color.secondary)
        }
        .font(.callout)
    }

    private static func fmt(_ mb: Double) -> String { mb >= 1000 ? String(format: "%.2f GB", mb / 1024) : String(format: "%.0f MB", mb) }

    private func statusDot(_ on: Bool) -> some View {
        Circle().fill(on ? Color.green : Color.secondary.opacity(0.4)).frame(width: 8, height: 8)
    }

    private func permissionRow(_ title: String, ok: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title); Spacer()
            if ok { Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            else { Button("Grant…", action: action) }
        }
    }
}


/// A labelled shortcut field: click it, press the keys, done.
struct ShortcutRow: View {
    let title: String
    @Binding var shortcut: Shortcut
    let fallback: Shortcut
    @StateObject private var rec = ShortcutRecorder()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Button {
                    if rec.isRecording { rec.stop() } else { rec.start { shortcut = $0 } }
                } label: {
                    Text(rec.isRecording ? (rec.held.isEmpty ? "Press your keys…" : rec.held) : shortcut.display)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .frame(minWidth: 130)
                        .foregroundStyle(rec.isRecording ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.bordered)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: rec.isRecording ? 1.5 : 0))
                Button { shortcut = fallback } label: { Image(systemName: "arrow.counterclockwise") }
                    .buttonStyle(.borderless).help("Reset to \(fallback.display)")
                    .disabled(shortcut == fallback)
            }
            if let e = rec.error, rec.isRecording {
                Text(e).font(.caption).foregroundStyle(.orange)
            }
        }
        .onDisappear { rec.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in rec.stop() }
    }
}
