import Foundation
import CoreLocation
import Darwin

// MARK: - Models

struct GeoInfo: Equatable, Sendable {
    let ip: String
    let city: String
    let region: String
    let country: String
    let countryCode: String
    let lat: Double
    let lon: Double
    let isp: String
    let asn: String

    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }

    var place: String {
        [city, region, country].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var shortPlace: String {
        [city, countryCode].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var flag: String {
        countryCode.uppercased().unicodeScalars
            .compactMap { UnicodeScalar(127397 + $0.value) }
            .map { String($0) }.joined()
    }

    var coordText: String { String(format: "%.4f, %.4f", lat, lon) }
}

struct HopRecord: Identifiable, Sendable {
    let id = UUID()
    let geo: GeoInfo
    let time: Date
}

// MARK: - Process helper

enum Shell {
    /// Runs a process off the main thread. Cancelling the calling task terminates the process.
    static func run(_ path: String, _ args: [String]) async -> (Int32, Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try p.run() } catch {
                        cont.resume(returning: (-1, Data()))
                        return
                    }
                    let data = out.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    cont.resume(returning: (p.terminationStatus, data))
                }
            }
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
    }
}

// MARK: - Network (curl so DNS is resolved by Tor: --socks5-hostname)

enum Net {
    static let socks = "127.0.0.1:9050"

    static func get(_ url: String, viaTor: Bool, timeout: Int = 12) async -> Data? {
        var args = ["-s", "-f", "--max-time", String(timeout), "-A", "Mozilla/5.0"]
        if viaTor { args += ["--socks5-hostname", socks] }
        args.append(url)
        let (code, data) = await Shell.run("/usr/bin/curl", args)
        return (code == 0 && !data.isEmpty) ? data : nil
    }

