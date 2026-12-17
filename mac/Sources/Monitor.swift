import AppKit
import Foundation
import Observation

/// How hard Halcyon is allowed to work right now.
enum Pace: String {
    case active = "Active", quiet = "Quiet", saver = "Battery saver", cooling = "Cooling down", asleep = "Asleep"
    var seconds: Double { switch self { case .active: 5; case .quiet: 30; case .saver: 60; case .cooling: 120; case .asleep: 0 } }
    var lookupSeconds: Double { switch self { case .active: 60; case .quiet: 300; default: 900 } }
    var why: String {
        switch self {
        case .active: "The window is open, so readings are taken every 5 seconds."
        case .quiet: "The window is hidden. One reading every 30 seconds."
        case .saver: "Low Power Mode, a warm Mac or your Lowest impact switch. One reading a minute."
        case .cooling: "The Mac is hot. One reading every two minutes, and heavy tests are paused."
        case .asleep: "The Mac is asleep. Nothing runs."
        }
    }
    static func choose(visible: Bool, lowPower: Bool, lowest: Bool, thermal: ProcessInfo.ThermalState, asleep: Bool) -> Pace {
        if asleep { return .asleep }
        if thermal == .serious || thermal == .critical { return .cooling }
        if lowPower || lowest || thermal == .fair { return .saver }
        return visible ? .active : .quiet
    }
}

struct Beat { var router: Double?; var provider: Double?; var internet: Double? }

@MainActor @Observable final class Monitor {
    private(set) var link = Link()
    private(set) var route = Route()
    private(set) var diagnosis: Diagnosis?
    private(set) var internet: [Double?] = []
    private(set) var times: [Date] = []
    private(set) var routerStats: Latency?
    private(set) var providerStats: Latency?
    private(set) var internetStats: Latency?
    private(set) var dnsStats: Latency?
    private(set) var networks: [HeardNetwork] = []
    private(set) var networksAt: Date?
    private(set) var pace = Pace.active
    private(set) var localBlocked = false
    private(set) var busyMbps = 0.0
    private(set) var beats = 0
    private(set) var scanning = false
    private(set) var storeProblem: String?

    @ObservationIgnored let names = NamePermission()
    @ObservationIgnored private var history: [Beat] = []
    @ObservationIgnored private var lookups: [Double?] = []
    @ObservationIgnored private var timer: DispatchSourceTimer?
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private(set) var visible = true
    /// For measuring the cost of the open window while it is covered: `--as-if-open`.
    @ObservationIgnored private let pretend = CommandLine.arguments.contains("--as-if-open")
    @ObservationIgnored private var asleep = false
    @ObservationIgnored private var lastLookup = Date.distantPast
    @ObservationIgnored private var lastHeard = Date.distantPast
    @ObservationIgnored private var lastCaptive = Date.distantPast
    @ObservationIgnored private var captive = false
    @ObservationIgnored private var lastBytes: (Date, UInt64)?
    @ObservationIgnored private var pending: [String: (Double, Int)] = [:]
    @ObservationIgnored private var lastFlush = Date()
    @ObservationIgnored private var wasOnline: Bool?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var crowding: Double?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var saved = false
    @ObservationIgnored private var pingWorked = false
    @ObservationIgnored private var directRouterWorked = false
    @MainActor private var pingsNeverWork: Bool { !pingWorked }

    nonisolated static let window = 60
    nonisolated static let hosts = ["1.1.1.1", "8.8.8.8"]

    var lowestImpact: Bool = UserDefaults.standard.bool(forKey: "lowestImpact") {
        didSet { UserDefaults.standard.set(lowestImpact, forKey: "lowestImpact"); retime() }
    }
    var heavyAllowed: Bool { pace != .cooling && !ProcessInfo.processInfo.isLowPowerModeEnabled }
    var online: Bool { internetStats.map { $0.received > 0 } ?? false }

    // MARK: Life

