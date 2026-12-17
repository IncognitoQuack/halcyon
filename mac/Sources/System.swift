import CoreLocation
import CoreWLAN
import Foundation
import SystemConfiguration

enum Band: String { case b24 = "2.4", b5 = "5", b6 = "6" }

struct Link: Equatable {
    var on = false
    var connected = false
    var name: String?
    var bssid: String?
    var rssi: Double?
    var noise: Double?
    var rate: Double?
    var channel: Int?
    var width: Int?
    var band: Band?
    var generation: String?
    var security: String?
    var country: String?
    /// macOS hides the radio's country along with network names, so this may be the Mac's region setting.
    var countryIsRegion = false
    var snr: Double? { if let r = rssi, let n = noise { return r - n }; return nil }
}

struct HeardNetwork: Identifiable {
    let id: String
    let name: String?
    let bssid: String?
    let band: Band
    let channel: Int, width: Int
    let rssi: Double
    let security: String
    let load: Double?
    let stations: Int?
    let own: Bool
    var json: [String: Any] {
        ["bssid": j(bssid), "band": band.rawValue, "channel": channel, "width": width, "rssi": rssi, "load": j(load), "own": own]
    }
}

/// Reads this Mac's own radio. Reading is free; only `scan` makes the radio leave its channel.
enum Radio {
    static var interface: CWInterface? { CWWiFiClient.shared().interface() }

    static func width(_ w: CWChannelWidth) -> Int {
        switch w { case .width20MHz: 20; case .width40MHz: 40; case .width80MHz: 80; case .width160MHz: 160; default: w.rawValue > 4 ? 320 : 20 }
    }
    static func band(_ b: CWChannelBand) -> Band? {
        switch b { case .band2GHz: .b24; case .band5GHz: .b5; case .band6GHz: .b6; default: nil }
    }
    static func generation(_ p: CWPHYMode) -> String? {
        switch p {
        case .mode11ax: "Wi-Fi 6"; case .mode11ac: "Wi-Fi 5"; case .mode11n: "Wi-Fi 4"
        case .mode11a, .mode11b, .mode11g: "Older Wi-Fi"
        default: p.rawValue == 7 ? "Wi-Fi 7" : nil
        }
    }
    static func security(_ s: CWSecurity) -> String? {
        switch s {
        case .none: "None"; case .WEP, .dynamicWEP: "WEP"; case .wpaPersonal, .wpaPersonalMixed: "WPA"
        case .wpa2Personal, .personal: "WPA2"; case .wpa3Personal: "WPA3"; case .wpa3Transition: "WPA2/WPA3"
        case .wpaEnterprise, .wpaEnterpriseMixed, .wpa2Enterprise, .enterprise: "Enterprise"
        case .wpa3Enterprise: "WPA3 Enterprise"; case .OWE, .oweTransition: "Enhanced Open"
        default: nil
        }
    }

    static func link() -> Link {
        guard let i = interface, i.powerOn() else { return Link() }
        var l = Link(on: true)
        guard let c = i.wlanChannel(), i.rssiValue() != 0 else { return l }
        l.connected = true
        l.name = i.ssid(); l.bssid = i.bssid()
        l.rssi = Double(i.rssiValue())
        l.noise = i.noiseMeasurement() == 0 ? nil : Double(i.noiseMeasurement())
        l.rate = i.transmitRate() > 0 ? i.transmitRate() : nil
        l.channel = c.channelNumber; l.width = width(c.channelWidth); l.band = band(c.channelBand)
        l.generation = generation(i.activePHYMode()); l.security = security(i.security())
        l.country = i.countryCode()
        if l.country == nil { l.country = Locale.current.region?.identifier; l.countryIsRegion = l.country != nil }
        return l
    }

    private static func security(_ n: CWNetwork) -> String {
        let order: [(CWSecurity, String)] = [(.wpa3Transition, "WPA2/WPA3"), (.wpa3Personal, "WPA3"), (.wpa3Enterprise, "WPA3 Enterprise"), (.wpa2Enterprise, "Enterprise"), (.wpa2Personal, "WPA2"), (.wpaPersonalMixed, "WPA/WPA2"), (.wpaPersonal, "WPA"), (.OWE, "Enhanced Open"), (.WEP, "WEP"), (.none, "None")]
        return order.first { n.supportsSecurity($0.0) }?.1 ?? "Unknown"
    }

    /// BSS Load: the access point's own report of how busy its channel is.
    static func bssLoad(_ d: Data?) -> (Double, Int)? {
        guard let b = d.map({ [UInt8]($0) }) else { return nil }
        var i = 0
        while i + 2 <= b.count {
            let len = Int(b[i + 1])
            guard i + 2 + len <= b.count else { return nil }
            if b[i] == 11, len >= 3 { return (Double(b[i + 4]) / 255, Int(b[i + 2]) | Int(b[i + 3]) << 8) }
            i += 2 + len
        }
        return nil
    }

