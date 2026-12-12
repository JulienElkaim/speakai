import SwiftUI

struct IslandView: View {
    @ObservedObject var m: IslandModel

    var body: some View {
        let size = m.shapeOpen ? CGSize(width: m.openWidth, height: m.islandHeight) : m.closedSize
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: m.shapeOpen ? m.cornerTop : 0, bottomLeadingRadius: m.shapeOpen ? m.cornerBottom : (m.hasNotch ? 10 : 10),
            bottomTrailingRadius: m.shapeOpen ? m.cornerBottom : (m.hasNotch ? 10 : 10), topTrailingRadius: m.shapeOpen ? m.cornerTop : 0,
            style: .continuous)

        let ext: CGFloat = m.hasNotch ? 12 : 0   // push the flat top edge (and its border) above the screen
        ZStack(alignment: .top) {
            Color.clear
            ZStack(alignment: .top) {
                shape
                    .fill(Color.black)
                    .overlay(AIBorder(shape: shape, meter: m.meter, active: m.shapeOpen, phase: m.phase))
                    .frame(width: size.width, height: size.height + ext)
                    .offset(y: -ext)
                content
                    .frame(width: size.width, height: m.barHeight)
                    .opacity(m.contentShown ? 1 : 0)
                    .blur(radius: m.contentShown ? 0 : 8)
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .compositingGroup()
            .shadow(color: .black.opacity(m.shapeOpen ? 0.45 : 0), radius: 16, y: 8)
            .padding(.top, m.topInset)
            .opacity(m.hasNotch || m.shapeOpen ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(m.shapeOpen ? .spring(response: 0.46, dampingFraction: 0.70) : .spring(response: 0.42, dampingFraction: 0.88),
                   value: m.shapeOpen)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: m.phase)
        .animation(.easeInOut(duration: m.contentShown ? 0.28 : 0.16), value: m.contentShown)
    }

    // MARK: content
    private var content: some View {
        HStack(spacing: 0) {
            leftContent
                .frame(width: m.hasNotch ? m.wing : m.leftWing, alignment: .center)
            if m.hasNotch { Spacer().frame(width: m.centerGap) }
            rightContent
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: m.barHeight)
        .padding(.top, 0)
    }

    @ViewBuilder private var leftContent: some View {
        ZStack {
            switch m.phase {
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(LinearGradient(colors: [Color(red: 0.45, green: 0.95, blue: 0.70), Color(red: 0.15, green: 0.85, blue: 0.95)], startPoint: .top, endPoint: .bottom))
                    .symbolEffect(.bounce, value: m.phase)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            case .copied:
                ClipboardGlyph()
                    .frame(width: 17, height: 20)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            case .notice:
                Image(systemName: "waveform.slash")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            case .error:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Color(red: 1, green: 0.62, blue: 0.32))
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            default:
                VoiceDots(meter: m.meter, mode: (m.phase == .listening || m.phase == .speaking) ? .listening : (m.phase == .paused ? .paused : .thinking))
                    .frame(width: 52, height: 26)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder private var rightContent: some View {
        HStack(spacing: 8) {
            ShimmerText(text: m.phase.label, shimmer: m.phase.isBusy || m.phase == .listening || m.phase == .speaking)
                .id(m.phase.label)
                .transition(.blurReplace)
            if m.showsChip { LangChip(lang: m.lang) }
        }
        .padding(.trailing, m.hasNotch ? 0 : 0)
    }
}

// MARK: - Text with a moving highlight

struct ShimmerText: View {
    let text: String
    let shimmer: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !shimmer)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let x = shimmer ? (t.truncatingRemainder(dividingBy: 1.8) / 1.8) * 2.6 - 0.8 : 0.5
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1).fixedSize()
                .foregroundStyle(
                    shimmer
                    ? AnyShapeStyle(LinearGradient(stops: [
                        .init(color: .white.opacity(0.55), location: max(x - 0.35, 0)),
                        .init(color: .white, location: min(max(x, 0.001), 0.999)),
                        .init(color: .white.opacity(0.55), location: min(x + 0.35, 1))],
                        startPoint: .leading, endPoint: .trailing))
                    : AnyShapeStyle(Color.white.opacity(0.95)))
        }
    }
}