    func start(database: URL) {
        do {
            try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
            let healthy: Bool = try Core.sync("open", ["path": database.path])
            saved = healthy
            if !healthy { storeProblem = "The history file is damaged. New history is not being saved." }
        } catch { storeProblem = "History could not be opened: \(error.localizedDescription)" }
        names.changed = { [weak self] in self?.lastHeard = .distantPast }
        let c = NSWorkspace.shared.notificationCenter, n = NotificationCenter.default
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ f: @escaping (Monitor) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self.map(f) })
        }
        on(c, NSWorkspace.willSleepNotification) { $0.asleep = true; $0.flush(); $0.retime() }
        on(c, NSWorkspace.didWakeNotification) { $0.asleep = false; $0.reset(); $0.retime() }
        on(n, .NSProcessInfoPowerStateDidChange) { $0.retime() }
        on(n, ProcessInfo.thermalStateDidChangeNotification) { $0.retime() }
        on(n, NSApplication.willTerminateNotification) { $0.flushNow() }
        if saved { Task { try? await Core.run("tidy", ["now": Int(Date().timeIntervalSince1970)]) } }
        retime(first: true)
    }

    func setVisible(_ v: Bool) {
        guard v != visible, !pretend else { return }
        visible = v; retime()
        // Nobody is looking: give back the memory that drawing left behind.
        if !v { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in if self?.visible == false { malloc_zone_pressure_relief(nil, 0) } } }
    }

    private func retime(first: Bool = false) {
        let p = Pace.choose(visible: visible, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, lowest: lowestImpact, thermal: ProcessInfo.processInfo.thermalState, asleep: asleep)
        if p == pace && timer != nil && !first { return }
        pace = p
        timer?.cancel(); timer = nil
        guard p != .asleep else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        // A quick first minute, then settle. Leeway lets macOS group our wake-ups with others.
        let quick = history.count < 8
        let s = quick ? 1.0 : p.seconds
        t.schedule(deadline: .now() + (first ? 0.1 : s), repeating: s, leeway: .milliseconds(Int(s * 150)))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.beat()
            if quick && self.history.count >= 8 { self.timer?.cancel(); self.timer = nil; self.retime() }
        }
        timer = t
        t.resume()
    }

    /// Forget readings that belong to another network or another hour.
    private func reset() {
        generation += 1
        history = []; lookups = []; internet = []; times = []
        routerStats = nil; providerStats = nil; internetStats = nil; dnsStats = nil; diagnosis = nil
        localBlocked = false; captive = false; pingWorked = false; directRouterWorked = false; lastBytes = nil; lastLookup = .distantPast
    }

    // MARK: One reading

    private func beat() {
        guard !inFlight else { return }
        inFlight = true
        let gen = generation
        Task.detached(priority: .utility) { [weak self] in
            let link = Radio.link(), route = System.route(), counters = System.counters()
            var targets: [[String: Any]] = Monitor.hosts.map { ["ip": $0] }
            targets.append(["ip": Monitor.hosts[0], "ttl": 2])
            // A packet that expires at the first hop makes the router answer, even when macOS blocks
            // local addresses or the router ignores pings.
            targets.append(["ip": Monitor.hosts[0], "ttl": 1])
            let hasRouter = route.router != nil && !route.isVPN
            if hasRouter { targets.append(["ip": route.router!]) }
            var r: [ProbeReply]? = route.interface == nil ? nil : try? await Core.call("probe", ["targets": targets, "timeout_ms": 1000])
            // Some networks drop every ping. If none has ever come back here, ask by TCP instead.
            if let p = r, p[0].ms == nil, p[1].ms == nil, await self?.pingsNeverWork == true,
               let t: ProbeReply = try? await Core.call("tcp", ["ip": Monitor.hosts[0], "port": 443, "timeout_ms": 1000]) { r![0] = t }
            let replies = r
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlight = false
                guard gen == self.generation else { return }
                self.take(link, route, counters, replies.map(Faults.apply), hasRouter)
            }
        }
    }

    private func take(_ l: Link, _ r: Route, _ counters: [String: Counters], _ replies: [ProbeReply]?, _ hasRouter: Bool) {
        if route.router != nil, r.router != route.router || r.interface != route.interface {
            reset(); networks = []; lastHeard = .distantPast
            log("network", r.router == nil ? "Left the network" : "Joined a different network")
        } else if let a = link.channel, let b = l.channel, a != b {
            log("channel", "Moved from channel \(a) to \(b)")
            lastHeard = .distantPast
        }
        if link != l { link = l }
        if route != r { route = r }

        if let i = r.interface, let c = counters[i] {
            let total = c.received + c.sent, now = Date()
            if let (t, b) = lastBytes, total >= b, now.timeIntervalSince(t) > 0.5 { busyMbps = Double(total - b) * 8 / 1e6 / now.timeIntervalSince(t) }
            lastBytes = (now, total)
        }

        var b = Beat()
        if let p = replies {
            // Either host answering proves the internet works, so one busy server is not "loss".
            b.internet = [p[0].ms, p[1].ms].compactMap { $0 }.min()
            b.provider = p[2].ms
            if p[1].ms != nil { pingWorked = true }
            if hasRouter, p.count > 4 {
                b.router = p[4].ms ?? (directRouterWorked ? nil : p[3].ms)
                if p[4].ms != nil { directRouterWorked = true }
                localBlocked = p[4].error == "blocked" && b.internet != nil
            }
        }
        history.append(b)
        if history.count > Monitor.window { history.removeFirst(history.count - Monitor.window) }
        times.append(Date()); if times.count > Monitor.window { times.removeFirst(times.count - Monitor.window) }
        internet = history.map(\.internet)
        beats += 1
        collect(b)
        noteOnline(b.internet != nil)
        refreshHeard(force: false)
        maybeLookup()
        if b.internet == nil && history.suffix(3).allSatisfy({ $0.internet == nil }) { checkCaptive() } else if b.internet != nil { captive = false }
        think(hasRouter)
    }

    private func think(_ hasRouter: Bool) {
        let h = history, names = lookups, gen = generation
        // The last five minutes when active; enough to be steady, short enough to notice a change.
        Task.detached(priority: .utility) { [weak self] in
            func stats(_ v: [Double?]) -> Latency? { try? Core.sync("latency", ["samples": j(v)]) }
            let i = stats(h.map(\.internet)), p = stats(h.map(\.provider)), r = hasRouter ? stats(h.map(\.router)) : nil, d = names.isEmpty ? nil : stats(names)
            await MainActor.run { [weak self] in
                guard let self, gen == self.generation else { return }
                self.internetStats = i; self.providerStats = p; self.routerStats = r; self.dnsStats = d
                self.diagnosis = try? Core.sync("diagnose", self.evidence())
            }
        }
    }

    private func evidence() -> [String: Any] {
        let wired = route.interface != nil && route.interface != Radio.interface?.interfaceName && !route.isVPN
        return ["wifi_on": link.on, "connected": link.connected || route.interface != nil, "wired": wired, "vpn": route.isVPN, "captive": captive,
         "local_blocked": localBlocked, "busy": busyMbps > 8, "rssi": j(link.rssi), "noise": j(link.noise), "crowding": j(crowding),
         "router": j(routerStats?.json), "provider": j(providerStats?.json), "internet": j(internetStats?.json), "dns": j(dnsStats?.json)]
    }

    private func maybeLookup() {
        // Right after a reset, look up quickly so the first verdict includes names.
        let gap = lookups.count < 6 ? 2 : pace.lookupSeconds
        guard Date().timeIntervalSince(lastLookup) > gap, history.last?.internet != nil else { return }
        lastLookup = Date()
        let gen = generation
        Task { [weak self] in
            guard let a: Answer = try? await Core.call("lookup"), let self, gen == self.generation else { return }
            self.lookups.append(a.ms)
            if self.lookups.count > 12 { self.lookups.removeFirst() }
            if let m = a.ms { self.add("dns", m) }
        }
    }

    private func checkCaptive() {
        guard Date().timeIntervalSince(lastCaptive) > 60 else { return }
        lastCaptive = Date()
        let gen = generation
        Task { [weak self] in
            var q = URLRequest(url: URL(string: "http://captive.apple.com/hotspot-detect.html")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            q.httpShouldHandleCookies = false
            guard let (d, _) = try? await URLSession.shared.data(for: q), let self, gen == self.generation else { return }
            self.captive = !String(decoding: d, as: UTF8.self).contains("Success")
        }
    }

    // MARK: Neighbours

    func refreshHeard(force: Bool) {
        // Without our own link we could not tell our router from a neighbour.
        guard link.channel != nil, force || Date().timeIntervalSince(lastHeard) > 300 else { return }
        lastHeard = Date()
        let l = link
        Task.detached(priority: .utility) { [weak self] in
            let n = Radio.remembered(link: l)
            await MainActor.run { [weak self] in if !n.isEmpty { self?.heard(n) } }
        }
    }

    private func heard(_ n: [HeardNetwork]) {
        networks = n; networksAt = Date()
        guard let b = link.band, let p = try? plan(b) else { return }
        crowding = p.current
    }

    /// The link to the router, as measured: quick, even and not losing anything.
    var calm: Bool {
        guard let r = routerStats, r.received >= 20, let m = r.median, let v = r.jitter else { return false }
        return m < 10 && v < 6 && r.loss < 0.03
    }

    /// Returns a sentence when it declines or fails.
    @discardableResult func scan() async -> String? {
        guard !scanning else { return nil }
        if busyMbps > 8 { return "The connection is busy, and scanning would interrupt it. Try again when the transfer ends." }
        scanning = true
        defer { scanning = false }
        do {
            let n = try await Radio.scan(link: link)
            if n.isEmpty { return "Nothing was heard. Try again in a few seconds." }
            heard(n)
            return nil
        } catch { return "macOS refused the scan for now. Wait a few seconds and try again." }
    }

    func plan(_ b: Band, dfs: Bool = false) throws -> ChannelPlan {
        let mine: Any = link.band == b && link.channel != nil ? [link.channel!, link.width ?? 20] : NSNull()
        return try Core.sync("plan", ["networks": networks.map(\.json), "band": b.rawValue, "current": mine, "country": link.country ?? "", "allow_dfs": dfs, "calm": calm])
    }

    // MARK: Memory

    private func add(_ k: String, _ v: Double) { let p = pending[k] ?? (0, 0); pending[k] = (p.0 + v, p.1 + 1) }
    private func collect(_ b: Beat) {
        if let v = b.internet { add("internet", v) }
        if let v = b.router { add("router", v) }
        add("up", b.internet == nil ? 0 : 1)
        if let v = link.rssi { add("signal", v) }
        if let s = diagnosis?.score { add("score", Double(s)) }
        if Date().timeIntervalSince(lastFlush) >= (pace == .active ? 60 : 300) { flush() }
    }
    private func drain() -> [String: Any]? {
        lastFlush = Date()
        guard saved, !pending.isEmpty else { return nil }
        let t = Int(Date().timeIntervalSince1970) / 60 * 60
        let s = pending.map { ["series": $0.key, "t": t, "value": $0.value.0 / Double($0.value.1), "n": $0.value.1] as [String: Any] }
        pending = [:]
        return ["samples": s]
    }
    private func flush() { if let s = drain() { Task { try? await Core.run("samples_add", s) } } }
    private func flushNow() { if let s = drain() { try? Core.runSync("samples_add", s) } }

    /// For the self-check: one line per live fact.
    var facts: String {
        func f(_ l: Latency?) -> String { l.map { "\($0.median.map { String(format: "%.1f", $0) } ?? "-") ms, jitter \($0.jitter.map { String(format: "%.1f", $0) } ?? "-"), \($0.received)/\($0.sent)" } ?? "none" }
        return """
        link      ch \(link.channel ?? 0) / \(link.width ?? 0) MHz, \(link.rssi ?? 0) dBm, noise \(link.noise ?? 0), \(link.rate ?? 0) Mbps, \(link.generation ?? "?"), \(link.security ?? "?")
        router    \(f(routerStats))\(localBlocked ? " (local access blocked, using first-hop replies)" : "")
        provider  \(f(providerStats))
        internet  \(f(internetStats))
        names     \(f(dnsStats))
        verdict   \(diagnosis?.headline ?? "-") score \(diagnosis?.score.map(String.init) ?? "-")
        heard     \(networks.count) networks, own router \(networks.contains(where: \.own) ? "recognised" : "NOT recognised"), names \(names.granted ? "visible" : "hidden")
        """
    }

    func log(_ kind: String, _ text: String) {
        guard saved else { return }
        Task { try? await Core.run("event_add", ["t": Int(Date().timeIntervalSince1970), "kind": kind, "text": text]) }
    }

    private func noteOnline(_ up: Bool) {
        // Three misses in a row before calling it an outage, one answer to call it over.
        let down = history.count >= 3 && history.suffix(3).allSatisfy { $0.internet == nil }
        if down, wasOnline == true { wasOnline = false; log("down", "Internet stopped answering"); Alerts.outage(false) }
        else if up, wasOnline != true { if wasOnline == false { log("up", "Internet is back"); Alerts.outage(true) }; wasOnline = true }
    }

    /// Writes what is still in memory, so History is never behind.
    func saveNow() { flushNow() }

    func forgetEverything() async {
        pending = [:]
        try? await Core.run("erase")
    }
}

