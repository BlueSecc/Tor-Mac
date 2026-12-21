import SwiftUI
import MapKit
import AppKit

// MARK: - Root

struct ContentView: View {
    @Bindable var model: TorMapModel
    @LocalState private var showIntro = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MapPanel(model: model)
            .background(Theme.bg)
            .overlay {
                if showIntro {
                    IntroView { dismissIntro() }
                        .transition(.opacity)
                }
            }
            .task {
                model.start()
                try? await Task.sleep(for: .seconds(reduceMotion ? 1.5 : 3.8))
                dismissIntro()
            }
    }

    private func dismissIntro() {
        withAnimation(.easeOut(duration: 0.5)) { showIntro = false }
    }
}

// MARK: - Full-window map with floating HUD widgets
// top-left: brand · top-right: LIVE + Tor log · bottom-left: exit node (no panel) · bottom-right: controls
// ⌘T: the Tor shell spawns as a floating navy window (CRT power-on) and the two bottom widgets step aside

struct MapPanel: View {
    @Bindable var model: TorMapModel
    @Namespace private var mapScope

    var body: some View {
        Map(position: $model.camera,
            bounds: MapCameraBounds(maximumDistance: 60_000_000),
            scope: mapScope) {
            // trail of previous exits
            if model.history.count > 1 {
                MapPolyline(coordinates: model.history.reversed().map(\.geo.coordinate), contourStyle: .geodesic)
                    .stroke(Theme.neon.opacity(0.55),
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 5]))
            }
            ForEach(Array(model.history.dropFirst())) { hop in
                Annotation("", coordinate: hop.geo.coordinate) {
                    Circle().fill(Theme.neon.opacity(0.6))
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(Theme.bg.opacity(0.7), lineWidth: 1))
                }
            }

            // real location → exit link
            if model.showReal, let r = model.real {
                if let cur = model.current {
                    MapPolyline(coordinates: [r.coordinate, cur.coordinate], contourStyle: .geodesic)
                        .stroke(Theme.you.opacity(0.75),
                                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 6]))
                }
                Annotation("YOU", coordinate: r.coordinate) {
                    Image(systemName: "person.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(Theme.you)
                        .background(Circle().fill(Theme.bg))
                        .neonGlow(Theme.you, radius: 6)
                }
            }

            // current exit
            if let cur = model.current {
                Annotation(cur.ip, coordinate: cur.coordinate) {
                    PulseMarker()
                }
            }
        }
        .mapStyle(model.satellite
                  ? .hybrid(elevation: .realistic, pointsOfInterest: .excludingAll)
                  : .standard(elevation: .realistic, emphasis: .muted, pointsOfInterest: .excludingAll))
        .mapControls { }   // compass + 3D live in the controls card (shared map scope)
        .onMapCameraChange(frequency: .onEnd) { context in
            model.cameraSettled(context.camera)
        }
        .overlay { CyberTint().allowsHitTesting(false) }
        .overlay {
            if !model.hudHidden { CornerScrims().allowsHitTesting(false).transition(.opacity) }
        }
        .overlay(alignment: .topLeading) {
            if !model.hudHidden {
                BrandHUD(model: model)
                    .padding(.leading, 22)
                    .padding(.top, 40)          // clear of the traffic lights
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .topTrailing) {
            VStack(alignment: .trailing, spacing: 10) {
                LiveBadge(model: model)
                if !model.hudHidden {
                    TerminalCard(model: model)
                        .frame(width: 420)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.top, 16)
            .padding(.trailing, 22)
        }
        .overlay(alignment: .bottomLeading) {
            if !model.hudHidden && !model.shellOpen {
                ExitNodeHUD(model: model)
                    .padding(.leading, 22)
                    .padding(.bottom, 44)       // keep Apple's "Maps · Legal" attribution visible
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !model.hudHidden && !model.shellOpen {
                ControlsCard(model: model, mapScope: mapScope)
                    .frame(width: 340)
                    .padding(.trailing, 22)
                    .padding(.bottom, 24)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
        }
        .overlay { TorShellLayer(model: model) }
        .mapScope(mapScope)
    }
}

// MARK: - Top-left: brand (no panel)

struct BrandHUD: View {
    @Bindable var model: TorMapModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("BLUESECC")
                    .font(Theme.mono(26, .heavy))
                    .foregroundStyle(Theme.neon)
                    .neonGlow(radius: 10)
                Text("TOR EXIT NODE TRACKER")
                    .font(Theme.mono(10, .semibold))
                    .tracking(2.5)
                    .foregroundStyle(Theme.text.opacity(0.85))
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 18) {
                StatusPill(on: model.torOnline, onText: "TOR ONLINE", offText: "TOR OFFLINE")
                StatusPill(on: model.autoRotate,
                           onText: "AUTO \(Int(model.interval))s", offText: "MANUAL", neutralOff: true)
            }
        }
        .hudShadow()
    }
}

