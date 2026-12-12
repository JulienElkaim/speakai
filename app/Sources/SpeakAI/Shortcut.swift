import Cocoa

enum ModMask {
    static let cmd = 1, ctrl = 2, opt = 4, shift = 8
}

/// A trigger: a key with optional modifiers (`⌃⌥K`, `F19`), or a combo of modifiers alone (`⌃⌥`, fired on release).
struct Shortcut: Codable, Equatable {
    var keyCode: Int?          // nil → modifier-only combo
    var modifiers: Int = 0     // ModMask bits
    var label: String?         // how the key was labelled when recorded ("F19", "K", "Space")

    static let defaultEN = Shortcut(keyCode: 79, modifiers: 0, label: "F18")
    static let defaultFR = Shortcut(keyCode: 80, modifiers: 0, label: "F19")
    static let defaultTTS = Shortcut(keyCode: 64, modifiers: 0, label: "F17")

    static let keyNames: [Int: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
        49: "Space", 36: "↩", 48: "⇥", 51: "⌫", 117: "⌦", 53: "⎋", 123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "Home", 119: "End", 116: "PgUp", 121: "PgDn", 114: "Help",
    ]
    static let fKeys: Set<Int> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
    /// ⌘ + these are system / universal shortcuts (A, C, V, X, Z, Q, W, H, M, Tab, Space).
    static let reservedCmd: Set<Int> = [0, 8, 9, 7, 6, 12, 13, 4, 46, 48, 49]

    var display: String {
        var s = ""
        if modifiers & ModMask.ctrl != 0 { s += "⌃" }
        if modifiers & ModMask.opt != 0 { s += "⌥" }
        if modifiers & ModMask.shift != 0 { s += "⇧" }
        if modifiers & ModMask.cmd != 0 { s += "⌘" }
        if let k = keyCode { s += label ?? Self.keyNames[k] ?? "key \(k)" }
        return s.isEmpty ? "—" : s
    }

    /// Why this shortcut can't be used (nil = fine).
    func problem() -> String? {
        if let k = keyCode {
            let strong = modifiers & (ModMask.cmd | ModMask.ctrl | ModMask.opt) != 0
            if !Self.fKeys.contains(k) && !strong {
                return "Add ⌃, ⌥ or ⌘ — a key alone (or with ⇧ only) would block normal typing."
            }
            if modifiers == ModMask.cmd && Self.reservedCmd.contains(k) { return "⌘ + this key is a system shortcut." }
        } else if modifiers.nonzeroBitCount < 2 {
            return "Hold two or three modifiers together (for example ⌃⌥), or add a key."
        }
        return nil
    }

    // MARK: modifier masks
    static func mask(_ f: CGEventFlags) -> Int {
        var m = 0
        if f.contains(.maskCommand) { m |= ModMask.cmd }
        if f.contains(.maskControl) { m |= ModMask.ctrl }
        if f.contains(.maskAlternate) { m |= ModMask.opt }
        if f.contains(.maskShift) { m |= ModMask.shift }
        return m
    }

    static func mask(_ f: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if f.contains(.command) { m |= ModMask.cmd }
        if f.contains(.control) { m |= ModMask.ctrl }
        if f.contains(.option) { m |= ModMask.opt }
        if f.contains(.shift) { m |= ModMask.shift }
        return m
    }

    static func label(for e: NSEvent) -> String {
        keyNames[Int(e.keyCode)] ?? e.charactersIgnoringModifiers?.uppercased() ?? "key \(e.keyCode)"
    }
}

/// Records a shortcut by listening to the real key presses (used by the Settings window).
final class ShortcutRecorder: ObservableObject {
    @Published var isRecording = false
    @Published var held = ""
    @Published var error: String?
    private var monitor: Any?
    private var peakMods = 0
    private var done: ((Shortcut) -> Void)?

    func start(_ done: @escaping (Shortcut) -> Void) {
        stop()
        self.done = done; error = nil; peakMods = 0; held = ""
        isRecording = true
        HotkeyManager.recording = true     // the global tap lets everything through while recording
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
            self?.handle(e); return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false; held = ""
        HotkeyManager.recording = false
    }

    private func accept(_ s: Shortcut) {
        let cb = done
        stop()
        cb?(s)
    }

    private func handle(_ e: NSEvent) {
        let mods = Shortcut.mask(e.modifierFlags)
        switch e.type {
        case .keyDown:
            if e.isARepeat { return }
            if e.keyCode == 53 && mods == 0 { stop(); return }            // Esc cancels
            peakMods = 0
            let s = Shortcut(keyCode: Int(e.keyCode), modifiers: mods, label: Shortcut.label(for: e))
            if let p = s.problem() { error = p; return }
            accept(s)
        case .flagsChanged:
            if mods.nonzeroBitCount > peakMods.nonzeroBitCount { peakMods = mods }
            held = mods == 0 ? "" : Shortcut(keyCode: nil, modifiers: mods).display
            if mods == 0, peakMods != 0 {                                   // all released → modifier-only combo
                let s = Shortcut(keyCode: nil, modifiers: peakMods)
                peakMods = 0
                if let p = s.problem() { error = p } else { accept(s) }
            }
        default: break
        }
    }
}
