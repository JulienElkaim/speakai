import Cocoa
import ApplicationServices

/// Global trigger shortcuts via a CGEventTap. Matched shortcuts are swallowed so they never reach other apps.
/// Supports a key with optional modifiers (⌃⌥K, F19) and modifier-only combos (⌃⌥, fired on release).
final class HotkeyManager {
    enum Trigger: Equatable { case dictate(Lang), readAloud }

    var enShortcut = Shortcut.defaultEN
    var frShortcut = Shortcut.defaultFR
    var ttsShortcut = Shortcut.defaultTTS
    var onTrigger: ((Lang) -> Void)?
    var onReadAloud: (() -> Void)?
    var onEscape: (() -> Void)?
    var onSpace: (() -> Void)?
    /// While true, Escape cancels the current dictation / processing (and is swallowed).
    var escapeArmed = false
    /// While true, Space pauses / resumes listening (and is swallowed).
    var spaceArmed = false
    /// Set by the shortcut recorder in Settings: every event passes through untouched.
    static var recording = false

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retry: Timer?
    private var swallowedKeys = Set<Int>()      // keyDowns we ate: their keyUp must be eaten too
    private var pendingModOnly: Trigger?        // modifier-only combo currently held, fires on release
    private var modOnlyBlocked = false          // a real key was typed while modifiers were down

    var isActive: Bool { tap != nil }

    static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    func start() {
        stop()
        guard install() else {
            // Not trusted yet: keep retrying so it comes alive as soon as the user grants access.
            retry = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] t in
                if self?.install() == true { t.invalidate(); self?.retry = nil }
            }
            return
        }
    }

    func stop() {
        retry?.invalidate(); retry = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
        swallowedKeys.removeAll(); pendingModOnly = nil; modOnlyBlocked = false
    }

    @discardableResult
    private func install() -> Bool {
        guard tap == nil, AXIsProcessTrusted() else { return false }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask), callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        tap = t
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    private var shortcuts: [(Shortcut, Trigger)] { [(enShortcut, .dictate(.en)), (frShortcut, .dictate(.fr)), (ttsShortcut, .readAloud)] }

    private func shortcut(for t: Trigger) -> Shortcut { shortcuts.first { $0.1 == t }!.0 }

    private func fire(_ t: Trigger) {
        DispatchQueue.main.async { [weak self] in
            switch t {
            case .dictate(let l): self?.onTrigger?(l)
            case .readAloud: self?.onReadAloud?()
            }
        }
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let pass = Unmanaged.passUnretained(event)
        if Self.recording { pendingModOnly = nil; swallowedKeys.removeAll(); return pass }

        let mods = Shortcut.mask(event.flags)

        if type == .flagsChanged {
            handleFlags(mods)
            return pass
        }
        guard type == .keyDown || type == .keyUp else { return pass }
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))

        if type == .keyUp {
            return swallowedKeys.remove(code) != nil ? nil : pass
        }

        // keyDown: a real key was typed, so a pending modifier-only combo is not a combo anymore.
        pendingModOnly = nil
        if mods != 0 { modOnlyBlocked = true }
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        if let trigger = shortcuts.first(where: { $0.0.keyCode == code && $0.0.modifiers == mods })?.1 {
            swallowedKeys.insert(code)
            if !isRepeat { fire(trigger) }
            return nil
        }
        if code == 49 && spaceArmed && mods & (ModMask.cmd | ModMask.ctrl | ModMask.opt) == 0 {   // Space
            swallowedKeys.insert(code)
            if !isRepeat { DispatchQueue.main.async { [weak self] in self?.onSpace?() } }
            return nil
        }
        if code == 53 && escapeArmed {   // Escape
            swallowedKeys.insert(code)
            if !isRepeat { DispatchQueue.main.async { [weak self] in self?.onEscape?() } }
            return nil
        }
        return pass
    }

    /// Modifier-only shortcuts: armed when exactly those modifiers are down, fired when one is released.
    private func handleFlags(_ mods: Int) {
        if let trigger = pendingModOnly {
            let target = shortcut(for: trigger).modifiers
            if mods != target {
                pendingModOnly = nil
                if !modOnlyBlocked && mods & ~target == 0 {     // released (didn't add another modifier)
                    fire(trigger)
                } else { modOnlyBlocked = true }
            }
        } else if !modOnlyBlocked, mods != 0,
                  let trigger = shortcuts.first(where: { $0.0.keyCode == nil && $0.0.modifiers == mods })?.1 {
            pendingModOnly = trigger
        }
        if mods == 0 { modOnlyBlocked = false; pendingModOnly = nil }
    }
}