// MARK: - Top-right: LIVE badge + terminal

struct LiveBadge: View {
    @Bindable var model: TorMapModel

    var body: some View {
        HStack(spacing: 8) {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                HStack(spacing: 6) {
                    Circle().fill(model.torOnline ? Theme.danger : Theme.muted)
                        .frame(width: 8, height: 8)
                        .opacity(Int(ctx.date.timeIntervalSince1970) % 2 == 0 ? 1 : 0.35)
                    Text(model.torOnline ? "LIVE" : "OFFLINE")
                    Text(ctx.date, format: .dateTime.hour().minute().second())
                        .foregroundStyle(Theme.muted)
                }
            }
            Rectangle().fill(Theme.muted.opacity(0.5)).frame(width: 1, height: 14)
            Button {
                withAnimation(.snappy(duration: 0.3)) { model.hudHidden.toggle() }
            } label: {
                Image(systemName: model.hudHidden ? "eye" : "eye.slash")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.neon)
            .help(model.hudHidden ? "Show HUD (⌘B)" : "Hide HUD (⌘B)")
            .accessibilityLabel(model.hudHidden ? "Show HUD" : "Hide HUD")
        }
        .font(Theme.mono(11, .bold))
        .foregroundStyle(Theme.text)
        .padding(.vertical, 4)
        .hudShadow()
    }
}

struct TerminalCard: View {
    @Bindable var model: TorMapModel

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SectionLabel(text: "Tor log")
                    Spacer()
                    Text("\(model.logs.count) events")
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.muted)
                }
                TerminalLog(logs: model.logs, lines: 10)
            }
            HUDRail()
        }
        .fixedSize(horizontal: false, vertical: true)
        .hudShadow()
    }
}

// MARK: - Bottom-left: current exit node (no panel)

