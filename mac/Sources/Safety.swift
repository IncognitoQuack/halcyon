import Darwin
import SwiftUI

struct SafetyItem: Identifiable { let id: String, title: String, health: Health, found: String, advice: String? }

@MainActor @Observable final class SafetyCheck: NSObject, URLSessionTaskDelegate {
    private(set) var items: [SafetyItem] = []
    private(set) var running = false
    private(set) var at: Date?

    private func opens(_ ip: String, _ port: Int) async -> Bool? {
        guard let r: ProbeReply = try? await Core.call("tcp", ["ip": ip, "port": port, "timeout_ms": 800]) else { return nil }
        return r.error == "blocked" ? nil : await Task.detached { Self.connects(ip, port) }.value
    }
    /// `tcp` counts a refusal as an answer, which is right for timing but not for "is it open".
    nonisolated private static func connects(_ ip: String, _ port: Int) -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0); guard s >= 0 else { return false }; defer { close(s) }
        _ = fcntl(s, F_SETFL, O_NONBLOCK)
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr(ip)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
        guard poll(&p, 1, 800) > 0 else { return false }
        var e: Int32 = 0, l = socklen_t(4); getsockopt(s, SOL_SOCKET, SO_ERROR, &e, &l)
        return e == 0
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest q: URLRequest) async -> URLRequest? { nil }

    /// Does the router's page insist on encryption? Only the front door is looked at; nothing signs in.
    private func routerPage(_ ip: String) async -> (Health, String) {
        var q = URLRequest(url: URL(string: "http://\(ip)/")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3); q.httpMethod = "GET"
        let s = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil); defer { s.invalidateAndCancel() }
        guard let (d, r) = try? await s.data(for: q), let h = r as? HTTPURLResponse else { return (.unknown, "The router’s page did not answer over plain HTTP.") }
        let to = (h.value(forHTTPHeaderField: "Location") ?? "") + String(decoding: d.prefix(4000), as: UTF8.self)
        if to.contains("https://") { return (.good, "It sends you to an encrypted page.") }
        return (.fair, "It opens without encryption, so your router password could be read by others on the network.")
    }

    func run(_ m: Monitor) async {
        guard !running else { return }
        running = true; defer { running = false; at = Date() }
        var out: [SafetyItem] = []
        func add(_ i: SafetyItem) { out.append(i); withAnimation(.settle) { items = out } }
        switch m.link.security {
        case "WPA3", "WPA3 Enterprise": add(.init(id: "enc", title: "Wi-Fi encryption", health: .good, found: "WPA3, the strongest available.", advice: nil))
        case "WPA2/WPA3", "WPA2", "Enterprise", "Enhanced Open": add(.init(id: "enc", title: "Wi-Fi encryption", health: .good, found: "\(m.link.security!). Sound, with a long password.", advice: m.link.security == "WPA2" ? "If your router offers WPA2/WPA3 mixed mode, it is worth turning on." : nil))
        case let s?: add(.init(id: "enc", title: "Wi-Fi encryption", health: .bad, found: s == "None" ? "None. Anyone nearby can read unprotected traffic." : "\(s), which can be broken.", advice: "Choose WPA2 or WPA3 in the router’s Wireless settings."))
        case nil: add(.init(id: "enc", title: "Wi-Fi encryption", health: .unknown, found: "Not on Wi-Fi, or macOS did not say.", advice: nil))
        }
        if let d = m.route.dns.first, let h: Honesty = try? await Core.call("dns_honesty", ["server": d, "timeout_ms": 1500]) {
            add(.init(id: "dns", title: "Name lookups", health: !h.conclusive ? .unknown : h.intercepted ? .bad : h.rewrites_missing ? .fair : .good,
                      found: !h.conclusive ? "Your DNS server did not answer the test directly, so this could not be checked." : h.intercepted ? "Something answered a question sent to an address where no server exists. Your lookups are being intercepted." : h.rewrites_missing ? "Names that do not exist get an address anyway, usually for adverts." : "No sign of tampering.",
                      advice: h.intercepted ? "Encrypted DNS in your browser’s settings avoids this." : h.rewrites_missing ? "A different service in DNS Lab avoids this." : nil))
        }
        if let r = m.route.router, !m.route.isVPN {
            let p = await routerPage(r)
            add(.init(id: "page", title: "Router sign-in page", health: p.0, found: p.1, advice: p.0 == .fair ? "Turn on HTTPS for local management if the router has it." : nil))
            let telnet = await opens(r, 23), ssh = await opens(r, 22), upnp = await opens(r, 1900)
            add(.init(id: "telnet", title: "Telnet on the router", health: telnet.map { $0 ? .bad : .good } ?? .unknown, found: telnet == true ? "Open. Telnet sends passwords unprotected." : telnet == false ? "Closed." : "Could not be checked.", advice: telnet == true ? "Turn Telnet off in the router’s settings." : nil))
            add(.init(id: "ssh", title: "Remote login (SSH) on the router", health: ssh.map { $0 ? .fair : .good } ?? .unknown, found: ssh == true ? "Open on your home network. Many TP-Link routers use it for their own phone app." : ssh == false ? "Closed." : "Could not be checked.", advice: ssh == true ? "Harmless at home with a strong router password. Turn it off if you never use it." : nil))
            add(.init(id: "upnp", title: "Automatic port opening (UPnP)", health: upnp.map { $0 ? .fair : .good } ?? .unknown, found: upnp == true ? "Looks switched on. Any device at home can open a door to the internet." : upnp == false ? "Not detected." : "Could not be checked.", advice: upnp == true ? "Turn it off if nothing breaks. Some games and consoles need it." : nil))
        }
        let fw = await System.run("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"])
        add(.init(id: "fw", title: "This Mac’s firewall", health: fw.isEmpty ? .unknown : fw.contains("enabled") || fw.contains("State = 2") ? .good : .fair, found: fw.isEmpty ? "Could not be checked." : fw.contains("enabled") || fw.contains("State = 2") ? "On." : "Off.", advice: fw.contains("disabled") ? "Turn it on in System Settings, Network, Firewall. It matters most on public Wi-Fi." : nil))
    }
}

struct SafetyPage: View {
    @Environment(Monitor.self) private var m
    @Environment(SafetyCheck.self) private var s
    var body: some View {
        Page(title: "Safety", lead: "What can be checked from this Mac without your router’s password. Each result shows what was actually seen.") {
            HStack(spacing: 14) { Button(s.running ? "Checking…" : "Check now") { Task { await s.run(m) } }.buttonStyle(Primary()).disabled(s.running || !m.link.on); if s.running { ProgressView().controlSize(.small) }; Spacer() }
            if !s.items.isEmpty {
                Card { ForEach(Array(s.items.enumerated()), id: \.element.id) { i, x in
                    if i > 0 { Divider() }
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: x.health.symbol).foregroundStyle(x.health.color).padding(.top, 1).accessibilityLabel(x.health.word)
                        VStack(alignment: .leading, spacing: 3) { Heading(x.title); Text(x.found).font(.body13).fixedSize(horizontal: false, vertical: true); if let a = x.advice { Note(a) } }
                    }
                } }
                Note("Not checked from here: the router’s password, firmware age, WPS and guest network. Those need you to sign in to the router.")
            }
        }
        .task { if s.at.map({ Date().timeIntervalSince($0) > 600 }) ?? true, m.link.on { try? await Task.sleep(for: .milliseconds(400)); await s.run(m) } }
    }
}
