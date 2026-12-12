import Cocoa
import SwiftUI

/// Owns the transparent, click-through panel that hosts the island at the top-centre of the active screen.
@MainActor
final class IslandController {
    let model: IslandModel
    private let panel: NSPanel
    private var closeWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    private let panelSize = CGSize(width: 640, height: 130)

    init(meter: LevelMeter) {
        model = IslandModel(meter: meter)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: panelSize),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: IslandView(m: model))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: panelSize)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    private func place(on screen: NSScreen) {
        let f = screen.frame
        panel.setFrame(NSRect(x: f.midX - panelSize.width / 2, y: f.maxY - panelSize.height,
                              width: panelSize.width, height: panelSize.height), display: false)
        let top = screen.safeAreaInsets.top
        if top > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            model.hasNotch = true
            model.notchHeight = top
            model.notchWidth = f.width - l.width - r.width
        } else {
            model.hasNotch = false
        }
    }

    /// Open the island (or update it if already open) with a phase.
    func show(_ phase: IslandPhase, lang: Lang, screen: NSScreen? = nil) {
        closeWork?.cancel(); hideWork?.cancel()
        let wasOpen = model.shapeOpen
        if !wasOpen || !panel.isVisible { place(on: screen ?? TextInserter.activeScreen()) }
        model.lang = lang
        if wasOpen {
            model.phase = phase
            return
        }
        model.phase = phase
        panel.orderFrontRegardless()
        DispatchQueue.main.async {
            self.model.shapeOpen = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.model.contentShown = true }
        }
    }

    func update(_ phase: IslandPhase) { model.phase = phase }
    func setLang(_ lang: Lang) { model.lang = lang }

    /// Apple-style close: content blurs out first, then the body collapses back into the notch / pill.
    func close(after delay: TimeInterval = 0) {
        closeWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.model.contentShown = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                self.model.shapeOpen = false
                let h = DispatchWorkItem { [weak self] in self?.panel.orderOut(nil) }
                self.hideWork = h
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: h)
            }
        }
        closeWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }
}
