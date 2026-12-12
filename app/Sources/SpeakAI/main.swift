import Cocoa
import SwiftUI
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = SettingsStore()
    lazy var server = ServerManager(settings: settings)
    var coordinator: Coordinator!
    var menuBar: MenuBarController!
    var settingsWindow: NSWindow?
    let lab = LabManager()
    static var testKeepAlive: AnyObject?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--read-selection") {
            // Prints what the app would read aloud right now (3 s to select something first).
            let ins = TextInserter(); let reader = SelectionReader(inserter: ins)
            ins.primeFrontmostApp()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                Task { @MainActor in
                    let t = await reader.read()
                    print("selection: \(t.map { "\($0.count) chars, lang=\(LanguageGuess.detect($0).code): \($0.prefix(80))" } ?? "none")")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--speak-test") {
            let lang: Lang = (i + 1 < CommandLine.arguments.count && CommandLine.arguments[i + 1] == "fr") ? .fr : .en
            let sp = SystemSpeech(meter: LevelMeter()); let st = SettingsStore()
            AppDelegate.testKeepAlive = sp   // the synthesizer must outlive this scope
            let v = SystemSpeech.voice(for: lang, id: lang == .fr ? st.config.ttsVoiceFr : st.config.ttsVoiceEn)
            print("voice: \(v.map { SystemSpeech.title($0) } ?? "none")")
            sp.speak(lang == .fr ? "Bonjour, ceci est un test de lecture." : "Hello, this is a reading test.", lang: lang,
                     voiceID: "", rate: st.config.ttsRate) { print("finished"); NSApp.terminate(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { print("timeout"); NSApp.terminate(nil) }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--natural-test"), i + 1 < CommandLine.arguments.count {
            // `--natural-test file.txt`: reads a file aloud in natural mode (system voice), using the server that is already running.
            let text = (try? String(contentsOfFile: CommandLine.arguments[i + 1], encoding: .utf8)) ?? ""
            let sp = SystemSpeech(meter: LevelMeter()); let st = SettingsStore(); let srv = ServerManager(settings: st)
            AppDelegate.testKeepAlive = [sp, srv] as NSArray
            let lang = LanguageGuess.detect(text), t0 = Date()
            func stamp(_ s: String) { print(String(format: "%5.1fs ", Date().timeIntervalSince(t0)) + s) }
            sp.speak(stream: srv.vocalize(text, lang: lang), lang: lang, voiceID: lang == .fr ? st.config.ttsVoiceFr : st.config.ttsVoiceEn,
                     rate: st.config.ttsRate, started: { stamp("first sentence (\(lang.code))") }) { e in
                stamp("finished \(e.map { "error: \($0.localizedDescription)" } ?? "ok")"); NSApp.terminate(nil)
            }
            if CommandLine.arguments.contains("--pause") {          // pause before the first sentence, resume later
                sp.pause(); DispatchQueue.main.asyncAfter(deadline: .now() + 8) { stamp("resume"); sp.resume() }
            }
            return
        }
        if CommandLine.arguments.contains("--lab-cycle") {     // start via the app's code path, then stop it
            let l = LabManager(); AppDelegate.testKeepAlive = l
            l.open()
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
                print("after open: running=\(l.running)"); l.stop()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { print("after stop: running=\(l.running)"); NSApp.terminate(nil) }
            }
            return
        }
        if CommandLine.arguments.contains("--lab-stop") {      // exercises the Settings “Stop Lab” code path
            let l = LabManager(); AppDelegate.testKeepAlive = l
            l.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { print("lab running after stop: \(l.running)"); NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--hotkey-selftest") { hotkeySelfTest(); return }
        if let i = CommandLine.arguments.firstIndex(of: "--login") {
            let action = i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : "status"
            do {
                if action == "enable" { try SMAppService.mainApp.register() }
                if action == "disable" { try SMAppService.mainApp.unregister() }
            } catch { print("error: \(error.localizedDescription)") }
            let names: [SMAppService.Status: String] = [.enabled: "enabled", .notRegistered: "notRegistered",
                                                        .requiresApproval: "requiresApproval", .notFound: "notFound"]
            print("login item status: \(names[SMAppService.mainApp.status] ?? "unknown")")
            NSApp.terminate(nil); return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--icon") {
            let r = ImageRenderer(content: AppIconView()); r.scale = 1
            if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            }
            NSApp.terminate(nil); return
        }
        if CommandLine.arguments.contains("--probe") {
            let ins = TextInserter()
            ins.primeFrontmostApp()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { print(ins.describeFocus()); NSApp.terminate(nil) }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot") { snapshot(to: CommandLine.arguments[i + 1]); NSApp.terminate(nil); return }
        if CommandLine.arguments.contains("--demo") { runDemo(); return }
        // Single instance.
        let me = Bundle.main.bundleIdentifier ?? ""
        if NSRunningApplication.runningApplications(withBundleIdentifier: me).contains(where: { $0 != .current }) {
            NSApp.terminate(nil); return
        }
        coordinator = Coordinator(settings: settings, server: server)
        ClipboardWatch.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { SystemSpeech.pruneSilentVoices() }
        menuBar = MenuBarController(coordinator: coordinator, settings: settings, server: server,
                                    openSettings: { [weak self] in self?.showSettings() },
                                    setEnabled: { [weak self] on in self?.setEnabled(on) })
        menuBar.openLab = { [weak self] in self?.lab.open() }
        if settings.config.enabled { server.start() }
        if !HotkeyManager.accessibilityGranted {
            HotkeyManager.requestAccessibility()
            showSettings()
        }
        // Apply config changes (hotkeys, server restarts for port changes).
        var lastPort = settings.config.port
        settings.$config.dropFirst().sink { [weak self] cfg in
            guard let self else { return }
            DispatchQueue.main.async {
                self.coordinator.applyConfig()
                if cfg.port != lastPort { lastPort = cfg.port; self.server.restart() }
            }
        }.store(in: &bag)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.coordinator.applyConfig()
        }
    }

    private var bag = Set<AnyCancellable>()

    func setEnabled(_ on: Bool) {
        settings.config.enabled = on
        if on { server.start() } else { server.stop() }
    }

    func showSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(store: settings, server: server, lab: lab,
                                                                  previewVoice: { [weak self] l in self?.coordinator.previewVoice(l) }))
            let w = NSWindow(contentViewController: host)
            w.title = "SpeakAI Settings"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// `SpeakAI --hotkey-selftest`: posts real key events at the event tap and checks which shortcuts fire.
    func hotkeySelfTest() {
        let hk = HotkeyManager()
        var fired: [Lang] = []
        hk.onTrigger = { fired.append($0) }
        hk.enShortcut = Shortcut(keyCode: 40, modifiers: ModMask.ctrl | ModMask.opt, label: "K")   // ⌃⌥K
        hk.frShortcut = Shortcut(keyCode: nil, modifiers: ModMask.ctrl | ModMask.opt)               // ⌃⌥ (release)
        hk.start()
        guard hk.isActive else { print("FAIL: event tap not active (Accessibility?)"); NSApp.terminate(nil); return }
        let src = CGEventSource(stateID: .hidSystemState)
        func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down); e?.flags = flags; e?.post(tap: .cghidEventTap)
        }
        func mod(_ code: CGKeyCode, flags: CGEventFlags) {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true); e?.type = .flagsChanged; e?.flags = flags; e?.post(tap: .cghidEventTap)
        }
        let c = CGEventFlags.maskControl, o = CGEventFlags.maskAlternate, sh = CGEventFlags.maskShift
        var results: [(String, Bool)] = []
        func step(_ name: String, expect: [Lang], _ act: () -> Void) {
            fired.removeAll(); act()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            results.append((name + " → \(fired.map { $0.badge })", fired == expect))
        }
        step("⌃⌥K fires EN once (and not FR)", expect: [.en]) {
            mod(59, flags: c); mod(58, flags: [c, o]); key(40, down: true, flags: [c, o]); key(40, down: false, flags: [c, o]); mod(58, flags: c); mod(59, flags: [])
        }
        step("⌃⌥ alone fires FR on release", expect: [.fr]) {
            mod(59, flags: c); mod(58, flags: [c, o]); mod(58, flags: c); mod(59, flags: [])
        }
        step("⌃⌥ + ⇧ then release fires nothing", expect: []) {
            mod(59, flags: c); mod(58, flags: [c, o]); mod(56, flags: [c, o, sh]); mod(56, flags: [c, o]); mod(58, flags: c); mod(59, flags: [])
        }
        step("⌃ alone fires nothing", expect: []) { mod(59, flags: c); mod(59, flags: []) }
        step("⌃⌥K held down (auto-repeat) fires once", expect: [.en]) {
            mod(59, flags: c); mod(58, flags: [c, o]); key(40, down: true, flags: [c, o])
            let rep = CGEvent(keyboardEventSource: src, virtualKey: 40, keyDown: true); rep?.flags = [c, o]
            rep?.setIntegerValueField(.keyboardEventAutorepeat, value: 1); rep?.post(tap: .cghidEventTap)
            key(40, down: false, flags: [c, o]); mod(58, flags: c); mod(59, flags: [])
        }
        // single F-key shortcut
        hk.enShortcut = Shortcut(keyCode: 80, modifiers: 0, label: "F19")
        step("F19 alone fires EN", expect: [.en]) { key(80, down: true, flags: []); key(80, down: false, flags: []) }
        hk.stop()
        for (n, ok) in results { print(ok ? "PASS" : "FAIL", n) }
        print(results.allSatisfy { $0.1 } ? "ALL PASS" : "SOME FAILED")
        NSApp.terminate(nil)
    }

    /// `SpeakAI --snapshot dir`: renders each island state to PNG (offscreen, no permissions needed).
    func snapshot(to dir: String) {
        GlyphPreview.enabled = true
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let cases: [(String, IslandPhase, Lang, Bool)] = [
            ("listening-fr", .listening, .fr, true), ("transcribing-en", .transcribing, .en, true),
            ("reformulating-en", .reformulating, .en, true), ("writing-fr", .writing, .fr, true),
            ("done", .done, .en, true), ("paused-fr", .paused, .fr, true), ("speaking-fr", .speaking, .fr, true), ("vocalizing-en", .vocalizing, .en, true), ("noselection", .notice("No text selected"), .en, true), ("copied-fr", .copied, .fr, true), ("notice", .notice("No speech detected"), .en, true),
            ("listening-fr-flat", .listening, .fr, false), ("copied-flat", .copied, .en, false),
        ]
        for (name, phase, lang, notch) in cases {
            let meter = LevelMeter(); for _ in 0..<30 { meter.push(rms: 0.03) }
            let m = IslandModel(meter: meter)
            m.phase = phase; m.lang = lang; m.shapeOpen = true; m.contentShown = true
            m.hasNotch = notch; m.notchWidth = 185; m.notchHeight = 38
            let view = ZStack {
                LinearGradient(colors: [Color(red: 0.35, green: 0.45, blue: 0.62), Color(red: 0.55, green: 0.5, blue: 0.7)], startPoint: .top, endPoint: .bottom)
                if notch { VStack { Rectangle().fill(Color.black.opacity(0.0)).frame(height: 0); Spacer() } }
                IslandView(m: m)
            }.frame(width: 640, height: 130)
            let r = ImageRenderer(content: view); r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
            }
        }
    }

    /// `SpeakAI --demo`: loops the island through every state on the active screen (no permissions needed).
    func runDemo() {
        let meter = LevelMeter()
        let island = IslandController(meter: meter)
        let steps: [(IslandPhase, Lang, Double)] = [
            (.listening, .fr, 5), (.listening, .en, 2.5), (.transcribing, .en, 1.6), (.reformulating, .en, 1.8),
            (.writing, .en, 1.2), (.done, .en, 1.2), (.listening, .fr, 0.1), (.transcribing, .fr, 1.4), (.copied, .fr, 2.2),
        ]
        Task { @MainActor in
            // fake voice
            Task { var t = 0.0; while true { t += 0.03
                let env = max(0, sin(t * 1.3)) * (0.6 + 0.4 * sin(t * 7)); meter.push(rms: Float(0.004 + 0.06 * env * env))
                try? await Task.sleep(nanoseconds: 30_000_000) } }
            while true {
                island.show(.listening, lang: .fr)
                for (i, step) in steps.enumerated() {
                    if i == 0 { try? await Task.sleep(nanoseconds: UInt64(step.2 * 1e9)); continue }
                    island.update(step.0); island.setLang(step.1)
                    try? await Task.sleep(nanoseconds: UInt64(step.2 * 1e9))
                }
                island.close()
                try? await Task.sleep(nanoseconds: 2_500_000_000)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { server.stop(); lab.stop() }
}

import Combine

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
