import Cocoa
import Combine

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let coordinator: Coordinator
    private let settings: SettingsStore
    private let server: ServerManager
    private let openSettings: () -> Void
    var openLab: () -> Void = {}
    private let setEnabled: (Bool) -> Void
    private var bag = Set<AnyCancellable>()

    init(coordinator: Coordinator, settings: SettingsStore, server: ServerManager,
         openSettings: @escaping () -> Void, setEnabled: @escaping (Bool) -> Void) {
        self.coordinator = coordinator; self.settings = settings; self.server = server
        self.openSettings = openSettings; self.setEnabled = setEnabled
        super.init()
        menu.delegate = self
        item.menu = menu
        refreshIcon()
        coordinator.$state.sink { [weak self] _ in DispatchQueue.main.async { self?.refreshIcon() } }.store(in: &bag)
        settings.$config.sink { [weak self] _ in DispatchQueue.main.async { self?.refreshIcon() } }.store(in: &bag)
    }

    func refreshIcon() {
        guard let button = item.button else { return }
        let cfg = settings.config
        var name = "waveform", tint: NSColor?
        switch coordinator.state {
        case .listening: name = "waveform.circle.fill"; tint = .systemRed
        case .paused: name = "pause.circle.fill"; tint = .systemOrange
        case .processing: name = "waveform.badge.magnifyingglass"; tint = .systemPurple
        case .speaking: name = "speaker.wave.2.circle.fill"; tint = .systemBlue
        case .idle:
            if !cfg.enabled { name = "mic.slash" }
            else if !HotkeyManager.accessibilityGranted { name = "exclamationmark.triangle.fill"; tint = .systemOrange }
        }
        let base = NSImage(systemSymbolName: name, accessibilityDescription: "SpeakAI")
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "SpeakAI")
        if let tint {
            let cfgImg = NSImage.SymbolConfiguration(paletteColors: [tint])
            button.image = base?.withSymbolConfiguration(cfgImg); button.image?.isTemplate = false
        } else {
            base?.isTemplate = true; button.image = base
        }
        button.appearsDisabled = !cfg.enabled
    }

    // MARK: menu
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let cfg = settings.config

        let title = NSMenuItem(title: statusLine(), action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        if !HotkeyManager.accessibilityGranted {
            let warn = NSMenuItem(title: "⚠︎ Grant Accessibility access…", action: #selector(grantAX), keyEquivalent: "")
            warn.target = self; menu.addItem(warn)
        }
        menu.addItem(.separator())

        for lang in [Lang.en, .fr] {
            let key = (lang == .en ? cfg.enShortcut : cfg.frShortcut).display
            let it = NSMenuItem(title: "Dictate in \(lang.name)   (\(key))", action: #selector(manual(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = lang.rawValue; it.isEnabled = cfg.enabled
            menu.addItem(it)
        }
        let rd = NSMenuItem(title: "Read selection aloud   (\(cfg.ttsShortcut.display))", action: #selector(readAloud), keyEquivalent: "")
        rd.target = self; rd.isEnabled = cfg.enabled
        menu.addItem(rd)
        let nat = NSMenuItem(title: "Make it naturally vocal", action: #selector(toggleNatural), keyEquivalent: "")
        nat.target = self; nat.state = cfg.ttsNatural ? .on : .off; nat.indentationLevel = 1
        nat.toolTip = "On: a local AI rewrites the text for the ear first (lists become sentences, code is summed up). Off: read exactly as written."
        menu.addItem(nat)
        switch coordinator.state {
        case .speaking:
            let p = NSMenuItem(title: coordinator.speechPaused ? "Resume reading   (Space)" : "Pause reading   (Space)", action: #selector(pauseToggle), keyEquivalent: "")
            p.target = self; menu.addItem(p)
            let c = NSMenuItem(title: "Stop reading   (Esc)", action: #selector(cancelNow), keyEquivalent: "")
            c.target = self; menu.addItem(c)
        case .listening, .paused:
            let isPaused: Bool = { if case .paused = coordinator.state { return true } else { return false } }()
            let p = NSMenuItem(title: isPaused ? "Resume listening   (Space)" : "Pause listening   (Space)", action: #selector(pauseToggle), keyEquivalent: "")
            p.target = self; menu.addItem(p)
            let c = NSMenuItem(title: "Cancel   (Esc)", action: #selector(cancelNow), keyEquivalent: "")
            c.target = self; menu.addItem(c)
        default: break
        }
        menu.addItem(.separator())

        let refine = NSMenuItem(title: "Reformulate with local AI", action: #selector(toggleRefine), keyEquivalent: "")
        refine.target = self; refine.state = cfg.refineEnabled ? .on : .off
        menu.addItem(refine)

        let last = NSMenuItem(title: "Copy last transcript", action: #selector(copyLast), keyEquivalent: "")
        last.target = self; last.isEnabled = !coordinator.lastText.isEmpty
        if !coordinator.lastText.isEmpty {
            let preview = coordinator.lastText.prefix(46)
            last.toolTip = coordinator.lastText
            last.title = "Copy last: “\(preview)\(coordinator.lastText.count > 46 ? "…" : "")”"
        }
        menu.addItem(last)
        menu.addItem(.separator())

        let power = NSMenuItem(title: cfg.enabled ? "Pause SpeakAI" : "Resume SpeakAI", action: #selector(togglePower), keyEquivalent: "")
        power.target = self; menu.addItem(power)

        let unload = NSMenuItem(title: "Free memory (unload models)", action: #selector(unloadModels), keyEquivalent: "")
        unload.target = self; unload.isEnabled = server.sttLoaded || server.llmLoaded || server.vocalLoaded
        menu.addItem(unload)
        menu.addItem(.separator())

        let labItem = NSMenuItem(title: "Voice Lab (record your voice)…", action: #selector(showLab), keyEquivalent: "")
        labItem.target = self; menu.addItem(labItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self; menu.addItem(settingsItem)
        let log = NSMenuItem(title: "Show server log", action: #selector(showLog), keyEquivalent: "")
        log.target = self; menu.addItem(log)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit SpeakAI", action: #selector(quit), keyEquivalent: "q")
        quit.target = self; menu.addItem(quit)
    }

    private func statusLine() -> String {
        let cfg = settings.config
        guard cfg.enabled else { return "SpeakAI — paused" }
        switch coordinator.state {
        case .listening(let l): return "Listening in \(l.name)…"
        case .paused(let l): return "Paused (\(l.name))"
        case .processing: return "Processing…"
        case .speaking: return coordinator.speechPaused ? "Reading paused" : "Reading aloud…"
        case .idle:
            switch server.status {
            case .running:
                let models = (server.sttLoaded ? "models loaded" : "models asleep")
                return "SpeakAI — ready · \(models)"
            case .starting: return "SpeakAI — starting voice engine…"
            case .stopped: return "SpeakAI — stopped"
            case .failed(let e): return "SpeakAI — \(e)"
            }
        }
    }

    @objc private func manual(_ s: NSMenuItem) {
        if let raw = s.representedObject as? String, let l = Lang(rawValue: raw) { coordinator.trigger(l) }
    }
    @objc private func readAloud() { coordinator.readAloud() }
    @objc private func pauseToggle() { coordinator.togglePause() }
    @objc private func cancelNow() { coordinator.cancel() }
    @objc private func toggleRefine() { settings.config.refineEnabled.toggle() }
    @objc private func toggleNatural() { settings.config.ttsNatural.toggle() }
    @objc private func copyLast() { coordinator.copyLast() }
    @objc private func togglePower() { setEnabled(!settings.config.enabled) }
    @objc private func unloadModels() { server.unload() }
    @objc private func showSettings() { openSettings() }
    @objc private func showLab() { openLab() }
    @objc private func grantAX() { HotkeyManager.requestAccessibility() }
    @objc private func showLog() { NSWorkspace.shared.open(Paths.serverLog) }
    @objc private func quit() { NSApp.terminate(nil) }
}
