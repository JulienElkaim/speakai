import SwiftUI

/// The app icon, drawn in code (same visual language as the island). Rendered by `SpeakAI --icon out.png`.
struct AppIconView: View {
    private let pal = IslandModel.palette
    // Bell-shaped voice envelope, slightly asymmetric so it feels alive.
    private let heights: [CGFloat] = [0.22, 0.42, 0.70, 0.92, 1.00, 0.80, 0.58, 0.36, 0.18]
    private let rows = 9

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: 188, style: .continuous)
        ZStack {
            ZStack {
                tile.fill(RadialGradient(colors: [Color(red: 0.16, green: 0.12, blue: 0.30), Color(red: 0.04, green: 0.04, blue: 0.09)],
                                         center: UnitPoint(x: 0.5, y: 0.28), startRadius: 10, endRadius: 640))
                // soft colour bloom behind the wave
                Ellipse()
                    .fill(RadialGradient(colors: [pal[1].opacity(0.40), pal[0].opacity(0.18), .clear], center: .center, startRadius: 0, endRadius: 330))
                    .frame(width: 720, height: 420).blur(radius: 46)
                wave.frame(width: 560, height: 470)
                // AI border: glow + crisp line
                tile.strokeBorder(AngularGradient(colors: pal, center: .center, angle: .degrees(-35)), lineWidth: 26).blur(radius: 22).opacity(0.65)
                tile.strokeBorder(AngularGradient(colors: pal, center: .center, angle: .degrees(-35)), lineWidth: 9)
                // glass highlight
                tile.fill(LinearGradient(colors: [.white.opacity(0.13), .white.opacity(0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.42)))
                    .padding(10)
            }
            .frame(width: 824, height: 824)
            .clipShape(tile)
            .shadow(color: .black.opacity(0.45), radius: 26, y: 16)
        }
        .frame(width: 1024, height: 1024)
    }

    private var wave: some View {
        Canvas { g, size in
            let cols = heights.count
            let colW = size.width / CGFloat(cols), rowH = size.height / CGFloat(rows)
            let mid = CGFloat(rows - 1) / 2
            for c in 0..<cols {
                let x = (CGFloat(c) + 0.5) * colW
                let color = pal[min(c * (pal.count - 1) / (cols - 1), pal.count - 1)]
                let half = heights[c] * (mid + 0.45)
                for r in 0..<rows {
                    let dy = abs(CGFloat(r) - mid)
                    let lit = max(0, min(1, half - dy + 0.5))
                    let y = (CGFloat(r) + 0.5) * rowH
                    let radius = 7 + 24 * lit * (1 - 0.18 * dy / mid)
                    let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                    if lit > 0.02 {
                        var glow = g
                        glow.addFilter(.blur(radius: 14))
                        glow.fill(Path(ellipseIn: rect.insetBy(dx: -10, dy: -10)), with: .color(color.opacity(0.75 * lit)))
                        g.fill(Path(ellipseIn: rect), with: .color(color))
                        g.fill(Path(ellipseIn: rect.insetBy(dx: radius * 0.55, dy: radius * 0.55).offsetBy(dx: -radius * 0.18, dy: -radius * 0.22)),
                               with: .color(.white.opacity(0.35 * lit)))   // tiny specular
                    } else {
                        g.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.16)))
                    }
                }
            }
        }
    }
}
