import Cocoa
import ApplicationServices

enum InsertResult { case pasted, copied }

/// Puts text where the user is typing (paste at cursor), or on the clipboard when there is no text field.
final class TextInserter {
    private var primedPIDs = Set<pid_t>()

    // MARK: focus probing
    /// Chromium/Electron only build their accessibility tree once asked; do it early (when listening starts).
    func primeFrontmostApp() {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != Bundle.main.bundleIdentifier,
              !primedPIDs.contains(app.processIdentifier) else { return }
        primedPIDs.insert(app.processIdentifier)
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    func focusedElement() -> AXUIElement? {
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &v) == .success, let v {
            return (v as! AXUIElement)
        }
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let a = AXUIElementCreateApplication(app.processIdentifier)
        if AXUIElementCopyAttributeValue(a, kAXFocusedUIElementAttribute as CFString, &v) == .success, let v {
            return (v as! AXUIElement)
        }
        return nil
    }

    private func str(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    static let terminalApps: Set<String> = [
        "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "co.zeit.hyper", "com.googlecode.iterm2", "com.apple.Terminal",
    ]

    private enum Focus { case text, secure, none, other }

    private func classify() -> Focus {
        guard let el = focusedElement() else { return .none }
        let role = str(el, kAXRoleAttribute as String) ?? ""
        let sub = str(el, kAXSubroleAttribute as String) ?? ""
        if sub == "AXSecureTextField" { return .secure }
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { return .text }
        // A selection range alone proves nothing (web pages and static text expose one too):
        // for anything that isn't a known text control, only trust an explicit "editable" flag.
        var editable: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, "AXEditable" as CFString, &editable) == .success {
            return (editable as? Bool ?? false) ? .text : .other
        }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue { return .text }
        return .other
    }

    /// Human-readable description of what has focus right now (used by the log and `--probe`).
    func describeFocus() -> String {
        let app = NSWorkspace.shared.frontmostApplication
        var out = "app=\(app?.bundleIdentifier ?? "?") trusted=\(AXIsProcessTrusted())"
        guard let el = focusedElement() else { return out + " focused=nil → \(classify())" }
        var names: CFArray?
        _ = AXUIElementCopyAttributeNames(el, &names)
        var settable: DarwinBoolean = false
        _ = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
        out += " role=\(str(el, kAXRoleAttribute as String) ?? "-") subrole=\(str(el, kAXSubroleAttribute as String) ?? "-")"
        out += " valueSettable=\(settable.boolValue) hasSelRange=\((names as? [String])?.contains(kAXSelectedTextRangeAttribute as String) ?? false)"
        return out + " → \(classify())"
    }

    // MARK: insertion
    @MainActor
    func insert(_ text: String, config: AppConfig) async -> InsertResult {
        let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let focus = classify()
        let shouldPaste: Bool
        switch config.insertion {
        case .clipboard: shouldPaste = false
        case .paste: shouldPaste = focus != .secure
        case .smart:
            switch focus {
            case .text: shouldPaste = true
            case .secure: shouldPaste = false
            // The app exposes no accessibility info at all (terminals, some Electron apps): trust the list.
            case .none: shouldPaste = config.pasteApps.contains(frontID)
            // An element IS focused and it is not a text field (dialog, page body, sidebar…): copy,
            // except in terminal emulators whose custom views never look like text fields.
            case .other: shouldPaste = Self.terminalApps.contains(frontID)
            }
        }
        // If we are not 100% sure a text field has focus, never restore the old clipboard:
        // the dictation must not be lost if the paste lands nowhere.
        let certain = focus == .text
        Log.app("insert mode=\(config.insertion.rawValue) paste=\(shouldPaste) certain=\(certain) | \(describeFocus())")
        let pb = NSPasteboard.general
        guard shouldPaste else {
            pb.clearContents(); pb.setString(text, forType: .string)
            return .copied
        }
        let saved = (config.restoreClipboard && certain) ? snapshot(pb) : nil
        pb.clearContents()
        pb.setString(text, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        ClipboardWatch.markOwn()
        let mine = pb.changeCount
        try? await Task.sleep(nanoseconds: 40_000_000)
        sendPaste()
        if let saved {
            try? await Task.sleep(nanoseconds: 450_000_000)
            if pb.changeCount == mine { restore(saved, to: pb); ClipboardWatch.markOwn() }   // user didn't copy anything meanwhile
        }
        return .pasted
    }

    private func sendPaste() {
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)   // V
        let up = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        down?.flags = .maskCommand; up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap); up?.post(tap: .cghidEventTap)
    }

    func snapshot(_ pb: NSPasteboard) -> [[(NSPasteboard.PasteboardType, Data)]] {
        (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
    }

    func restore(_ items: [[(NSPasteboard.PasteboardType, Data)]], to pb: NSPasteboard) {
        pb.clearContents()
        guard !items.isEmpty else { return }
        let objs: [NSPasteboardItem] = items.map { entries in
            let it = NSPasteboardItem()
            for (t, d) in entries { it.setData(d, forType: t) }
            return it
        }
        pb.writeObjects(objs)
    }

    // MARK: screen of the user's current focus
    static func activeScreen() -> NSScreen {
        if let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != Bundle.main.bundleIdentifier {
            let a = AXUIElementCreateApplication(app.processIdentifier)
            var w: CFTypeRef?
            if AXUIElementCopyAttributeValue(a, kAXFocusedWindowAttribute as CFString, &w) == .success, let w {
                let win = w as! AXUIElement
                var pv: CFTypeRef?, sv: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &pv) == .success,
                   AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sv) == .success {
                    var p = CGPoint.zero, s = CGSize.zero
                    AXValueGetValue(pv as! AXValue, .cgPoint, &p); AXValueGetValue(sv as! AXValue, .cgSize, &s)
                    let primaryH = NSScreen.screens.first?.frame.height ?? 0
                    let center = CGPoint(x: p.x + s.width / 2, y: primaryH - (p.y + s.height / 2))
                    if let scr = NSScreen.screens.first(where: { $0.frame.contains(center) }) { return scr }
                }
            }
        }
        let m = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(m) } ?? NSScreen.main ?? NSScreen.screens[0]
    }
}