struct ExitNodeHUD: View {
    @Bindable var model: TorMapModel

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            HUDRail()

            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(text: "Current exit node")
                if let ip = model.currentIP {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(ip)
                            .font(Theme.mono(32, .bold))
                            .foregroundStyle(Theme.neonHi)
                            .neonGlow(radius: 8)
                            .textSelection(.enabled)
                            .lineLimit(1).minimumScaleFactor(0.6)
                        CopyButton(value: ip)
                    }
                    if let g = model.current {
                        Text("\(g.flag)  \(g.place)")
                            .font(Theme.mono(14, .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .help(g.place)
                        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 5) {
                            GridRow {
                                InfoRow(icon: "location.north.line", label: "GPS", value: g.coordText, size: 12)
                                InfoRow(icon: "number", label: "ASN", value: g.asn.isEmpty ? "—" : g.asn, size: 12)
                            }
                            GridRow {
                                InfoRow(icon: "server.rack", label: "ISP", value: g.isp.isEmpty ? "—" : g.isp, size: 12)
                                    .gridCellColumns(2)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            if model.locating {
                                ProgressView().controlSize(.small).tint(Theme.neon)
                            } else {
                                Image(systemName: "questionmark.circle")
                                    .foregroundStyle(Theme.amber)
                                    .accessibilityHidden(true)
                            }
                            Text(model.locating ? "Locating exit node…" : "Location unavailable for this exit")
                        }
                        .font(Theme.mono(12))
                        .foregroundStyle(Theme.text.opacity(0.85))
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        HStack(spacing: 14) {
                            if let c = model.lastCheck {
                                Text("checked \(max(0, Int(ctx.date.timeIntervalSince(c))))s ago")
                            }
                            if model.autoRotate, model.torOnline {
                                let left = max(0, Int(model.interval - ctx.date.timeIntervalSince(model.lastRotate)))
                                Text(model.rotating ? "rotating…" : "next in \(left)s")
                            }
                        }
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.text.opacity(0.75))
                    }
                    trail
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(Theme.neon)
                        Text(model.torOnline ? "Acquiring exit node…" : "Waiting for Tor…")
                    }
                    .font(Theme.mono(12))
                    .foregroundStyle(Theme.text.opacity(0.85))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 470, alignment: .leading)
        .hudShadow()
    }

    /// Previous exits (most recent first), click to fly there.
    @ViewBuilder private var trail: some View {
        let previous = Array(model.history.filter { $0.geo.ip != model.currentIP }.prefix(4))
        if !previous.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                SectionLabel(text: "Trail (\(model.history.count))")
                    .padding(.top, 6)
                ForEach(previous) { hop in
                    HistoryRow(hop: hop, isCurrent: false) { model.focus(hop.geo) }
                }
            }
            .frame(width: 330, alignment: .leading)
        }
    }
}

// MARK: - Bottom-right: controls card

struct ControlsCard: View {
    @Bindable var model: TorMapModel
    let mapScope: Namespace.ID

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            controls
            HUDRail()
        }
        .fixedSize(horizontal: false, vertical: true)
        .hudShadow()
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Controls")

            if model.torOnline {
                Button {
                    model.requestRotate()
                } label: {
                    Label("ROTATE IDENTITY  ⌘R", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(NeonButtonStyle(prominent: false))
                .disabled(model.rotating)
                .accessibilityLabel("Rotate Tor identity now")
            } else {
                Button {
                    model.startTor()
                } label: {
                    Label(model.startingTor ? "STARTING…" : "START TOR SERVICE", systemImage: "power")
                }
                .buttonStyle(NeonButtonStyle(prominent: false))
                .disabled(model.startingTor)
            }

            Button {
                model.toggleShell()
            } label: {
                Label("TOR SHELL  ⌘T", systemImage: "terminal")
            }
            .buttonStyle(NeonButtonStyle(prominent: false))
            .help("Terminal whose commands all go through Tor")
            .accessibilityLabel("Open the Tor shell terminal")

            HStack(spacing: 8) {
                Text("Interval").foregroundStyle(Theme.muted).frame(width: 60, alignment: .leading)
                Slider(value: $model.interval, in: 10...120, step: 5)
                    .controlSize(.small)
                    .tint(Theme.neon)
                    .disabled(!model.autoRotate)
                    .accessibilityLabel("Rotation interval in seconds")
                    .help("Tor allows a new identity about once every 10 seconds")
                Text("\(Int(model.interval))s")
                    .foregroundStyle(Theme.neonHi)
                    .frame(width: 44, alignment: .trailing)
            }

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                GridRow {
                    SettingToggle(title: "Auto-rotate", isOn: $model.autoRotate)
                    SettingToggle(title: "Follow exit", isOn: $model.followExit)
                }
                GridRow {
                    SettingToggle(title: "Satellite", isOn: $model.satellite)
                    SettingToggle(title: "Real IP", isOn: $model.showReal)
                }
            }

            HStack(spacing: 8) {
                SectionLabel(text: "View")
                Spacer()
                MapPitchToggle(scope: mapScope)
                MapCompass(scope: mapScope)
            }
            .padding(.top, 6)

            // altitude: magnifier buttons step, slider is log-scaled (500 km … whole globe)
            HStack(spacing: 6) {
                Text("ALT").foregroundStyle(Theme.muted).frame(width: 34, alignment: .leading)
                IconButton(systemName: "plus.magnifyingglass", label: "Zoom in") {
                    model.setAltitude(model.followDistance / 1.6, animated: true)
                }
                Slider(value: altitudeBinding, in: 0...1)
                    .controlSize(.small)
                    .tint(Theme.neon)
                    .accessibilityLabel("Map altitude")
                    .accessibilityValue(altitudeText)
                IconButton(systemName: "minus.magnifyingglass", label: "Zoom out") {
                    model.setAltitude(model.followDistance * 1.6, animated: true)
                }
                Text(altitudeText)
                    .foregroundStyle(Theme.neonHi)
                    .frame(width: 74, alignment: .trailing)
            }
            .help("Map altitude: how far out the map stays while following the exit")

            if model.showReal { realRow }
        }
        .font(Theme.mono(12))
        .foregroundStyle(Theme.text)
    }

    private var realRow: some View {
        HStack(spacing: 8) {
            Circle().fill(Theme.you).frame(width: 7, height: 7).neonGlow(Theme.you, radius: 4)
            Text("YOU").font(Theme.mono(10, .bold)).foregroundStyle(Theme.you)
            Group {
                if let r = model.real {
                    Text(model.revealReal ? "\(r.ip) · \(r.flag) \(r.shortPlace)" : "•••.•••.•••.•••")
                        .textSelection(.enabled)
                } else {
                    Text("resolving…").foregroundStyle(Theme.muted)
                }
            }
            .font(Theme.mono(11))
            .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                model.revealReal.toggle()
            } label: {
                Image(systemName: model.revealReal ? "eye.slash" : "eye")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.you)
            .help(model.revealReal ? "Hide real IP" : "Reveal real IP")
            .accessibilityLabel(model.revealReal ? "Hide real IP" : "Reveal real IP")
        }
    }

    /// Log scale so the slider feels even from city level to the whole globe.
    private var altitudeBinding: Binding<Double> {
        let lo = TorMapModel.minDistance, hi = TorMapModel.maxDistance
        return Binding(
            get: { log(model.followDistance / lo) / log(hi / lo) },
            set: { t in model.setAltitude(lo * pow(hi / lo, t)) }
        )
    }

    private var altitudeText: String {
        "\(Int((model.followDistance / 1000).rounded()).formatted()) km"
    }
}

