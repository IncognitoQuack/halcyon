import Foundation
import SwiftUI

struct Device: Codable, Identifiable, Equatable {
    var mac: String, ip: String
    var first: Int, last: Int
    var name: String?, alias: String?, maker: String?
    var services: [String] = []
    var id: String { mac }
    var isPrivate: Bool { (UInt8(mac.prefix(2), radix: 16) ?? 0) & 2 != 0 }
    /// A guess only when a service says so, with the service as the reason.
    var kind: (String, String, String?) {
        let s = Set(services)
        if s.contains("_ipp") || s.contains("_printer") { return ("printer", "Printer", "offers printing") }
        if s.contains("_googlecast") { return ("tv", "Cast device", "offers Google Cast") }
        if s.contains("_hap") { return ("homekit", "Smart home device", "offers HomeKit") }
        if s.contains("_airplay") || s.contains("_raop") { return ("airplayvideo", "AirPlay device", "offers AirPlay") }
        if s.contains("_smb") || s.contains("_ssh") { return ("desktopcomputer", "Computer", "offers file sharing or remote login") }
        if s.contains("_companion-link") { return ("apple.logo", "Apple device", "uses Apple’s nearby features") }
        return (isPrivate ? "theatermasks" : "shippingbox", "Device", nil)
    }
}

/// Listens for devices that announce themselves. Nothing is probed.
final class Bonjour: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    static let types = ["_airplay", "_raop", "_googlecast", "_ipp", "_printer", "_smb", "_ssh", "_hap", "_companion-link"]
    private var browsers: [NetServiceBrowser] = [], found: [NetService] = []
    private(set) var byIP: [String: (name: String, types: Set<String>)] = [:]
    func start() { for t in Self.types { let b = NetServiceBrowser(); b.delegate = self; b.searchForServices(ofType: t + "._tcp.", inDomain: "local."); browsers.append(b) } }
    func stop() { browsers.forEach { $0.stop() }; found.forEach { $0.stop() }; browsers = []; found = [] }
    func netServiceBrowser(_ b: NetServiceBrowser, didFind s: NetService, moreComing: Bool) { s.delegate = self; found.append(s); s.resolve(withTimeout: 4) }
    func netServiceDidResolveAddress(_ s: NetService) {
        for d in s.addresses ?? [] {
            let ip: String? = d.withUnsafeBytes { p in
                guard p.count >= MemoryLayout<sockaddr_in>.size, p.loadUnaligned(as: sockaddr.self).sa_family == UInt8(AF_INET) else { return nil }
                return String(cString: inet_ntoa(p.loadUnaligned(as: sockaddr_in.self).sin_addr))
            }
            guard let ip else { continue }
            // AirPlay audio names look like "A1B2C3@Living Room".
            let n = s.name.contains("@") ? String(s.name.split(separator: "@").last ?? "") : s.name
            var e = byIP[ip] ?? (n, [])
            e.types.insert(String(s.type.split(separator: ".").first ?? "")); byIP[ip] = e
        }
    }
}

@MainActor @Observable final class DeviceModel {
    private(set) var devices: [Device] = []
    private(set) var here: Set<String> = []
    private(set) var new: Set<String> = []
    private(set) var looking = false
    private(set) var looked = false

    static func parse(_ arp: String, interface: String) -> [(String, String)] {
        arp.split(separator: "\n").compactMap { l in
            let w = l.split(separator: " ").map(String.init)
            guard w.count > 5, w[2] == "at", w[4] == "on", w[5] == interface, w[3].contains(":") else { return nil }
            let mac = w[3].split(separator: ":").map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":").lowercased()
            let ip = w[1].trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            guard mac.count == 17, mac != "ff:ff:ff:ff:ff:ff", !mac.hasPrefix("01:00:5e"), !mac.hasPrefix("33:33") else { return nil }
            return (mac, ip)
        }
    }
    func load() async { if devices.isEmpty { devices = ((try? await Core.call("docs", ["kind": "device"])) ?? []).sorted { $0.last > $1.last } } }

    func look(_ m: Monitor) async {
        guard !looking, let ip = m.route.address, let i = m.route.interface, !m.route.isVPN else { return }
        looking = true; defer { looking = false; looked = true }
        await load()
        let b = Bonjour(); b.start(); defer { b.stop() }
        _ = try? await Core.call("sweep", ["ip": ip, "prefix": max(m.route.prefix, 23)], as: Int.self)
        try? await Task.sleep(for: .seconds(3))
        let seen = Self.parse(await System.run("/usr/sbin/arp", ["-an"]), interface: i), now = Int(Date().timeIntervalSince1970), had = Set(devices.map(\.mac))
        let makers: [String: String] = Bundle.main.url(forResource: "vendors", withExtension: "txt").flatMap { try? Core.sync("vendors", ["path": $0.path, "macs": seen.map(\.0)]) } ?? [:]
        var all = Dictionary(uniqueKeysWithValues: devices.map { ($0.mac, $0) })
        for (mac, ip) in seen {
            var d = all[mac] ?? Device(mac: mac, ip: ip, first: now, last: now)
            d.ip = ip; d.last = now; d.maker = makers[mac] ?? d.maker
            if let s = b.byIP[ip] { d.name = s.name; d.services = s.types.union(d.services).sorted() }
            all[mac] = d
            if let x = try? JSONEncoder().encode(d), let o = try? JSONSerialization.jsonObject(with: x) { try? await Core.run("doc_put", ["kind": "device", "id": mac, "json": o]) }
        }
        here = Set(seen.map(\.0))
        // On the very first look everything is new, so nothing is.
        if !had.isEmpty {
            new = here.subtracting(had)
            for n in new { if let d = all[n] { m.log("device", "First time seen: \(d.name ?? d.maker ?? d.mac)"); Alerts.post("A new device is on your network", d.name ?? d.maker ?? "Unknown maker", id: d.mac) } }
        }
        withAnimation(.settle) { devices = all.values.sorted { (here.contains($0.mac) ? 1 : 0, rank($0, m), $0.last) > (here.contains($1.mac) ? 1 : 0, rank($1, m), $1.last) } }
    }
    /// Router, then this Mac, then whatever can be named.
    private func rank(_ d: Device, _ m: Monitor) -> Int { d.ip == m.route.router ? 4 : d.ip == m.route.address ? 3 : d.alias ?? d.name != nil ? 2 : d.maker != nil ? 1 : 0 }
    func rename(_ mac: String, _ s: String) {
        guard let i = devices.firstIndex(where: { $0.mac == mac }) else { return }
        devices[i].alias = s.isEmpty ? nil : s
        if let x = try? JSONEncoder().encode(devices[i]), let o = try? JSONSerialization.jsonObject(with: x) { Task { try? await Core.run("doc_put", ["kind": "device", "id": mac, "json": o]) } }
    }
}