    static func convert(_ set: Set<CWNetwork>, link: Link) -> [HeardNetwork] {
        // Without names, our own access point is the one on our channel closest to our signal.
        func gap(_ n: CWNetwork) -> Double { abs(Double(n.rssiValue) - (link.rssi ?? 0)) }
        let mine = link.bssid.flatMap { b in set.first { $0.bssid == b } }
            ?? set.filter { $0.wlanChannel?.channelNumber == link.channel && gap($0) <= 12 }.min { gap($0) < gap($1) }
        return set.enumerated().compactMap { i, n in
            guard let c = n.wlanChannel, let b = band(c.channelBand) else { return nil }
            let load = bssLoad(n.informationElementData)
            return HeardNetwork(id: n.bssid ?? "hidden-\(i)", name: n.ssid, bssid: n.bssid, band: b, channel: c.channelNumber, width: n === mine ? link.width ?? width(c.channelWidth) : width(c.channelWidth), rssi: Double(n.rssiValue), security: security(n), load: load?.0, stations: load?.1, own: n === mine)
        }.sorted { $0.rssi > $1.rssi }
    }

    /// What macOS already heard on its own. Costs nothing.
    static func remembered(link: Link) -> [HeardNetwork] { convert(interface?.cachedScanResults() ?? [], link: link) }

    /// A fresh look. The radio leaves its channel for a few seconds, so this only runs when asked.
    static func scan(link: Link) async throws -> [HeardNetwork] {
        try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(with: Result { convert(try interface?.scanForNetworks(withSSID: nil) ?? [], link: link) })
            }
        }
    }
}

struct Route: Equatable {
    var interface: String?
    var router: String?
    var address: String?
    var prefix = 24
    var dns: [String] = []
    var serviceID: String?
    var serviceName: String?
    /// Servers typed in by a person. Empty means the router chooses.
    var manualDNS: [String] = []
    var isVPN: Bool { interface?.hasPrefix("utun") == true || interface?.hasPrefix("ipsec") == true || interface?.hasPrefix("ppp") == true }
}

struct Counters: Equatable { var received: UInt64 = 0; var sent: UInt64 = 0; var packets: UInt64 = 0 }

enum System {
    private static let store = SCDynamicStoreCreate(nil, "Halcyon" as CFString, nil, nil)
    private static func value(_ k: String) -> [String: Any] { SCDynamicStoreCopyValue(store, k as CFString) as? [String: Any] ?? [:] }

    static func route() -> Route {
        var r = Route()
        let g = value("State:/Network/Global/IPv4")
        r.interface = g["PrimaryInterface"] as? String
        r.router = g["Router"] as? String
        r.serviceID = g["PrimaryService"] as? String
        r.dns = value("State:/Network/Global/DNS")["ServerAddresses"] as? [String] ?? []
        if let s = r.serviceID {
            let ip = value("State:/Network/Service/\(s)/IPv4")
            r.address = (ip["Addresses"] as? [String])?.first
            if let m = (ip["SubnetMasks"] as? [String])?.first {
                r.prefix = m.split(separator: ".").compactMap { UInt8($0) }.reduce(0) { $0 + $1.nonzeroBitCount }
            }
            r.serviceName = value("Setup:/Network/Service/\(s)")["UserDefinedName"] as? String
            r.manualDNS = value("Setup:/Network/Service/\(s)/DNS")["ServerAddresses"] as? [String] ?? []
        }
        return r
    }

    /// Bytes each interface has carried, kept by the system anyway.
    static func counters() -> [String: Counters] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return [:] }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return [:] }
        var out: [String: Counters] = [:]
        buf.withUnsafeBytes { p in
            var o = 0
            while o + MemoryLayout<if_msghdr>.size <= len {
                let h = p.loadUnaligned(fromByteOffset: o, as: if_msghdr.self)
                guard h.ifm_msglen > 0 else { break }
                if Int32(h.ifm_type) == RTM_IFINFO2, o + MemoryLayout<if_msghdr2>.size <= len {
                    let m = p.loadUnaligned(fromByteOffset: o, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(m.ifm_index), &name) != nil {
                        out[String(cString: name)] = Counters(received: m.ifm_data.ifi_ibytes, sent: m.ifm_data.ifi_obytes, packets: m.ifm_data.ifi_ipackets + m.ifm_data.ifi_opackets)
                    }
                }
                o += Int(h.ifm_msglen)
            }
        }
        return out
    }

    struct Usage { var cpuSeconds = 0.0; var memory: UInt64 = 0; var wakeups: UInt64 = 0 }
    /// What Halcyon itself has used, from the kernel's own accounting.
    static func usage() -> Usage {
        var r = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &r) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard ok == 0 else { return Usage() }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let ns = Double(r.ri_user_time + r.ri_system_time) * Double(tb.numer) / Double(tb.denom)
        return Usage(cpuSeconds: ns / 1e9, memory: r.ri_phys_footprint, wakeups: r.ri_pkg_idle_wkups + r.ri_interrupt_wkups)
    }

    static func run(_ path: String, _ args: [String]) async -> String {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .utility).async {
                let p = Process(), out = Pipe()
                p.executableURL = URL(fileURLWithPath: path); p.arguments = args
                p.standardOutput = out; p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { c.resume(returning: ""); return }
                let d = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                c.resume(returning: String(decoding: d, as: UTF8.self))
            }
        }
    }
}

/// macOS treats network names as location data. Halcyon asks only when the person clicks.
@Observable final class NamePermission: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var granted = false
    private(set) var denied = false
    @ObservationIgnored var changed: () -> Void = {}
    override init() { super.init(); manager.delegate = self; refresh() }
    private func refresh() {
        let s = manager.authorizationStatus
        granted = s == .authorizedAlways
        denied = s == .denied || s == .restricted
    }
    func ask() { manager.requestWhenInUseAuthorization() }
    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) { refresh(); changed() }
}
