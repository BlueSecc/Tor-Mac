import SwiftUI

// MARK: - Digital glitch

/// One frame of a glitch burst: RGB channel split, horizontally displaced bands, a tear line.
struct GlitchFrame: Equatable {
    struct Band: Equatable {
        var y: CGFloat          // top, 0…1 of the height
        var h: CGFloat          // height, 0…1
        var dx: CGFloat         // horizontal displacement (pt)
    }

    var split: CGFloat
    var jitter: CGFloat
    var bands: [Band]
    var tear: CGFloat?          // y (0…1) of a thin bright line

    static func random(amplitude a: CGFloat) -> GlitchFrame {
        var bands: [Band] = []
        var y: CGFloat = 0
        while y < 1 {
            let h = min(1 - y, CGFloat.random(in: 0.05...0.26))
            let moved = Int.random(in: 0..<10) < 3                      // ~30 % of the bands slip
            bands.append(Band(y: y, h: h, dx: moved ? CGFloat.random(in: -a...a) * 1.7 : 0))
            y += h
        }
        return GlitchFrame(split: CGFloat.random(in: a * 0.3...a * 0.8) * (Bool.random() ? 1 : -1),
                           jitter: CGFloat.random(in: -a...a) * 0.25,
                           bands: bands,
                           tear: Bool.random() ? CGFloat.random(in: 0.1...0.9) : nil)
    }
}

/// Wraps content in short glitch bursts separated by quiet gaps; static with Reduce Motion.
/// `content(tint)` draws the content; a non-nil tint asks for a one-colour copy (an RGB "channel").
struct GlitchView<Content: View>: View {
    var amplitude: CGFloat = 6
    var gap: ClosedRange<Double> = 3...6            // seconds between bursts
    var burstOnAppear = true
    var trigger = 0                                  // change it to fire a burst now
    var label: String?                               // accessibility label (nil = decorative)
    @ViewBuilder let content: (Color?) -> Content

    @LocalState private var frame: GlitchFrame?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static var magenta: Color { Color(hex: 0xFF2D95) }
    static var cyan: Color { Color(hex: 0x00E5FF) }

    var body: some View {
        ZStack {
            if let f = frame {
                content(Self.magenta)
                    .offset(x: -f.split + f.jitter)
                    .opacity(0.8)
                    .blendMode(.plusLighter)
                content(Self.cyan)
                    .offset(x: f.split + f.jitter)
                    .opacity(0.8)
                    .blendMode(.plusLighter)
                ForEach(Array(f.bands.enumerated()), id: \.offset) { _, band in
                    content(nil)
                        .offset(x: band.dx + f.jitter)
                        .mask {
                            GeometryReader { g in
                                let pad = abs(band.dx) + 24
                                Rectangle()
                                    .frame(width: g.size.width + pad * 2, height: max(1, g.size.height * band.h))
                                    .offset(x: -pad, y: g.size.height * band.y)
                            }
                        }
                }
            } else {
                content(nil)
            }
        }
        .overlay {
            if let tear = frame?.tear {
                GeometryReader { g in
                    Rectangle()
                        .fill(Color.white.opacity(0.55))
                        .frame(width: g.size.width * 1.1, height: 1)
                        .offset(x: (frame?.jitter ?? 0) * 3 - g.size.width * 0.05, y: g.size.height * tear)
                }
                .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? "")
        .accessibilityHidden(label == nil)
        .task(id: "\(trigger)-\(reduceMotion)") { await run() }
    }

    private func run() async {
        guard !reduceMotion else { frame = nil; return }
        if burstOnAppear || trigger > 0 { await burst() }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(Double.random(in: gap)))
            if Task.isCancelled { break }
            await burst()
        }
        frame = nil
    }

    private func burst() async {
        for _ in 0..<Int.random(in: 4...7) {
            if Task.isCancelled { break }
            frame = .random(amplitude: amplitude)
            try? await Task.sleep(for: .milliseconds(Int.random(in: 45...85)))
        }
        frame = nil
    }
}

// MARK: - BLUESECC skull

