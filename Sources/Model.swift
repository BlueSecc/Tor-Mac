import SwiftUI
import MapKit
import Observation

struct LogLine: Identifiable {
    enum Kind { case info, ok, warn, error }
    let id = UUID()
    let time: Date
    let text: String
    let kind: Kind
}

@MainActor
@Observable
final class TorMapModel {
    // state
    var torOnline = false
    var currentIP: String?             // shown immediately
    var current: GeoInfo?              // location of currentIP (nil while locating / unknown)
    var locating = false
    var real: GeoInfo?
    var history: [HopRecord] = []
    var logs: [LogLine] = []
    var lastCheck: Date?
    var lastRotate: Date = .distantPast
    var rotating = false
    var startingTor = false

    // settings
    var autoRotate = true
    var interval: Double = 10          // Tor rate-limits NEWNYM to ~10 s
    var followExit = true
    var satellite = false
    var showReal = false { didSet { if showReal && real == nil { Task { await loadReal() } } } }
    var revealReal = false
    var hudHidden = false

    // Tor shell console (⌘T): a real zsh whose traffic is forced through Tor
    var shellOpen = false
    var shellFocusToken = 0
    var shellFrame: CGRect?              // floating Tor shell window; nil = default placement
    var shellRestoreFrame: CGRect?       // set while maximized

    // Map altitude: follow mode keeps this distance (ALT slider, or pinch/scroll on the map).
    nonisolated static let minDistance: Double = 500_000          // 500 km
    nonisolated static let maxDistance: Double = 40_000_000       // 40,000 km — whole globe
    nonisolated static let defaultDistance: Double = 12_000_000   // 12,000 km
    var followDistance: Double = TorMapModel.defaultDistance
    // last camera the *user* chose with a gesture (follow keeps its heading/pitch)
    @ObservationIgnored private var userCamera: MapCamera?
    // camera changes that settle before this moment are our own (follow / slider), not the user's
    @ObservationIgnored private var programmaticUntil = Date.distantPast

    var camera: MapCameraPosition = .camera(
        MapCamera(centerCoordinate: .init(latitude: 25, longitude: 10), distance: TorMapModel.defaultDistance)
    )

    private var loopTask: Task<Void, Never>?
    private var forceRotate = false
    private var geoCache: [String: GeoInfo] = [:]
    private var geoAttempts: [String: Int] = [:]
    private let maxGeoAttempts = 3

    func start() {
        guard loopTask == nil else { return }
        log("BLUESECC tracker online", .ok)
        loopTask = Task { await runLoop() }
    }

    func requestRotate() {
        forceRotate = true
        log("Manual identity rotation requested")
    }

    func toggleShell() {
        // linear: the CRT power-on/off transition eases each of its own phases;
        // closing is quicker than opening
        withAnimation(.linear(duration: shellOpen ? 0.3 : 0.52)) { shellOpen.toggle() }
        if shellOpen {
            CodeEditorStore.shared.front = .shell
            shellFocusToken += 1
            log("Tor shell opened — all commands are routed through Tor")
        }
    }

    func startTor() {
        guard !startingTor else { return }
        startingTor = true
        log("Starting tor service…")
        Task {
            let ok = await TorControl.startService()
            log(ok ? "brew services start tor: OK" : "Failed to start tor (is it installed?)", ok ? .ok : .error)
            try? await Task.sleep(for: .seconds(4))
            torOnline = await TorControl.isUp()
            startingTor = false
        }
    }

    func focus(_ geo: GeoInfo) {
        moveCamera(to: geo.coordinate, animated: true)
    }

    /// ALT slider moved: zoom around the exit (follow on) or around where the user left the map.
    func setAltitude(_ distance: Double, animated: Bool = false) {
        followDistance = min(max(distance, Self.minDistance), Self.maxDistance)
        let center = (followExit ? current?.coordinate : nil)
            ?? userCamera?.centerCoordinate
            ?? current?.coordinate
        guard let center else { return }
        moveCamera(to: center, animated: animated)
    }

