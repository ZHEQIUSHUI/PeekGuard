import Foundation
import CoreLocation
import CoreWLAN
import Network

/// 判断是否在办公室：定位范围 和/或 办公室网络（默认网关 MAC，取不到时看 Wi-Fi 名）
final class OfficeMonitor: NSObject, CLLocationManagerDelegate {
    var onChange: (() -> Void)?

    private let lm = CLLocationManager()
    private let path = NWPathMonitor()
    private var timer: Timer?
    private var geoActive = false

    private(set) var location: CLLocation?
    private(set) var gatewayIP = ""
    private(set) var gatewayMAC = ""
    private(set) var ssid: String?

    var authStatus: CLAuthorizationStatus { lm.authorizationStatus }

    func start() {
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyHundredMeters
        path.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.refreshNetwork() }
        }
        path.start(queue: DispatchQueue.global(qos: .utility))
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshNetwork()
            if self.geoActive { self.lm.requestLocation() }
        }
        refreshNetwork()
    }

    /// 开了定位判断才去定位
    func setGeoActive(_ on: Bool) {
        guard on != geoActive else { return }
        geoActive = on
        if on {
            if lm.authorizationStatus == .notDetermined { lm.requestWhenInUseAuthorization() }
            lm.startMonitoringSignificantLocationChanges()
            lm.requestLocation()
        } else {
            lm.stopMonitoringSignificantLocationChanges()
        }
    }

    func requestLocationNow() {
        if lm.authorizationStatus == .notDetermined { lm.requestWhenInUseAuthorization() }
        lm.requestLocation()
    }

    func refreshNetwork() {
        DispatchQueue.global(qos: .utility).async {
            let route = OfficeMonitor.sh("/sbin/route", ["-n", "get", "default"])
            var ip = ""
            for line in route.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("gateway:") { ip = t.dropFirst(8).trimmingCharacters(in: .whitespaces) }
            }
            var mac = ""
            if !ip.isEmpty {
                let arp = OfficeMonitor.sh("/usr/sbin/arp", ["-n", ip])
                if let r = arp.range(of: " at ") {
                    let rest = arp[r.upperBound...].split(separator: " ").first.map(String.init) ?? ""
                    if rest.contains(":") { mac = OfficeMonitor.normMAC(rest) }
                }
            }
            let ssid = CWWiFiClient.shared().interface()?.ssid()
            DispatchQueue.main.async {
                let changed = ip != self.gatewayIP || mac != self.gatewayMAC || ssid != self.ssid
                self.gatewayIP = ip
                self.gatewayMAC = mac
                self.ssid = ssid
                if changed { self.onChange?() }
            }
        }
    }

    static func normMAC(_ s: String) -> String {
        s.split(separator: ":").map { $0.count == 1 ? "0" + $0 : String($0) }.joined(separator: ":").lowercased()
    }

    private static func sh(_ exe: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: d, encoding: .utf8) ?? ""
    }

    // MARK: 判定

    func netMatches(_ cfg: Config) -> Bool {
        cfg.networks.contains { n in
            if !n.gatewayMAC.isEmpty { return n.gatewayMAC == gatewayMAC }
            if let s = n.ssid, !s.isEmpty { return s == ssid }
            return !n.gatewayIP.isEmpty && n.gatewayIP == gatewayIP
        }
    }

    /// nil = 还没有位置
    func geoMatches(_ cfg: Config) -> Bool? {
        guard let lat = cfg.geoLat, let lon = cfg.geoLon, let loc = location,
              Date().timeIntervalSince(loc.timestamp) < 7200 else { return nil }
        let d = loc.distance(from: CLLocation(latitude: lat, longitude: lon))
        return d - min(loc.horizontalAccuracy, 500) <= cfg.geoRadius
    }

    func inOffice(_ cfg: Config) -> (Bool, String) {
        guard cfg.officeEnabled else { return (true, "") }
        var checks: [(Bool, String)] = []
        if cfg.geoEnabled, cfg.geoLat != nil {
            switch geoMatches(cfg) {
            case .some(true): checks.append((true, "位置在范围内"))
            case .some(false): checks.append((false, "位置不在范围内"))
            case .none: checks.append((false, "还没有定位结果"))
            }
        }
        if cfg.netEnabled, !cfg.networks.isEmpty {
            let ok = netMatches(cfg)
            checks.append((ok, ok ? "在办公室网络" : "不在办公室网络"))
        }
        if checks.isEmpty { return (true, "未设置办公室，默认运行") }
        let ok = cfg.officeMatch == .any ? checks.contains { $0.0 } : checks.allSatisfy { $0.0 }
        return (ok, checks.map(\.1).joined(separator: "，"))
    }

    // MARK: CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let l = locations.last { location = l; onChange?() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if geoActive { manager.requestLocation() }
        onChange?()
    }
}