/// Vector skull (fill with `FillStyle(eoFill: true)` so the eyes, nose and teeth are cut out).
struct SkullShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width / 100, rect.height / 108)
        let ox = rect.midX - 50 * s, oy = rect.midY - 54 * s
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
        var path = Path()
        // cranium, cheekbones, jaw
        path.move(to: p(10, 52))
        path.addCurve(to: p(50, 3), control1: p(6, 22), control2: p(26, 3))
        path.addCurve(to: p(90, 52), control1: p(74, 3), control2: p(94, 22))
        path.addCurve(to: p(86, 70), control1: p(91, 60), control2: p(89, 66))
        path.addQuadCurve(to: p(73, 77), control: p(82, 76))
        path.addLine(to: p(72, 96))
        path.addQuadCurve(to: p(64, 104), control: p(72, 104))
        path.addLine(to: p(36, 104))
        path.addQuadCurve(to: p(28, 96), control: p(28, 104))
        path.addLine(to: p(27, 77))
        path.addQuadCurve(to: p(14, 70), control: p(18, 76))
        path.addCurve(to: p(10, 52), control1: p(11, 66), control2: p(9, 60))
        path.closeSubpath()
        // slanted eye sockets
        for mirror in [false, true] {
            func q(_ x: CGFloat, _ y: CGFloat) -> CGPoint { p(mirror ? 100 - x : x, y) }
            path.move(to: q(19, 47))
            path.addQuadCurve(to: q(43, 53), control: q(32, 44))
            path.addQuadCurve(to: q(40, 64), control: q(46, 60))
            path.addQuadCurve(to: q(21, 61), control: q(28, 68))
            path.addQuadCurve(to: q(19, 47), control: q(14, 55))
            path.closeSubpath()
        }
        // nose
        path.move(to: p(50, 65))
        path.addLine(to: p(54.5, 76))
        path.addQuadCurve(to: p(50, 74.5), control: p(52.5, 77.5))
        path.addQuadCurve(to: p(45.5, 76), control: p(47.5, 77.5))
        path.closeSubpath()
        // mouth line and teeth
        path.addRect(CGRect(origin: p(31, 85), size: CGSize(width: 38 * s, height: 2.6 * s)))
        for x: CGFloat in [39.6, 48.9, 58.2] {
            path.addRect(CGRect(origin: p(x, 89.5), size: CGSize(width: 2.2 * s, height: 10.5 * s)))
        }
        return path
    }
}

/// Skull + BLUESECC wordmark that glitch together.
struct BrandGlitchLogo: View {
    var skull: CGFloat = 20
    var font: CGFloat = 13
    var vertical = false
    var amplitude: CGFloat = 3
    var gap: ClosedRange<Double> = 4...8
    var trigger = 0

    var body: some View {
        GlitchView(amplitude: amplitude, gap: gap, trigger: trigger, label: "BLUESECC") { tint in
            let layout = vertical ? AnyLayout(VStackLayout(spacing: skull * 0.18))
                                  : AnyLayout(HStackLayout(spacing: skull * 0.42))
            layout {
                SkullShape()
                    .fill(Self.fill(tint), style: FillStyle(eoFill: true))
                    .frame(width: skull, height: skull * 1.08)
                Text("BLUESECC")
                    .font(Theme.mono(font, .heavy))
                    .tracking(font * 0.14)
                    .foregroundStyle(tint ?? Theme.neon)
            }
        }
        .neonGlow(radius: max(4, skull * 0.22))
    }

    static func fill(_ tint: Color?) -> AnyShapeStyle {
        if let tint { return AnyShapeStyle(tint) }
        return AnyShapeStyle(LinearGradient(colors: [Theme.neonHi, Theme.neon, Theme.deepBlue],
                                            startPoint: .top, endPoint: .bottom))
    }
}

// MARK: - Small HUD pieces

/// CRT scanlines.
struct Scanlines: View {
    var spacing: CGFloat = 3
    var color: Color

    var body: some View {
        Canvas { ctx, size in
            var y: CGFloat = 0
            while y < size.height {
                ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(color))
                y += spacing
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// HUD brackets hugging the four rounded corners of a window.
struct CornerBrackets: Shape {
    var radius: CGFloat = 10
    var arm: CGFloat = 20

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: 0.75, dy: 0.75)
        var p = Path()
        let corners: [(CGPoint, CGFloat, CGFloat)] = [
            (CGPoint(x: r.minX, y: r.minY), 1, 1), (CGPoint(x: r.maxX, y: r.minY), -1, 1),
            (CGPoint(x: r.minX, y: r.maxY), 1, -1), (CGPoint(x: r.maxX, y: r.maxY), -1, -1),
        ]
        for (c, sx, sy) in corners {
            p.move(to: CGPoint(x: c.x, y: c.y + sy * arm))
            p.addLine(to: CGPoint(x: c.x, y: c.y + sy * radius))
            p.addQuadCurve(to: CGPoint(x: c.x + sx * radius, y: c.y), control: c)
            p.addLine(to: CGPoint(x: c.x + sx * arm, y: c.y))
        }
        return p
    }
}

/// Bottom-right resize grip.
struct ResizeGrip: View {
    var label = "Resize the Tor shell window"

