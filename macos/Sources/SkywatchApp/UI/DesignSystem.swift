import SwiftUI
import AppKit

enum SkyTheme {
    // Semantic Brand & Status Tokens
    static let sky = Color(red: 0.24, green: 0.74, blue: 0.99)
    static let skyDeep = Color(red: 0.12, green: 0.52, blue: 0.94)
    static let emerald = Color(red: 0.18, green: 0.84, blue: 0.62)
    static let amber = Color(red: 0.98, green: 0.74, blue: 0.18)
    static let rose = Color(red: 0.97, green: 0.34, blue: 0.44)
    static let violet = Color(red: 0.64, green: 0.52, blue: 0.98)

    // Elevation & Borders (designed over dark vibrancy glass)
    static let glassTint = Color(red: 0.06, green: 0.07, blue: 0.10).opacity(0.62)
    static let surfaceElevated = Color.white.opacity(0.075)
    static let surfaceSubtle = Color.white.opacity(0.045)
    static let hairline = Color.white.opacity(0.14)
    static let hairlineStrong = Color.white.opacity(0.24)

    // Typography Hierarchy
    static let textPrimary = Color.white.opacity(0.95)
    static let textSecondary = Color.white.opacity(0.68)
    static let textTertiary = Color.white.opacity(0.45)

    static func color(for overlayColor: OverlayColor?) -> Color {
        switch overlayColor ?? .sky {
        case .sky: return sky
        case .amber: return amber
        case .emerald: return emerald
        case .rose: return rose
        }
    }

    static func stateColor(_ state: String, connected: Bool) -> Color {
        guard connected else { return Color.gray }
        switch state {
        case "listening": return sky
        case "watching": return emerald
        case "thinking": return violet
        case "acting": return skyDeep
        case "confirming": return amber
        case "paused": return amber.opacity(0.85)
        case "error": return rose
        default: return emerald
        }
    }
}

/// Native macOS NSVisualEffectView wrapper for authentic Liquid Glass vibrancy.
struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

/// Reactive acoustic orb + micro-spectrum responding to live mic/TTS RMS levels.
struct AcousticOrbView: View {
    let state: String
    let isConnected: Bool
    let audioLevel: Double

    var body: some View {
        let accent = SkyTheme.stateColor(state, connected: isConnected)
        let energy = max(0.08, min(1.0, audioLevel))

        ZStack {
            Circle()
                .fill(accent.opacity(0.24 + energy * 0.28))
                .frame(width: 28 + energy * 8, height: 28 + energy * 8)
                .blur(radius: 5)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [.white.opacity(0.9), accent, accent.opacity(0.65)],
                        center: .topLeading,
                        startRadius: 2,
                        endRadius: 16
                    )
                )
                .frame(width: 24, height: 24)
                .overlay(
                    HStack(spacing: 1.8) {
                        ForEach(0..<4, id: \.self) { idx in
                            let weight = [0.55, 1.0, 0.8, 0.45][idx]
                            let barH = max(3.5, 4.0 + energy * 10.0 * weight)
                            Capsule()
                                .fill(Color.black.opacity(0.75))
                                .frame(width: 2, height: barH)
                        }
                    }
                )
                .shadow(color: accent.opacity(0.6), radius: 6)
        }
        .frame(width: 30, height: 30)
        .animation(.easeOut(duration: 0.08), value: audioLevel)
    }
}
