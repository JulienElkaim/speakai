import SwiftUI

enum IslandPhase: Equatable {
    case listening, paused, speaking, preparing, vocalizing, loading, transcribing, reformulating, writing
    case done, copied
    case notice(String)
    case error(String)

    var label: String {
        switch self {
        case .listening: return "Listening…"
        case .paused: return "Paused — Space to resume"
        case .speaking: return "Reading aloud…"
        case .preparing: return "Preparing voice…"
        case .vocalizing: return "Making it natural…"
        case .loading: return "Loading models…"
        case .transcribing: return "Transcribing…"
        case .reformulating: return "Reformulating…"
        case .writing: return "Writing…"
        case .done: return "Done"
        case .copied: return "Copied to clipboard"
        case .notice(let s), .error(let s): return s
        }
    }
    var isBusy: Bool {
        switch self { case .loading, .preparing, .vocalizing, .transcribing, .reformulating, .writing: return true; default: return false }
    }
}

/// Drives the island view. Level data lives in `meter` (read per frame, not published).
final class IslandModel: ObservableObject {
    @Published var phase: IslandPhase = .listening
    @Published var lang: Lang = .fr
    @Published var shapeOpen = false       // island body expanded (vs. collapsed into the notch / pill)
    @Published var contentShown = false    // inner content visible
    @Published var hasNotch = false
    @Published var notchWidth: CGFloat = 0
    @Published var notchHeight: CGFloat = 0
    var meter: LevelMeter

    init(meter: LevelMeter) { self.meter = meter }

    // MARK: geometry
    static let palette: [Color] = [
        Color(red: 0.62, green: 0.40, blue: 1.00), Color(red: 0.25, green: 0.55, blue: 1.00),
        Color(red: 0.15, green: 0.85, blue: 0.95), Color(red: 0.45, green: 0.95, blue: 0.70),
        Color(red: 1.00, green: 0.45, blue: 0.75), Color(red: 1.00, green: 0.62, blue: 0.32),
        Color(red: 0.62, green: 0.40, blue: 1.00),
    ]

    var barHeight: CGFloat { hasNotch ? notchHeight : 38 }
    var topInset: CGFloat { hasNotch ? 0 : 9 }
    var islandHeight: CGFloat { hasNotch ? notchHeight + 8 : 38 }
    var cornerBottom: CGFloat { hasNotch ? 22 : 19 }
    var cornerTop: CGFloat { hasNotch ? 0 : 19 }
    var centerGap: CGFloat { hasNotch ? notchWidth : 14 }

    var labelWidth: CGFloat {
        let f = NSFont.systemFont(ofSize: 13, weight: .medium)
        return ceil((phase.label as NSString).size(withAttributes: [.font: f]).width)
    }
    var showsChip: Bool {
        switch phase { case .notice, .error: return false; default: return true }
    }
    var leftWing: CGFloat { hasNotch ? 84 : 76 }
    var rightWing: CGFloat { labelWidth + (showsChip ? 8 + 30 : 0) + 20 + 18 }
    var wing: CGFloat { max(leftWing, rightWing) }

    var openWidth: CGFloat {
        hasNotch ? centerGap + 2 * wing : leftWing + rightWing + 4
    }
    var closedSize: CGSize { hasNotch ? CGSize(width: notchWidth, height: notchHeight) : CGSize(width: 60, height: 20) }
}