/// Rehearses faults in debug builds, so every state on screen can be checked without breaking a real network.
enum Faults {
    #if DEBUG
    static let name = ProcessInfo.processInfo.environment["HALCYON_FAULT"]
    static func apply(_ r: [ProbeReply]) -> [ProbeReply] {
        guard let name else { return r }
        func slow(_ p: ProbeReply, _ by: ClosedRange<Double>) -> ProbeReply { ProbeReply(ms: p.ms.map { $0 + Double.random(in: by) }, from: p.from, error: p.error) }
        let none = ProbeReply(ms: nil, from: nil, error: nil)
        switch name {
        case "provider_down": return r.enumerated().map { $0.offset < 3 ? none : $0.element }
        case "provider_slow": return r.enumerated().map { $0.offset < 3 ? (Double.random(in: 0...1) < 0.12 ? none : slow($0.element, 60...260)) : $0.element }
        // Bad Wi-Fi delays everything that crosses it by the same amount at the same moment.
        case "wifi_bad": let d = Double.random(in: 10...140); return Double.random(in: 0...1) < 0.1 ? r.map { _ in none } : r.map { slow($0, d...(d + 2)) }
        default: return r
        }
    }
    #else
    static func apply(_ r: [ProbeReply]) -> [ProbeReply] { r }
    #endif
}