// MARK: - Tor shell: floating hacker window (⌘T)

enum TorShellGeometry {
    static let space = "torShellSpace"
    static let minSize = CGSize(width: 520, height: 250)
    static let margin: CGFloat = 12

    /// Bottom-centre and below the middle of the screen, so the followed exit marker stays visible.
    static func defaultFrame(in size: CGSize) -> CGRect {
        let w = min(size.width - 48, max(680, size.width * 0.64))
        let h = min(max(300, size.height * 0.42), 580)
        return CGRect(x: (size.width - w) / 2, y: size.height - h - 40, width: w, height: h)
    }

    static func maximized(in size: CGSize) -> CGRect {
        CGRect(x: 20, y: 36, width: size.width - 40, height: size.height - 36 - 32)
    }

    static func clamp(_ r: CGRect, in size: CGSize) -> CGRect {
        guard size.width > 2 * margin + 80, size.height > 2 * margin + 80 else { return CGRect(origin: .zero, size: size) }
        let w = min(max(r.width, minSize.width), size.width - 2 * margin)
        let h = min(max(r.height, minSize.height), size.height - 2 * margin)
        let x = min(max(r.minX, margin), size.width - w - margin)
        let y = min(max(r.minY, margin), size.height - h - margin)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func resolve(_ r: CGRect?, in size: CGSize) -> CGRect {
        clamp(r ?? defaultFrame(in: size), in: size)
    }
}

/// Full-window layer that hosts the floating shell window and plays its CRT power-on / off.
struct TorShellLayer: View {
    @Bindable var model: TorMapModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let frame = TorShellGeometry.resolve(model.shellFrame, in: size)
            ZStack {
                if model.shellOpen {
                    TorShellWindow(model: model, frame: frame, container: size)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                        .transition(reduceMotion ? .opacity : .crtPower(frame: frame, in: size))
                }
            }
            .frame(width: size.width, height: size.height)
            .coordinateSpace(.named(TorShellGeometry.space))
        }
        .allowsHitTesting(model.shellOpen)
    }
}