    var body: some View {
        Canvas { ctx, size in
            for i in 0..<3 {
                let d = CGFloat(i) * 4 + 4
                var p = Path()
                p.move(to: CGPoint(x: size.width - d, y: size.height - 3))
                p.addLine(to: CGPoint(x: size.width - 3, y: size.height - d))
                ctx.stroke(p, with: .color(Theme.neon.opacity(0.75)), lineWidth: 1)
            }
        }
        .frame(width: 20, height: 20)
        .contentShape(Rectangle())
        .help("Drag to resize")
        .accessibilityLabel(label)
    }
}

extension View {
    /// macOS 15+ resize pointer; no-op on macOS 14.
    @ViewBuilder func resizePointer() -> some View {
        if #available(macOS 15.0, *) { pointerStyle(.frameResize(position: .bottomTrailing)) } else { self }
    }
}

// MARK: - Spawn effects

/// A few frames of thin cyan / magenta tear bars across the content; runs once per `trigger` change.
struct GlitchBars: View {
    var trigger = 0
    var delay: Double = 0

    private struct Bar {
        var y: CGFloat, h: CGFloat, x: CGFloat, w: CGFloat
        var color: Color, alpha: Double
    }

    @LocalState private var bars: [Bar] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { g in
            ForEach(Array(bars.enumerated()), id: \.offset) { _, b in
                Rectangle()
                    .fill(b.color.opacity(b.alpha))
                    .frame(width: g.size.width * b.w, height: b.h)
                    .offset(x: g.size.width * b.x, y: g.size.height * b.y)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: trigger) {
            guard !reduceMotion else { return }
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            for _ in 0..<Int.random(in: 5...7) {
                if Task.isCancelled { break }
                bars = (0..<Int.random(in: 3...6)).map { _ in
                    let w = CGFloat.random(in: 0.18...0.9)
                    return Bar(y: .random(in: 0.04...0.96), h: .random(in: 1...5),
                               x: .random(in: 0...(1 - w)), w: w,
                               color: [GlitchView<EmptyView>.cyan, GlitchView<EmptyView>.magenta, Theme.neonHi].randomElement()!,
                               alpha: .random(in: 0.12...0.32))
                }
                try? await Task.sleep(for: .milliseconds(Int.random(in: 40...70)))
            }
            bars = []
        }
    }
}

/// CRT power-on / power-off for a floating window: a bright line sweeps out sideways, then the
/// window opens vertically (reverse on close). `frame` is the window's frame in the container.
struct CRTPowerModifier: ViewModifier, Animatable {
    var progress: Double
    let frame: CGRect
    let container: CGSize

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    private static let split = 0.36           // share of the timeline spent on the horizontal sweep

    func body(content: Content) -> some View {
        let p = min(max(progress, 0), 1)
        let sweep = Self.smooth(min(p / Self.split, 1))
        let open = Self.smooth(max((p - Self.split) / (1 - Self.split), 0))
        let lineH: CGFloat = 2
        let minY = frame.height > 0 ? lineH / frame.height : 0.01
        let anchor = UnitPoint(x: container.width > 0 ? frame.midX / container.width : 0.5,
                               y: container.height > 0 ? frame.midY / container.height : 0.5)
        content
            .scaleEffect(x: p >= 1 ? 1 : max(0.002, sweep),
                         y: p >= 1 ? 1 : max(minY, open),
                         anchor: anchor)
            .opacity(p >= 1 ? 1 : min(1, p * 10))
            .overlay(alignment: .topLeading) {
                if p < 1 {
                    let w = max(2, frame.width * sweep)
                    Capsule()
                        .fill(Theme.neonHi)
                        .frame(width: w, height: lineH)
                        .shadow(color: Theme.neon, radius: 10)
                        .shadow(color: Theme.neon.opacity(0.6), radius: 3)
                        .offset(x: frame.midX - w / 2, y: frame.midY - lineH / 2)
                        .opacity((1 - open) * min(1, p * 10))
                        .allowsHitTesting(false)
                }
            }
    }

    private static func smooth(_ t: Double) -> Double { t * t * (3 - 2 * t) }
}

extension AnyTransition {
    static func crtPower(frame: CGRect, in container: CGSize) -> AnyTransition {
        .modifier(active: CRTPowerModifier(progress: 0, frame: frame, container: container),
                  identity: CRTPowerModifier(progress: 1, frame: frame, container: container))
    }
}