    /// The map finished moving. Only user gestures update the remembered zoom: MapKit reports
    /// a slightly different distance after our own moves (safe-area offset on the globe), and
    /// feeding that back into the next follow would make the zoom drift.
    func cameraSettled(_ cam: MapCamera) {
        guard Date() >= programmaticUntil else { return }
        userCamera = cam
        let d = min(max(cam.distance, Self.minDistance), Self.maxDistance)
        if abs(d - followDistance) / followDistance > 0.02 { followDistance = d }
    }

    private func moveCamera(to center: CLLocationCoordinate2D, animated: Bool) {
        let cam = MapCamera(centerCoordinate: center, distance: followDistance,
                            heading: userCamera?.heading ?? 0, pitch: userCamera?.pitch ?? 0)
        programmaticUntil = Date().addingTimeInterval(animated ? 2.0 : 0.8)
        if animated {
            withAnimation(.easeInOut(duration: 1.2)) { camera = .camera(cam) }
        } else {
            camera = .camera(cam)
        }
    }

    // MARK: loop

    private func runLoop() async {
        while !Task.isCancelled {
            let wasOnline = torOnline
            torOnline = await TorControl.isUp()
            if torOnline != wasOnline {
                log(torOnline ? "Tor control port reachable (9051)" : "Tor is OFFLINE — start the service",
                    torOnline ? .ok : .error)
            }

            if torOnline {
                let due = autoRotate && Date().timeIntervalSince(lastRotate) >= interval
                if forceRotate || due {
                    forceRotate = false
                    await rotate()
                } else {
                    await checkIP()
                }
            }

            // sleep ~2 s, but wake early for a manual rotate
            for _ in 0..<8 {
                if forceRotate || Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func rotate() async {
        rotating = true
        defer { rotating = false }
        let ok = await TorControl.newIdentity()
        lastRotate = Date()
        log(ok ? "SIGNAL NEWNYM → new circuits" : "NEWNYM failed", ok ? .info : .error)
        await checkIP()
    }

    private func checkIP() async {
        guard let ip = await Net.currentIP(viaTor: true) else {
            log("No response through Tor (circuit building?)", .warn)
            return
        }
        lastCheck = Date()

        if ip != currentIP {
            currentIP = ip
            current = nil                       // old location no longer applies
            log("Exit changed → \(ip)")
        }
        guard current?.ip != ip else { return } // already located

        if let cached = geoCache[ip] {
            apply(cached)
            return
        }

        let attempt = geoAttempts[ip, default: 0] + 1
        guard attempt <= maxGeoAttempts else { return }   // gave up on this IP
        geoAttempts[ip] = attempt

        locating = true
        let geo = await Net.geo(ip, viaTor: true)
        locating = false

        if let geo { geoCache[ip] = geo }
        guard currentIP == ip else { return }   // exit rotated while we were looking up
        guard let geo else {
            log(attempt < maxGeoAttempts
                ? "Geo lookup failed for \(ip), retrying (\(attempt)/\(maxGeoAttempts))"
                : "Location unknown for \(ip) — all geo APIs refused",
                attempt < maxGeoAttempts ? .warn : .error)
            return
        }
        apply(geo)
    }

    private func apply(_ geo: GeoInfo) {
        current = geo
        history.insert(HopRecord(geo: geo, time: Date()), at: 0)
        if history.count > 50 { history.removeLast(history.count - 50) }
        log("\(geo.ip) → \(geo.shortPlace)", .ok)
        if followExit { focus(geo) }
    }

    private func loadReal() async {
        log("Resolving real IP (direct, not via Tor)…")
        guard let ip = await Net.currentIP(viaTor: false),
              let geo = await Net.geo(ip, viaTor: false) else {
            log("Could not resolve real location", .warn)
            return
        }
        real = geo
        log("Real location resolved", .ok)
    }

    private func log(_ text: String, _ kind: LogLine.Kind = .info) {
        logs.append(LogLine(time: Date(), text: text, kind: kind))
        if logs.count > 200 { logs.removeFirst(logs.count - 200) }
    }
}