struct TorShellWindow: View {
    @Bindable var model: TorMapModel
    let frame: CGRect
    let container: CGSize

    @LocalState private var moveStart: CGRect?
    @LocalState private var resizeStart: CGRect?

    private static let radius: CGFloat = 10
    private static let navyTop = Color(hex: 0x0B1733)
    private static let navyBottom = Color(hex: 0x030A1C)
    private static let barFill = Color(hex: 0x0D1A3A)

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            TorTerminal(focusToken: model.shellFocusToken, inset: CGSize(width: 12, height: 8))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .background { chrome }
        .overlay { frameLines }
        .overlay { GlitchBars(delay: 0.34) }
        .contentShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
    }

    // MARK: chrome

    private var chrome: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        return ZStack {
            shape.fill(LinearGradient(colors: [Self.navyTop, Self.navyBottom], startPoint: .top, endPoint: .bottom))
            Scanlines(spacing: 3, color: Theme.neon.opacity(0.028))
                .clipShape(shape)
            SkullShape()                                   // faint watermark behind the text
                .fill(Theme.neon.opacity(0.045), style: FillStyle(eoFill: true))
                .frame(width: 150, height: 162)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 26)
                .padding(.bottom, 36)
                .clipShape(shape)
                .accessibilityHidden(true)
        }
        .shadow(color: .black.opacity(0.65), radius: 28, y: 14)
        .shadow(color: Theme.neon.opacity(0.16), radius: 18)
    }

    private var frameLines: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        return ZStack {
            shape.strokeBorder(LinearGradient(colors: [Theme.neon.opacity(0.55), Theme.deepBlue.opacity(0.45)],
                                              startPoint: .top, endPoint: .bottom),
                               lineWidth: 1)
            CornerBrackets(radius: Self.radius, arm: 22)
                .stroke(Theme.neon, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .neonGlow(radius: 5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: title bar (drag to move · double-click to maximize)

    private var titleBar: some View {
        HStack(spacing: 14) {
            BrandGlitchLogo(skull: 17, font: 12.5, amplitude: 3, gap: 5...10)
            Text("//").foregroundStyle(Theme.neon.opacity(0.5))
            Text("TOR SHELL")
                .foregroundStyle(Theme.text)
                .tracking(1.6)
            StatusPill(on: model.torOnline, onText: "ALL TRAFFIC → TOR", offText: "TOR OFFLINE · NETWORK BLOCKED")
            Spacer(minLength: 8)
            if let ip = model.currentIP {
                HStack(spacing: 6) {
                    Text("EXIT").foregroundStyle(Theme.muted)
                    Text(ip).foregroundStyle(Theme.neonHi).textSelection(.enabled)
                    if let g = model.current {
                        Text("\(g.flag) \(g.countryCode)").foregroundStyle(Theme.text)
                    }
                }
                .lineLimit(1)
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: 2) {
                IconButton(systemName: "arrow.triangle.2.circlepath", label: "New Tor identity (⌘R)") {
                    model.requestRotate()
                }
                .disabled(!model.torOnline || model.rotating)
                .opacity(model.torOnline && !model.rotating ? 1 : 0.4)
                IconButton(systemName: isMaximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           label: isMaximized ? "Restore window size" : "Maximize window") { toggleMaximize() }
                IconButton(systemName: "xmark", label: "Hide Tor shell (⌘T)") { model.toggleShell() }
            }
        }
        .font(Theme.mono(11, .bold))
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 38)
        .background {
            ZStack(alignment: .bottom) {
                UnevenRoundedRectangle(topLeadingRadius: Self.radius, topTrailingRadius: Self.radius, style: .continuous)
                    .fill(Self.barFill.opacity(0.92))
                Rectangle().fill(Theme.neon.opacity(0.28)).frame(height: 1)
            }
        }
        .contentShape(Rectangle())
        .gesture(moveGesture)
        .onTapGesture(count: 2) { toggleMaximize() }
    }

    // MARK: footer (route summary + resize grip)

    private var footer: some View {
        HStack(spacing: 16) {
            footItem("SOCKS5", "127.0.0.1:9050")
            footItem("DNS", "127.0.0.1:9053")
            footItem("SANDBOX", "direct → blocked")
            Spacer(minLength: 8)
            Text("zsh · proxychains-ng").foregroundStyle(Theme.muted)
            ResizeGrip()
                .gesture(resizeGesture)
                .resizePointer()
        }
        .font(Theme.mono(10.5, .medium))
        .lineLimit(1)
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(height: 26)
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                UnevenRoundedRectangle(bottomLeadingRadius: Self.radius, bottomTrailingRadius: Self.radius, style: .continuous)
                    .fill(Self.barFill.opacity(0.7))
                Rectangle().fill(Theme.neon.opacity(0.16)).frame(height: 1)
            }
        }
    }

    private func footItem(_ key: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text("▸").foregroundStyle(Theme.neon)
            Text(key).foregroundStyle(Theme.muted)
            Text(value).foregroundStyle(Theme.text.opacity(0.9))
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: move / resize / maximize

    private var isMaximized: Bool { model.shellRestoreFrame != nil }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(TorShellGeometry.space))
            .onChanged { v in
                let start = moveStart ?? frame
                if moveStart == nil { moveStart = frame }
                model.shellFrame = TorShellGeometry.clamp(
                    start.offsetBy(dx: v.translation.width, dy: v.translation.height), in: container)
            }
            .onEnded { _ in moveStart = nil }
    }

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(TorShellGeometry.space))
            .onChanged { v in
                let start = resizeStart ?? frame
                if resizeStart == nil { resizeStart = frame }
                let m = TorShellGeometry.margin, minS = TorShellGeometry.minSize
                var r = start
                r.size.width = min(max(start.width + v.translation.width, minS.width), container.width - start.minX - m)
                r.size.height = min(max(start.height + v.translation.height, minS.height), container.height - start.minY - m)
                model.shellFrame = r
                model.shellRestoreFrame = nil
            }
            .onEnded { _ in resizeStart = nil }
    }

    private func toggleMaximize() {
        withAnimation(.snappy(duration: 0.28)) {
            if let restore = model.shellRestoreFrame {
                model.shellFrame = restore
                model.shellRestoreFrame = nil
            } else {
                model.shellRestoreFrame = frame
                model.shellFrame = TorShellGeometry.maximized(in: container)
            }
        }
        model.shellFocusToken += 1
    }
}

