import SwiftUI

struct IntroView: View {
    let onSkip: () -> Void
    @LocalState private var shownLines = 0
    @LocalState private var typed = ""
    @LocalState private var logoVisible = false
    @LocalState private var glitchKick = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let skull: [String] = #"""
                     uuuuuuu
                 uu$$$$$$$$$$$uu
              uu$$$$$$$$$$$$$$$$$uu
             u$$$$$$$$$$$$$$$$$$$$$u
            u$$$$$$$$$$$$$$$$$$$$$$$u
           u$$$$$$$$$$$$$$$$$$$$$$$$$u
           u$$$$$$$$$$$$$$$$$$$$$$$$$u
           u$$$$$$"   "$$$"   "$$$$$$u
           "$$$$"      u$u       $$$$"
            $$$u       u$u       u$$$
            $$$u      u$$$u      u$$$
             "$$$$uu$$$   $$$uu$$$$"
              "$$$$$$$"   "$$$$$$$"
                u$$$$$$$u$$$$$$$u
                 u$"$"$"$"$"$"$u
      uuu        $$u$ $ $ $ $u$$       uuu
     u$$$$        $$$$$u$u$u$$$       u$$$$
      $$$$$uu      "$$$$$$$$$"     uu$$$$$$
    u$$$$$$$$$$$uu    """""    uuuu$$$$$$$$$$
    $$$$"""$$$$$$$$$$uuu   uu$$$$$$$$$"""$$$"
     """      ""$$$$$$$$$$$uu ""$"""
               uuuu ""$$$$$$$$$$uuu
      u$$$uuu$$$$$$$$$uu ""$$$$$$$$$$$uuu$$$
      $$$$$$$$$$""""           ""$$$$$$$$$$$"
       "$$$$$"                      ""$$$$""
         $$$"                         $$$$"
    """#.components(separatedBy: "\n")

    private static let logo: String = [
        "██████╗ ██╗     ██╗   ██╗███████╗███████╗███████╗ ██████╗ ██████╗",
        "██╔══██╗██║     ██║   ██║██╔════╝██╔════╝██╔════╝██╔════╝██╔════╝",
        "██████╔╝██║     ██║   ██║█████╗  ███████╗█████╗  ██║     ██║     ",
        "██╔══██╗██║     ██║   ██║██╔══╝  ╚════██║██╔══╝  ██║     ██║     ",
        "██████╔╝███████╗╚██████╔╝███████╗███████║███████╗╚██████╗╚██████╗",
        "╚═════╝ ╚══════╝ ╚═════╝ ╚══════╝╚══════╝╚══════╝ ╚═════╝ ╚═════╝",
    ].joined(separator: "\n")

    private static let tagline = "[ TOR EXIT TRACKER ]  >> stay hidden, stay free <<"

    var body: some View {
        ZStack {
            RadialGradient(colors: [Theme.glass, Theme.bg], center: .center, startRadius: 40, endRadius: 900)
                .ignoresSafeArea()
            CyberGrid()
            CyberTint()
            VStack(spacing: 18) {
                // skull + wordmark glitch as one: RGB split, slipping bands, tear lines
                GlitchView(amplitude: 9, gap: 0.8...1.6, burstOnAppear: false, trigger: glitchKick,
                           label: "BLUESECC") { tint in
                    VStack(spacing: 18) {
                        skull(tint)
                        wordmark(tint)
                    }
                }
                .neonGlow(radius: 9)

                Text(typed + (typed.count < Self.tagline.count ? "█" : ""))
                    .font(Theme.mono(15, .medium))
                    .foregroundStyle(Theme.neon)
                    .frame(height: 18)

                Text("click anywhere to skip")
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.muted)
            }
            Scanlines(spacing: 3, color: .black.opacity(0.16))     // CRT
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSkip)
        .task { await animate() }
    }

    // every line is laid out up front (opacity only) so nothing shifts while it draws
    private func skull(_ tint: Color?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(Self.skull.enumerated()), id: \.offset) { i, line in
                Text(line.isEmpty ? " " : line)
                    .opacity(i < shownLines ? 1 : 0)
            }
        }
        .font(Theme.mono(12))
        .foregroundStyle(tint ?? Theme.neon.opacity(0.85))
        .fixedSize()
    }

    private func wordmark(_ tint: Color?) -> some View {
        Text(Self.logo)
            .font(Theme.mono(14, .bold))
            .foregroundStyle(tint ?? Theme.neonHi)
            .fixedSize()
            .opacity(logoVisible ? 1 : 0)
            .scaleEffect(logoVisible ? 1 : 0.96)
    }

    private func animate() async {
        if reduceMotion {
            shownLines = Self.skull.count
            logoVisible = true
            typed = Self.tagline
            return
        }
        for i in 1...Self.skull.count {
            shownLines = i
            try? await Task.sleep(for: .milliseconds(35))
        }
        glitchKick += 1                       // first burst the moment the skull is complete
        withAnimation(.easeOut(duration: 0.35)) { logoVisible = true }
        try? await Task.sleep(for: .milliseconds(250))
        for ch in Self.tagline {
            typed.append(ch)
            try? await Task.sleep(for: .milliseconds(18))
        }
    }
}

/// Faint cyan grid behind the intro.
struct CyberGrid: View {
    var spacing: CGFloat = 36

    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width { path.move(to: .init(x: x, y: 0)); path.addLine(to: .init(x: x, y: size.height)); x += spacing }
            var y: CGFloat = 0
            while y <= size.height { path.move(to: .init(x: 0, y: y)); path.addLine(to: .init(x: size.width, y: y)); y += spacing }
            ctx.stroke(path, with: .color(Theme.neon.opacity(0.07)), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }
}
