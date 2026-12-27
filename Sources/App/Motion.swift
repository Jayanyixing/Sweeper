import SwiftUI

/// Small, interruptible transitions. No off-screen content or infinite timers.
struct SweepMotion: DynamicProperty {
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.accessibilityReduceTransparency) var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    var subdued: Bool { reduce || ProcessInfo.processInfo.isLowPowerModeEnabled }
    var solid: Bool { opaque }
    var increased: Bool { contrast == .increased }
    var move: Animation? { subdued ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.38) }
    var response: Animation? { subdued ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.24) }
    // Swap labels separately from the morph, so counters never stretch
    // or overlap while the control moves into its new position.
    var labelSwap: AnyTransition {
        if subdued { return .identity }
        return .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.20).delay(0.10)),
                           removal: .opacity.animation(.easeOut(duration: 0.10)))
    }
    var detail: AnyTransition {
        subdued ? .opacity : .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 8)),
            removal: .opacity)
    }
    var reveal: AnyTransition {
        subdued ? .opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)).combined(with: .offset(y: 5))
    }
}

struct SweepPress: ButtonStyle {
    var factor: CGFloat = 0.985
    @Environment(\.accessibilityReduceMotion) private var reduce
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduce && configuration.isPressed ? factor : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(reduce ? nil : .easeOut(duration: configuration.isPressed ? 0.09 : 0.14),
                       value: configuration.isPressed)
    }
}

struct SweepSegments<Value: Hashable>: View {
    let label: String
    let choices: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    var small = false
    private var motion = SweepMotion()
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 1) {
            ForEach(choices, id: \.self) { value in
                let active = selection == value
                Button {
                    withAnimation(motion.response) { selection = value }
                } label: {
                    Text(title(value))
                        .font(active ? SweeperType.heading : SweeperType.medium)
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .monospacedDigit().contentTransition(.numericText())
                        .padding(.horizontal, small ? 4 : 8)
                        .frame(maxWidth: .infinity, minHeight: small ? 20 : 28)
                        .contentShape(Capsule())
                }
                .buttonStyle(SweepPress(factor: 0.96))
                .anchorPreference(key: SelectionAnchor.self, value: .bounds) { active ? $0 : nil }
                .accessibilityLabel(label + "，" + title(value))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(4)
        .modifier(SelectionLens(sidebar: false))
        .background(.primary.opacity(0.07), in: .capsule)
        .opacity(enabled ? 1 : 0.6)
        .animation(motion.response, value:selection)
    }
}

// Only the outline of the selected control enters the glass renderer. The
// text and icons are sibling controls above the entire effect container.
struct SelectionAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let selected = nextValue() { value = selected }
    }
}

struct SelectionLens: ViewModifier {
    let sidebar: Bool
    private var motion = SweepMotion()
    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(SelectionAnchor.self) { selected in
            GeometryReader { proxy in
                if let selected {
                    let rect = proxy[selected]
                    // Keep the glass behind the glyphs, even mid-flight.
                    let lens = Capsule(style: .continuous)
                    GlassEffectContainer(spacing: 0) {
                        lens.fill(motion.solid ? Color(nsColor: .controlBackgroundColor) : .clear)
                            .frame(width: rect.width, height: rect.height)
                            .glassEffect(motion.solid ? .identity : .regular, in: lens)
                            .overlay {
                                if motion.solid || motion.increased {
                                    lens.strokeBorder(.primary.opacity(0.30), lineWidth: 0.5)
                                }
                            }
                    }
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .animation(sidebar ? motion.move : motion.response, value: rect)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Window-local reading positions. No files or search terms are persisted.
@MainActor final class ScrollMemory {
    private var offsets = [String: CGFloat]()
    func read(_ key: String) -> CGFloat { offsets[key] ?? 0 }
    func save(_ y: CGFloat, for key: String) {
        if y <= 0 { offsets.removeValue(forKey:key); return }
        if offsets.count > 96 && offsets[key] == nil, let first = offsets.keys.first {
            offsets.removeValue(forKey: first)
        }
        offsets[key] = y
    }
    func clear() { offsets.removeAll() }
}

private enum ScrollMemoryKey: EnvironmentKey {
    static let defaultValue: ScrollMemory? = nil
}
extension EnvironmentValues {
    var sweepScrollMemory: ScrollMemory? {
        get { self[ScrollMemoryKey.self] }
        set { self[ScrollMemoryKey.self] = newValue }
    }
}

@MainActor private final class PageOffset: ObservableObject {
    @Published var position = ScrollPosition()
    var active = false
}
private struct ReadingPosition: ViewModifier {
    let key: String
    @Environment(\.sweepScrollMemory) private var memory
    @StateObject private var offset = PageOffset()
    func body(content: Content) -> some View {
        content
            .scrollPosition($offset.position)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { _, y in
                if offset.active { memory?.save(y, for:key) }
            }
            .onAppear {
                offset.active = true
                if let y = memory?.read(key), y > 0 {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { offset.position.scrollTo(y:y) }
                }
            }
            .onDisappear { offset.active = false }
    }
}

extension View {
    func rememberScroll(key: String) -> some View { modifier(ReadingPosition(key:key)) }
}

/// Only the backdrop refracts. Never wrap another glass button in this modifier.
struct ActionSurface: ViewModifier {
    private var motion = SweepMotion()
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .padding(.vertical, 8).padding(.horizontal, 16)
            .frame(minHeight: 36)
            // Apply the effect to the padded content itself. A separate glass
            // subview in .background can sample the text inside a glass group.
            .background { if motion.solid { shape.fill(Color(nsColor: .controlBackgroundColor)) } }
            .glassEffect(motion.solid ? .identity : .regular, in: shape)
            .overlay {
                if motion.increased || motion.solid {
                    shape.strokeBorder(.primary.opacity(0.30), lineWidth: 0.5).allowsHitTesting(false)
                }
            }
    }
}