struct DevicesPage: View {
    @Environment(Monitor.self) private var m
    @Environment(DeviceModel.self) private var d
    @State private var editing: String?
    @State private var draft = ""
    var body: some View {
        Page(title: "Devices", lead: "Who is on your network. Halcyon says what a device is only when the device itself gives it away.") {
            HStack(spacing: 14) {
                Button(d.looking ? "Looking…" : "Look now") { Task { await d.look(m) } }.buttonStyle(Primary()).disabled(d.looking || m.route.address == nil || m.route.isVPN)
                if d.looking { ProgressView().controlSize(.small) }
                Note(d.looked ? "\(d.here.count) here now, \(d.devices.count) ever seen" : "Takes a few seconds and sends one tiny packet per address"); Spacer()
            }
            if m.localBlocked { Banner(symbol: "lock", color: Ink.fair, text: "macOS is keeping Halcyon away from your local network, so most devices will be missing.", action: ("Open Settings", { Permissions.localNetwork() })) }
            if !d.new.isEmpty { Banner(symbol: "sparkle", text: "\(d.new.count) seen here for the first time. Give the ones you know a name.") }
            if d.devices.isEmpty && !d.looking { Waiting(symbol: "dot.radiowaves.left.and.right", title: "See who is here", points: ["Phones, TVs, printers and anything else awake on your network", "Makers from the official registry of 54,000 entries", "New arrivals are pointed out from the second look on"]) }
            if !d.devices.isEmpty {
                let a = d.devices.filter { !anonymous($0) }, b = d.devices.filter(anonymous)
                if !a.isEmpty { list("Recognised", a) }
                if !b.isEmpty { list("Hiding who they are", b) }
                Note("A private address is one a phone or computer makes up to avoid being tracked. It hides the maker, and can make one device show up twice.")
            }
        }.task { await d.load() }
    }
    /// Never repeats the title underneath itself.
    private func subtitle(_ x: Device, _ kind: String) -> String? {
        if let k = x.maker { return x.alias == nil && x.name == nil && kind == "Device" ? "Known only by its maker" : k }
        return x.isPrivate ? "Private address, first seen \(Date(timeIntervalSince1970: Double(x.first)).formatted(.relative(presentation: .named)))" : "Maker not listed"
    }
    private func anonymous(_ x: Device) -> Bool { x.isPrivate && x.alias == nil && x.name == nil && x.services.isEmpty && x.ip != m.route.router && x.ip != m.route.address }
    private func list(_ t: String, _ v: [Device]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) { Heading(t); Text("\(v.count)").font(.small).monospacedDigit().foregroundStyle(Ink.soft) }
            Card(pad: 6) { LazyVStack(spacing: 0) { ForEach(v) { row($0) } } }
        }
    }
    private func row(_ x: Device) -> some View {
        let here = d.here.contains(x.mac), k = x.ip == m.route.router ? ("wifi.router", "Your router", "it is the gateway") : x.ip == m.route.address ? ("laptopcomputer", "This Mac", nil) : x.kind
        return HStack(spacing: 12) {
            Image(systemName: k.0).frame(width: 22).foregroundStyle(here ? Ink.accent : Ink.soft)
            VStack(alignment: .leading, spacing: 1) {
                if editing == x.mac { TextField("Name", text: $draft).textFieldStyle(.roundedBorder).frame(width: 200).onSubmit { d.rename(x.mac, draft); editing = nil } }
                else { HStack(spacing: 6) { Text(x.alias ?? x.name ?? (k.1 == "Device" ? x.maker ?? (x.isPrivate ? "Private device" : "Unknown device") : k.1)).font(.system(size: 13, weight: .medium)).lineLimit(1); if d.new.contains(x.mac) { Text("New").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.accent) } } }
                Note([k.2.map { "\(k.1), because \($0)" }, subtitle(x, k.1)].compactMap { $0 }.joined(separator: "  ·  "))
            }
            Spacer()
            Text(here ? "Here now" : d.looked ? "Away" : "").font(.small).foregroundStyle(Ink.soft)
            Text(x.ip).font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.soft).textSelection(.enabled).frame(width: 110, alignment: .trailing)
            Button { draft = x.alias ?? x.name ?? ""; editing = editing == x.mac ? nil : x.mac } label: { Image(systemName: "pencil") }.buttonStyle(.borderless).accessibilityLabel("Rename")
        }.padding(.horizontal, 12).frame(height: 50).opacity(here || !d.looked ? 1 : 0.55).help("\(x.mac), first seen \(Date(timeIntervalSince1970: Double(x.first)).formatted(date: .abbreviated, time: .shortened))")
    }
}
