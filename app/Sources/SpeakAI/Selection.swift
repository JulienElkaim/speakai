import Cocoa
import ApplicationServices

/// Remembers when the clipboard last changed (not what it contains), so that "I just selected / copied this" can be honoured
/// by apps and terminals that copy on selection. Our own clipboard writes are ignored.
@MainActor
enum ClipboardWatch {
    private static var lastCount = NSPasteboard.general.changeCount
    private static var own = Set<Int>()
    private(set) static var lastExternalChange = Date.distantPast
    private static var timer: Timer?

    static func start() {
        lastCount = NSPasteboard.general.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
            let c = NSPasteboard.general.changeCount
            if c != lastCount {
                lastCount = c
                if own.remove(c) == nil { lastExternalChange = Date() }
            }
        }
    }
    /// Call right after we write to the pasteboard ourselves.
    static func markOwn() { own.insert(NSPasteboard.general.changeCount) }
}

/// Gets the text currently selected in the frontmost app. Tried in order, each only if the previous found nothing:
/// 1. Accessibility (no side effects)   2. a simulated ⌘C   3. the app's own Edit ▸ Copy menu item
/// 4. whatever was copied in the last few seconds (terminals / apps that copy on selection).
@MainActor
final class SelectionReader {
    private let inserter: TextInserter
    init(inserter: TextInserter) { self.inserter = inserter }

    func read() async -> String? {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        let force = ProcessInfo.processInfo.environment["SPEAKAI_FORCE_COPY"] ?? ""   // test hook: "1" skip AX · "menu" skip AX + ⌘C · "recent" only the clipboard
        var steps: [String] = []

        if force == "" {
            let ax = accessibilitySelection()
            steps.append("AX " + (ax.map { "\($0.count) chars" } ?? "unavailable"))
            if let t = ax, !blank(t) { Log.app("selection in \(front): \(steps.joined(separator: " → ")) ✓"); return t }
        }
        if force == "" || force == "1" {
            let t = await copy(via: .keystroke)
            steps.append("⌘C " + (t.map { "\($0.count) chars" } ?? "none"))
            if let t { Log.app("selection in \(front): \(steps.joined(separator: " → ")) ✓"); return t }
        }
        if force != "recent" {
            let t = await copy(via: .menu)
            steps.append("menu Copy " + (t.map { "\($0.count) chars" } ?? "none"))
            if let t { Log.app("selection in \(front): \(steps.joined(separator: " → ")) ✓"); return t }
        }
        let age = Date().timeIntervalSince(ClipboardWatch.lastExternalChange)
        if age < 8, let t = NSPasteboard.general.string(forType: .string), !blank(t) {
            steps.append("recent clipboard (\(Int(age)) s ago, \(t.count) chars)")
            Log.app("selection in \(front): \(steps.joined(separator: " → ")) ✓")
            return t
        }
        steps.append("clipboard not recent (\(age > 3600 ? "long ago" : "\(Int(age)) s"))")
        Log.app("selection in \(front): \(steps.joined(separator: " → ")) ✗")
        return nil
    }

    private func blank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // MARK: 1. Accessibility
    private func accessibilitySelection() -> String? {
        guard let el = inserter.focusedElement() else { return nil }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &v) == .success else { return nil }
        return v as? String
    }

    // MARK: 2 & 3. Copy, then read the clipboard (and put the user's clipboard back)
    private enum CopyMethod { case keystroke, menu }

    private func copy(via method: CopyMethod) async -> String? {
        let pb = NSPasteboard.general
        let saved = inserter.snapshot(pb)
        let before = pb.changeCount
        switch method {
        case .keystroke:
            let src = CGEventSource(stateID: .hidSystemState)
            let down = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: true)   // C
            let up = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: false)
            down?.flags = .maskCommand; up?.flags = .maskCommand
            down?.post(tap: .cghidEventTap); up?.post(tap: .cghidEventTap)
        case .menu:
            guard pressCopyMenuItem() else { return nil }
        }
        var waited = 0
        while pb.changeCount == before, waited < 600 {
            try? await Task.sleep(nanoseconds: 25_000_000); waited += 25
        }
        guard pb.changeCount != before else { return nil }          // nothing was selected: Copy did nothing
        let text = pb.string(forType: .string)
        inserter.restore(saved, to: pb)
        ClipboardWatch.markOwn()
        guard let text, !blank(text) else { return nil }
        return text
    }

    /// Presses the frontmost app's Edit ▸ Copy (found by its ⌘C shortcut, so it works in any language).
    private func pressCopyMenuItem() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
            var v: CFTypeRef?; return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
        }
        func kids(_ el: AXUIElement) -> [AXUIElement] { (attr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? [] }
        guard let bar = attr(AXUIElementCreateApplication(app.processIdentifier), kAXMenuBarAttribute as String) else { return false }
        for item in kids(bar as! AXUIElement) {
            for menu in kids(item) {
                for entry in kids(menu) {
                    guard (attr(entry, "AXMenuItemCmdChar") as? String)?.uppercased() == "C",
                          (attr(entry, "AXMenuItemCmdModifiers") as? Int ?? -1) == 0,          // ⌘ only
                          (attr(entry, kAXEnabledAttribute as String) as? Bool) ?? true else { continue }
                    return AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }
}