struct LangChip: View {
    let lang: Lang
    var body: some View {
        Text(lang.badge)
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .tracking(0.6)
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(.white.opacity(0.13)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
            .contentTransition(.interpolate)
            .id(lang)
            .transition(.scale(scale: 0.6).combined(with: .opacity))
            .animation(.spring(response: 0.35, dampingFraction: 0.6), value: lang)
    }
}

// MARK: - AI gradient border

final class Spinner {
    var angle = 0.0, last = 0.0
    func step(_ t: Double, speed: Double) -> Double {
        if last == 0 { last = t }
        angle = (angle + (t - last) * speed).truncatingRemainder(dividingBy: 360)
        last = t
        return angle
    }
}

struct AIBorder<S: InsettableShape>: View {
    @State private var spinner = Spinner()
    let shape: S
    let meter: LevelMeter
    let active: Bool
    let phase: IslandPhase

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !active)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let level = Double(meter.value)
            let listening = phase == .listening || phase == .speaking
            let boost = listening ? 0.45 + 0.55 * level : (phase == .paused ? 0.3 : (phase.isBusy ? 0.85 : 0.6))
            let spin = Angle.degrees(spinner.step(t, speed: listening ? 70 + 140 * level : 95))
            let grad = AngularGradient(colors: IslandModel.palette, center: .center, angle: spin)
            ZStack {
                shape.stroke(grad, lineWidth: 7).blur(radius: 9).opacity(0.55 * boost)
                shape.stroke(grad, lineWidth: 3).blur(radius: 3).opacity(0.5 * boost)
                shape.strokeBorder(grad, lineWidth: 1.4).opacity(0.55 + 0.45 * boost)
            }
        }
        .opacity(active ? 1 : 0)
        .animation(.easeInOut(duration: 0.3), value: active)
        .allowsHitTesting(false)
    }
}

// MARK: - Voice visualiser (dot matrix that compresses / extends with your voice)

struct VoiceDots: View {
    enum Mode { case listening, thinking, paused }
    let meter: LevelMeter
    let mode: Mode

    private let cols = 9
    private let rows = 7

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60)) { ctx in
            Canvas { g, size in
                let t = ctx.date.timeIntervalSinceReferenceDate
                let level = CGFloat(meter.value)
                let colW = size.width / CGFloat(cols)
                let rowH = size.height / CGFloat(rows)
                let mid = CGFloat(rows - 1) / 2
                for c in 0..<cols {
                    let x = (CGFloat(c) + 0.5) * colW
                    let pos = CGFloat(c) / CGFloat(cols - 1)
                    // envelope: loudest in the middle columns
                    let env = 0.35 + 0.65 * sin(pos * .pi)
                    let amp: CGFloat
                    switch mode {
                    case .listening:
                        let wob = 0.5 + 0.5 * sin(t * (5 + CGFloat(c) * 0.9) + CGFloat(c) * 1.7)
                        let breathe = 0.16 + 0.10 * sin(t * 2.0 + CGFloat(c) * 0.6)
                        amp = min(1, breathe + level * env * (0.55 + 0.45 * wob) * 1.5)
                    case .paused:
                        amp = 0.03 + 0.03 * (0.5 + 0.5 * sin(t * 1.4))
                    case .thinking:
                        let wave = 0.5 + 0.5 * sin(t * 5.5 - CGFloat(c) * 0.8)
                        amp = 0.18 + 0.62 * wave * env
                    }
                    let half = amp * (mid + 0.45)
                    let color = IslandModel.palette[min(c * (IslandModel.palette.count - 1) / (cols - 1), IslandModel.palette.count - 1)]
                    for r in 0..<rows {
                        let dy = abs(CGFloat(r) - mid)
                        let lit = max(0, min(1, half - dy + 0.5))
                        let y = (CGFloat(r) + 0.5) * rowH
                        // dots near the centre line pull toward it when quiet (compress) and spread when loud (extend)
                        let spread = 0.55 + 0.45 * amp
                        let yy = size.height / 2 + (y - size.height / 2) * spread
                        let radius = 0.9 + 1.55 * lit
                        let rect = CGRect(x: x - radius, y: yy - radius, width: radius * 2, height: radius * 2)
                        if lit > 0.02 {
                            var glow = g
                            glow.addFilter(.blur(radius: 2.2))
                            glow.fill(Path(ellipseIn: rect.insetBy(dx: -1.5, dy: -1.5)), with: .color(color.opacity(0.55 * lit)))
                            g.fill(Path(ellipseIn: rect), with: .color(color.opacity(0.35 + 0.65 * lit)))
                        } else {
                            g.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.16)))
                        }
                    }
                }
            }
        }
    }
}