// MARK: - Small components

/// Thin glowing cyan rail that anchors panel-less HUD text instead of a box.
struct HUDRail: View {
    var body: some View {
        Capsule()
            .fill(LinearGradient(colors: [Theme.neon, Theme.neon.opacity(0.08)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: 2)
            .neonGlow(radius: 4)
            .accessibilityHidden(true)
    }
}

struct IconButton: View {
    let systemName: String
    let label: String
    let action: () -> Void
    @LocalState private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 26, height: 26)
                .background(Circle().fill(hover ? Theme.neon.opacity(0.18) : .clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.neon)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct StatusPill: View {
    let on: Bool
    let onText: String
    let offText: String
    var neutralOff = false

    var body: some View {
        let color = on ? Theme.neon : (neutralOff ? Theme.muted : Theme.danger)
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7).neonGlow(color, radius: 4)
            Text(on ? onText : offText)
        }
        .font(Theme.mono(11, .bold))
        .foregroundStyle(color)
    }
}

struct InfoRow: View {
    let icon: String
    let label: String
    let value: String
    var size: CGFloat = 11

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .frame(width: 14)
                .foregroundStyle(Theme.neon)
                .accessibilityHidden(true)
            Text(label)
                .foregroundStyle(Theme.muted)
                .frame(width: 32, alignment: .leading)
            Text(value)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .help(value)
        }
        .font(Theme.mono(size))
        .accessibilityElement(children: .combine)
    }
}

