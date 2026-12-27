import SwiftUI
import Combine

final class SweepPointer: ObservableObject {
    @Published var inside = false
}

// Values from Duoasa/Liquid-Glass-Design-Spec, tokens.json. The dashboard
// artwork is opaque. Only controls above it enter the system glass compositor.
enum SweepPalette {
    static let blue = Color(red: 0.36, green: 0.58, blue: 0.98)
    static let cyan = Color(red: 0.32, green: 0.82, blue: 0.92)
    static let emerald = Color(red: 0.30, green: 0.86, blue: 0.56)
    static let amber = Color(red: 0.98, green: 0.75, blue: 0.32)
    static let indigo = Color(red: 0.31, green: 0.27, blue: 0.90)
    static let ocean = Color(red: 0.15, green: 0.39, blue: 0.92)
    static let sky = Color(red: 0.22, green: 0.74, blue: 0.97)
}

struct GlassRow<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10, content: content)
        }
    }
}

/// The context chooses the material. Clear requires a known, dark backing.
/// System toolbars and light/dark pages adapt to the system appearance.
struct SweepGlass: ButtonStyle {
    enum Surface { case native, primary, secondary }
    let surface: Surface
    var height: CGFloat
    init(_ surface: Surface = .native, height: CGFloat = 28) {
        self.surface = surface
        self.height = height
    }

    func makeBody(configuration: Configuration) -> some View {
        GlassLabel(configuration: configuration, surface: surface, height: height)
    }

    private struct GlassLabel: View {
        let configuration: ButtonStyle.Configuration
        let surface: Surface
        let height: CGFloat
        @Environment(\.isEnabled) private var enabled
        @StateObject private var pointer = SweepPointer()
        private var motion = SweepMotion()
        private var pressed: Bool { enabled && configuration.isPressed }
        private var active: Bool { enabled && pointer.inside }
        private var effect: Glass {
            switch surface {
            case .native: return .regular
            case .primary:
                // Keep the blue sweep visible through the button at rest and on hover.
                let tint = !enabled ? 0.03 : pressed ? 0.18 : active ? 0.12 : 0.06
                return .clear.tint(.white.opacity(tint))
            case .secondary: return .clear
            }
        }
        private var ink: Color {
            switch surface {
            case .primary:
                if motion.solid { Color(white: enabled ? 0.06 : 0.26) }
                else { Color.white.opacity(enabled ? 0.96 : 0.62) }
            case .secondary: Color.white.opacity(!enabled ? 0.40 : active ? 1 : 0.88)
            case .native: !enabled ? .secondary : configuration.role == .destructive ? .red : .primary
            }
        }
        private var solid: Color {
            switch surface {
            case .primary: .white
            case .secondary: Color(white: 0.08)
            case .native: Color(nsColor: .controlBackgroundColor)
            }
        }
        var body: some View {
            let native = surface == .native
            let shape = RoundedRectangle(cornerRadius: native ? 10 : height / 2, style: .continuous)
            configuration.label
                .font(surface == .primary ? SweeperType.action : SweeperType.medium)
                .foregroundStyle(ink)
                .shadow(color: native || motion.solid ? .clear : .black.opacity(0.32), radius: 2, y: 0.5)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, native ? (height == 28 ? 12 : 16) : 20)
                .frame(height: height)
                .contentShape(shape)
                .background { if motion.solid { shape.fill(solid) } }
                .glassEffect(motion.solid ? .identity : effect.interactive(enabled && !motion.subdued), in: shape)
                .overlay {
                    if motion.increased || motion.solid {
                        shape.strokeBorder(ink.opacity(0.30), lineWidth: 0.5).allowsHitTesting(false)
                    }
                }
                .scaleEffect(motion.subdued ? 1 : pressed ? 0.985 : active ? 1.01 : 1)
                .animation(motion.subdued ? nil : .easeOut(duration: 0.14), value: active)
                .animation(motion.subdued ? nil : .easeOut(duration: 0.09), value: pressed)
                .onHover { pointer.inside = $0 }
        }
    }
}

/// A static, low-frequency backplate gives the clear controls detail to refract.
/// No blur, offscreen snapshots or idle animation. The bright region stays to
/// the right of the readout, even when the split view is at its minimum width.
struct SweepBackdrop: View {
    private var motion = SweepMotion()
    var body: some View {
        let base = Color(white: 0.062)
        ZStack {
            base
            if !motion.solid {
                MeshGradient(width: 4, height: 3, points: [
                    [0,0], [0.38,0], [0.73,0], [1,0],
                    [0,0.72], [0.39,0.82], [0.79,0.54], [1,0.24],
                    [0,1], [0.27,1], [0.61,1], [1,1]
                ], colors: [
                    base, base, .black, SweepPalette.indigo.opacity(0.30),
                    base, SweepPalette.ocean.opacity(0.46), SweepPalette.sky.opacity(0.62), SweepPalette.indigo.opacity(0.46),
                    SweepPalette.indigo.opacity(0.62), SweepPalette.ocean, SweepPalette.indigo.opacity(0.62), base
                ])
                RadialGradient(colors: [SweepPalette.blue.opacity(0.15), .clear],
                               center: .top, startRadius: 10, endRadius: 300)
                LinearGradient(colors: [.black.opacity(motion.increased ? 0.64 : 0.22), .clear],
                               startPoint: .leading, endPoint: .trailing)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