    static func currentIP(viaTor: Bool) async -> String? {
        guard let d = await get("https://api.ipify.org", viaTor: viaTor),
              let s = String(data: d, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty, s.count <= 45,
              s.allSatisfy({ $0.isHexDigit || $0 == "." || $0 == ":" })
        else { return nil }
        return s
    }

    /// Tor exits are shared by many users, so any single geo API may rate-limit (429),
    /// block (403) or stall. Query several in parallel and take the first valid answer.
    static func geo(_ ip: String, viaTor: Bool) async -> GeoInfo? {
        await withTaskGroup(of: GeoInfo?.self) { group in
            group.addTask { await geojs(ip, viaTor) }
            group.addTask { await ipwho(ip, viaTor) }
            group.addTask { await ipapi(ip, viaTor) }
            group.addTask { await ipinfo(ip, viaTor) }
            for await result in group {
                if let result {
                    group.cancelAll()   // terminates the slower curl processes
                    return result
                }
            }
            return nil
        }
    }

    // MARK: providers

    private static func json(_ url: String, _ viaTor: Bool) async -> [String: Any]? {
        guard let d = await get(url, viaTor: viaTor, timeout: 8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    private static func num(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func str(_ v: Any?) -> String { (v as? String) ?? "" }

    private static func valid(_ lat: Double?, _ lon: Double?) -> (Double, Double)? {
        guard let lat, let lon, abs(lat) <= 90, abs(lon) <= 180, !(lat == 0 && lon == 0) else { return nil }
        return (lat, lon)
    }

    private static func geojs(_ ip: String, _ tor: Bool) async -> GeoInfo? {
        guard let j = await json("https://get.geojs.io/v1/ip/geo/\(ip).json", tor),
              case let (lat, lon)? = valid(num(j["latitude"]), num(j["longitude"])) else { return nil }
        return GeoInfo(ip: ip, city: str(j["city"]), region: str(j["region"]),
                       country: str(j["country"]), countryCode: str(j["country_code"]),
                       lat: lat, lon: lon, isp: str(j["organization_name"]),
                       asn: num(j["asn"]).map { "AS\(Int($0))" } ?? "")
    }

    private static func ipwho(_ ip: String, _ tor: Bool) async -> GeoInfo? {
        guard let j = await json("https://ipwho.is/\(ip)", tor), j["success"] as? Bool == true,
              case let (lat, lon)? = valid(num(j["latitude"]), num(j["longitude"])) else { return nil }
        let c = j["connection"] as? [String: Any] ?? [:]
        let isp = str(c["isp"]).isEmpty ? str(c["org"]) : str(c["isp"])
        return GeoInfo(ip: ip, city: str(j["city"]), region: str(j["region"]),
                       country: str(j["country"]), countryCode: str(j["country_code"]),
                       lat: lat, lon: lon, isp: isp,
                       asn: num(c["asn"]).map { "AS\(Int($0))" } ?? "")
    }

    private static func ipapi(_ ip: String, _ tor: Bool) async -> GeoInfo? {
        guard let j = await json("http://ip-api.com/json/\(ip)", tor), str(j["status"]) == "success",
              case let (lat, lon)? = valid(num(j["lat"]), num(j["lon"])) else { return nil }
        return GeoInfo(ip: ip, city: str(j["city"]), region: str(j["regionName"]),
                       country: str(j["country"]), countryCode: str(j["countryCode"]),
                       lat: lat, lon: lon, isp: str(j["isp"]),
                       asn: str(j["as"]).split(separator: " ").first.map(String.init) ?? "")
    }

    private static func ipinfo(_ ip: String, _ tor: Bool) async -> GeoInfo? {
        guard let j = await json("https://ipinfo.io/\(ip)/json", tor) else { return nil }
        let loc = str(j["loc"]).split(separator: ",").map { Double($0) }
        guard loc.count == 2, case let (lat, lon)? = valid(loc[0], loc[1]) else { return nil }
        let org = str(j["org"])                       // "AS205100 F3 Netze e.V."
        let parts = org.split(separator: " ", maxSplits: 1).map(String.init)
        let hasASN = parts.first?.hasPrefix("AS") == true
        return GeoInfo(ip: ip, city: str(j["city"]), region: str(j["region"]),
                       country: str(j["country"]), countryCode: str(j["country"]),
                       lat: lat, lon: lon,
                       isp: hasASN ? (parts.count > 1 ? parts[1] : "") : org,
                       asn: hasASN ? parts[0] : "")
    }
}

// MARK: - Tor control port (cookie auth)

enum TorControl {
    static let cookiePath = "/opt/homebrew/var/lib/tor/control_auth_cookie"
    static let port: UInt16 = 9051

    /// Sends commands after AUTHENTICATE; returns raw reply text, or nil if unreachable.
    static func send(_ commands: [String]) -> String? {
        guard let cookie = FileManager.default.contents(atPath: cookiePath) else { return nil }
        let hex = cookie.map { String(format: "%02x", $0) }.joined()

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { return nil }

        let payload = (["AUTHENTICATE \(hex)"] + commands + ["QUIT"]).joined(separator: "\r\n") + "\r\n"
        let bytes = Array(payload.utf8)
        _ = bytes.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }

        var result = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            result.append(buf, count: n)
        }
        return String(data: result, encoding: .utf8)
    }

    static func isUp() async -> Bool {
        await Task.detached { send(["GETINFO version"])?.contains("250-version") ?? false }.value
    }

    static func newIdentity() async -> Bool {
        await Task.detached {
            guard let r = send(["SIGNAL NEWNYM"]) else { return false }
            // replies: AUTHENTICATE -> 250 OK, NEWNYM -> 250 OK
            return r.components(separatedBy: "250 OK").count - 1 >= 2
        }.value
    }

    static func startService() async -> Bool {
        let (code, _) = await Shell.run("/opt/homebrew/bin/brew", ["services", "start", "tor"])
        return code == 0
    }

    /// Tor's DNS port: tools in the Tor shell that do their own DNS lookups resolve through Tor.
    static let dnsPort = 9053

    /// Makes sure Tor listens on 127.0.0.1:dnsPort (also set in torrc; this covers older configs).
    static func ensureDNSPort() {
        guard let reply = send(["GETCONF DNSPort"]), !reply.contains("127.0.0.1:\(dnsPort)") else { return }
        _ = send(["SETCONF DNSPort=127.0.0.1:\(dnsPort)"])
    }
}