// MARK: - Clipboard glyph (hand-drawn, strokes itself in, then ticks)

enum GlyphPreview { static var enabled = false }   // snapshot mode renders the finished state

struct ClipboardGlyph: View {
    @State private var board: CGFloat = GlyphPreview.enabled ? 1 : 0
    @State private var tick: CGFloat = GlyphPreview.enabled ? 1 : 0
    @State private var glow = false

    private let grad = LinearGradient(
        colors: [Color(red: 0.62, green: 0.40, blue: 1.0), Color(red: 0.25, green: 0.55, blue: 1.0), Color(red: 0.15, green: 0.85, blue: 0.95)],
        startPoint: .topLeading, endPoint: .bottomTrailing)

    var body: some View {
        GeometryReader { geo in
            let u = min(geo.size.width / 20, geo.size.height / 24)   // drawn on a 20 × 24 grid
            let sheet = Path(roundedRect: CGRect(x: 2.5 * u, y: 3.5 * u, width: 15 * u, height: 19 * u), cornerRadius: 3.6 * u, style: .continuous)
            let clip = Path(roundedRect: CGRect(x: 6.5 * u, y: 1.2 * u, width: 7 * u, height: 4.6 * u), cornerRadius: 2 * u, style: .continuous)
            let check = Path { p in
                p.move(to: CGPoint(x: 6.2 * u, y: 14 * u))
                p.addLine(to: CGPoint(x: 9 * u, y: 16.8 * u))
                p.addLine(to: CGPoint(x: 14 * u, y: 10.6 * u))
            }
            let style = StrokeStyle(lineWidth: 1.5 * u, lineCap: .round, lineJoin: .round)
            ZStack {
                ZStack {
                    sheet.trim(from: 0, to: board).stroke(grad, style: style)
                    clip.fill(Color.black).opacity(Double(board))
                    clip.trim(from: 0, to: board).stroke(grad, style: style)
                }
                .shadow(color: Color(red: 0.4, green: 0.5, blue: 1).opacity(glow ? 0.55 : 0.15), radius: glow ? 5 : 2)
                check.trim(from: 0, to: tick)
                    .stroke(LinearGradient(colors: [Color(red: 0.15, green: 0.85, blue: 0.95), Color(red: 0.45, green: 0.95, blue: 0.70)], startPoint: .leading, endPoint: .trailing),
                            style: StrokeStyle(lineWidth: 1.7 * u, lineCap: .round, lineJoin: .round))
                    .shadow(color: Color(red: 0.3, green: 0.95, blue: 0.75).opacity(0.6), radius: 3)
            }
        }
        .onAppear {
            guard !GlyphPreview.enabled else { return }
            withAnimation(.easeOut(duration: 0.42)) { board = 1 }
            withAnimation(.easeOut(duration: 0.3).delay(0.32)) { tick = 1 }
            withAnimation(.easeInOut(duration: 0.5).delay(0.55)) { glow = true }
        }
    }
}
