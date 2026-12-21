import SwiftUI

/// Dark navy "cyber" theme.
/// Base: map-app dark palette (#0F172A / #192134 / #94A3B8), accent: electric cyan.
enum Theme {
    static let bg        = Color(hex: 0x020817)   // deepest navy (window / intro)
    static let glass     = Color(hex: 0x0F172A)   // navy tint for frosted panels
    static let card      = Color(hex: 0x192134)
    static let border    = Color(hex: 0x1E3A5F)
    static let hairline  = Color.white.opacity(0.10)
    static let neon      = Color(hex: 0x38BDF8)   // electric cyan-blue (primary accent)
    static let neonHi    = Color(hex: 0x7DD3FC)
    static let deepBlue  = Color(hex: 0x2563EB)
    static let text      = Color(hex: 0xE2E8F0)
    static let muted     = Color(hex: 0x94A3B8)   // ≥4.5:1 on navy
    static let danger    = Color(hex: 0xF87171)
    static let amber     = Color(hex: 0xFBBF24)   // warnings
    static let you       = Color(hex: 0xF472B6)   // real location (magenta)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

extension View {
    func neonGlow(_ color: Color = Theme.neon, radius: CGFloat = 8) -> some View {
        shadow(color: color.opacity(0.55), radius: radius)
    }

    /// Dark halo so HUD text without a panel stays readable on any map imagery.
    func hudShadow() -> some View {
        shadow(color: .black.opacity(0.9), radius: 1.5, y: 1)
            .shadow(color: .black.opacity(0.5), radius: 6)
    }

    /// Frosted navy glass: backdrop blur + translucent tint + thin cyan edge.
    func glassPanel(cornerRadius: CGFloat = 16, tint: Double = 0.42) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Theme.glass.opacity(tint))
                    shape.fill(LinearGradient(colors: [Theme.neon.opacity(0.10), .clear],
                                              startPoint: .top, endPoint: .center))
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(colors: [Theme.neon.opacity(0.60), Theme.neon.opacity(0.12)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 1)
            }
            .clipShape(shape)
            .shadow(color: Theme.neon.opacity(0.16), radius: 22)
            .shadow(color: .black.opacity(0.40), radius: 16, y: 6)
    }
}

struct SectionLabel: View {
    let text: String
    var body: some View {
        Text("// " + text.uppercased())
            .font(Theme.mono(10, .semibold))
            .foregroundStyle(Theme.muted)
            .tracking(1.5)
            .accessibilityAddTraits(.isHeader)
    }
}

struct NeonButtonStyle: ButtonStyle {
    var prominent = true
    func makeBody(configuration: Configuration) -> some View {
        NeonButtonBody(configuration: configuration, prominent: prominent)
    }
}

private struct NeonButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    @LocalState private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        configuration.label
            .font(Theme.mono(12, .bold))
            .foregroundStyle(prominent ? Theme.glass : Theme.neonHi)   // navy on cyan ≈ 8:1
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(prominent ? (hover ? Theme.neonHi : Theme.neon)
                                    : (hover ? Theme.neon.opacity(0.12) : .clear))
            )
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.neon, lineWidth: prominent ? 0 : 1))
            .neonGlow(radius: hover && enabled ? 14 : 5)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(enabled ? 1 : 0.45)
            .animation(.easeOut(duration: 0.15), value: hover)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

/// Drop-in for `@State` that does not need the SwiftUI macro plugin
/// (Command Line Tools ship without it; only full Xcode has it).
@propertyWrapper
struct LocalState<Value>: DynamicProperty {
    private var storage: State<Value>
    init(wrappedValue: Value) { storage = State(initialValue: wrappedValue) }
    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }
    var projectedValue: Binding<Value> { storage.projectedValue }
}

/// Label on the left, switch pinned to the right.
struct SettingToggle: View {
    let title: String
    let isOn: Binding<Bool>

    var body: some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            Toggle(title, isOn: isOn)        // title kept for VoiceOver
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Theme.neon)
        }
        .frame(minHeight: 28)
    }
}