struct CopyButton: View {
    let value: String
    @LocalState private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.neon)
        .help("Copy IP")
        .accessibilityLabel(copied ? "Copied" : "Copy IP address")
    }
}

struct HistoryRow: View {
    let hop: HopRecord
    let isCurrent: Bool
    let action: () -> Void
    @LocalState private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(hop.time, format: .dateTime.hour().minute().second())
                    .foregroundStyle(Theme.muted)
                Text(hop.geo.ip)
                    .foregroundStyle(isCurrent ? Theme.neonHi : Theme.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(hop.geo.flag) \(hop.geo.countryCode)")
                    .foregroundStyle(Theme.muted)
            }
            .font(Theme.mono(11, isCurrent ? .bold : .regular))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(hover ? Theme.neon.opacity(0.16) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
        .help("Fly to \(hop.geo.place)")
        .accessibilityLabel("Exit \(hop.geo.ip), \(hop.geo.place)")
    }
}

struct TerminalLog: View {
    let logs: [LogLine]
    var lines = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(logs.suffix(lines)) { l in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(l.time, format: .dateTime.hour().minute().second())
                        .foregroundStyle(Theme.muted.opacity(0.85))
                    Text(prefix(l.kind) + l.text)
                        .foregroundStyle(color(l.kind))
                        .lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .font(Theme.mono(11))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityLabel("Activity log")
    }

    private func prefix(_ k: LogLine.Kind) -> String {
        switch k { case .ok: "[+] "; case .info: "[*] "; case .warn: "[!] "; case .error: "[x] " }
    }

    private func color(_ k: LogLine.Kind) -> Color {
        switch k { case .ok: Theme.neonHi; case .info: Theme.neon; case .warn: Theme.amber; case .error: Theme.danger }
    }
}

struct PulseMarker: View {
    @LocalState private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .stroke(Theme.neon, lineWidth: 2)
                .frame(width: 46, height: 46)
                .scaleEffect(pulse ? 1.4 : 0.4)
                .opacity(pulse ? 0 : 0.9)
            Circle()
                .fill(Theme.neon.opacity(0.25))
                .frame(width: 22, height: 22)
            Circle()
                .fill(Theme.neonHi)
                .frame(width: 10, height: 10)
                .overlay(Circle().stroke(Theme.bg, lineWidth: 1.5))
                .neonGlow(radius: 8)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { pulse = true }
        }
        .accessibilityLabel("Current Tor exit node")
    }
}

/// Blue tint + scanlines + navy vignette laid over the map (and the intro).
struct CyberTint: View {
    var body: some View {
        ZStack {
            Theme.deepBlue.opacity(0.08)
            Canvas { ctx, size in
                var y: CGFloat = 0
                while y < size.height {
                    ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                             with: .color(Theme.bg.opacity(0.10)))
                    y += 3
                }
            }
            RadialGradient(colors: [.clear, Theme.bg.opacity(0.55)],
                           center: .center, startRadius: 320, endRadius: 1000)
        }
    }
}

/// Soft dark falloff in every corner behind the panel-less HUD text: no box edges,
/// yet text keeps ≥4.5:1 contrast together with `hudShadow()`.
struct CornerScrims: View {
    var body: some View {
        ZStack {
            scrim(.bottomLeading, strength: 0.80, radius: 680)
            scrim(.topLeading, strength: 0.60, radius: 420)
            scrim(.topTrailing, strength: 0.80, radius: 680)
            scrim(.bottomTrailing, strength: 0.85, radius: 740)
        }
    }

    private func scrim(_ corner: UnitPoint, strength: Double, radius: CGFloat) -> some View {
        RadialGradient(gradient: Gradient(stops: [
                           .init(color: Theme.bg.opacity(strength), location: 0),
                           .init(color: Theme.bg.opacity(strength * 0.7), location: 0.45),
                           .init(color: .clear, location: 1)]),
                       center: corner, startRadius: 0, endRadius: radius)
    }
}
