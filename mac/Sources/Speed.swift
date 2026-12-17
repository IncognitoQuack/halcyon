import Network
import SwiftUI

struct SpeedRecord: Codable, Identifiable {
    let t: Int, down: Double, up: Double, idle: Double, loaded: Double
    let routerIdle: Double?, routerLoaded: Double?
    let grade: String, megabytes: Double
    var rssi: Double?
    var id: Int { t }
    var added: Double { max(0, loaded - idle) }
    /// Is the queue on the Wi-Fi side or past the router?
    var blame: String {
        guard added >= 30 else { return "The line stays responsive while it is busy." }
        guard let a = routerIdle, let b = routerLoaded else { return "The router did not answer, so the cause cannot be placed." }
        return (b - a) > added * 0.6 ? ((rssi ?? -100) > -60 ? "Most of the wait builds up on the Wi-Fi link itself. Your signal is already strong, so this is simply the Wi-Fi running full. A cable, or a router with a newer Wi-Fi generation, is what would change it." : "Most of the wait builds up on the Wi-Fi link itself. A stronger signal will help more than a faster plan.")
            : "The wait builds up past the Wi-Fi. If your router has smart queue management (SQM, or QoS with a speed limit), turn it on and set it a little below these speeds."
    }
    static func grade(_ added: Double) -> String { added < 5 ? "A+" : added < 30 ? "A" : added < 60 ? "B" : added < 200 ? "C" : added < 400 ? "D" : "F" }
}

/// Counts bytes from URLSession's own threads, and notices a server that says no.
private final class Meter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var moved: Int64 = 0, on = false, code: Int?
    var total: Int64 { lock.withLock { moved } }
    var refused: Int? { lock.withLock { code } }
    var loading: Bool { get { lock.withLock { on } } set { lock.withLock { on = newValue } } }
    func reset() { lock.withLock { moved = 0; on = true; code = nil } }
    private func add(_ n: Int64) { lock.withLock { moved += n } }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse) async -> URLSession.ResponseDisposition {
        if let c = (r as? HTTPURLResponse)?.statusCode, !(200..<300).contains(c) { lock.withLock { code = c }; return .cancel }
        return .allow
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { if dataTask.originalRequest?.httpMethod != "POST" { add(Int64(data.count)) } }
    func urlSession(_ s: URLSession, task: URLSessionTask, didSendBodyData n: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) { add(n) }
}

@MainActor @Observable final class SpeedTest {
    enum Phase: String { case idle = "", rest = "Measuring at rest", down = "Downloading", up = "Uploading", done = "Finished" }
    private(set) var phase = Phase.idle
    private(set) var rate = 0.0
    private(set) var curve: [Double] = []
    private(set) var result: SpeedRecord?
    private(set) var problem: String?
    private(set) var megabytes = 0.0
    @ObservationIgnored private let meter = Meter()
    @ObservationIgnored private var task: Task<Void, Never>?
    var running: Bool { [.rest, .down, .up].contains(phase) }
    /// Most data one test may use. A phone hotspot or a network marked Low Data Mode gets a small one.
    struct Budget { let down: Int64, up: Int64; static let full = Budget(down: 300_000_000, up: 180_000_000), small = Budget(down: 30_000_000, up: 15_000_000) }
    static func budget() async -> Budget {
        for await x in NWPathMonitor() { return x.isExpensive || x.isConstrained ? .small : .full }
        return .small
    }

    static func latest() async -> SpeedRecord? { await all().first }
    static func all() async -> [SpeedRecord] { ((try? await Core.call("docs", ["kind": "speed"])) ?? []).sorted { $0.t > $1.t } }

    #if DEBUG
    /// Invented numbers, to check the drawing. Never saved, never in a release build.
    private func rehearse() async {
        for p in [Phase.down, .up] {
            phase = p; curve = []
            for i in 0..<60 { rate = 420 * (1 - exp(-Double(i) / 5)) + Double.random(in: -18...18); curve.append(max(0, rate)); try? await Task.sleep(for: .milliseconds(200)); if Task.isCancelled { return } }
        }
        phase = .idle
    }
    #endif
    private var refusal: String {
        switch meter.refused {
        case 429: "The test server is turning down more tests from your connection for now, which happens after several in a short time. Nothing is wrong with your line. Try again in an hour."
        case let c?: "The test server answered with an error (\(c)). Nothing was measured."
        case nil: "The test server did not respond. Try again in a minute."
        }
    }
    func stop() { task?.cancel(); task = nil; phase = .idle; rate = 0 }
    func start(router: String?, rssi: Double? = nil) {
        guard !running else { return }
        result = nil; problem = nil; curve = []; megabytes = 0
        phase = .rest
        #if DEBUG
        if Faults.name == "speed_demo" { task = Task { await rehearse() }; return }
        #endif
        task = Task { await run(router, rssi) }
    }

    private struct Pings { var net: [Double] = [], router: [Double] = [] }
    /// Ten pings a second to both ends. Only replies that arrive while `going` holds are kept, so
    /// readings from an idle line can never water down the delay of a busy one.
    private func pings(_ router: String?, skip: Int, while going: @escaping @Sendable (Int) -> Bool) async -> Pings {
        @Sendable func one(_ ip: String) async -> [Double] {
            var all: [Double?] = [], round = 0
            while going(round), !Task.isCancelled {
                let r: [ProbeReply] = (try? await Core.call("burst", ["target": ["ip": ip], "count": 10, "interval_ms": 100, "timeout_ms": 1000])) ?? []
                if going(round), round >= skip { all += r.map(\.ms) }
                round += 1
            }
            // A lost packet under load waited at least this long as far as an app is concerned.
            return all.contains { $0 != nil } ? all.map { $0 ?? 1000 } : []
        }
        async let a = one(Monitor.hosts[0])
        async let b = router == nil ? [] : one(router!)
        return await Pings(net: a, router: b)
    }
    private func median(_ v: [Double]) -> Double? { DNSLab.Row.median(v) }

    /// Fills the line until the rate has settled, the time is up or the data budget is spent.
    private func load(up: Bool, seconds: Double, cap: Int64) async -> Double? {
        meter.reset()
        defer { meter.loading = false }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 6; cfg.requestCachePolicy = .reloadIgnoringLocalCacheData; cfg.timeoutIntervalForRequest = 8
        let s = URLSession(configuration: cfg, delegate: meter, delegateQueue: nil)
        defer { s.invalidateAndCancel() }
        let body = up ? Data((0..<(1 << 20)).map { _ in UInt8.random(in: 0...255) }) : Data()
        func launch() {
            if up {
                var q = URLRequest(url: URL(string: "https://speed.cloudflare.com/__up")!); q.httpMethod = "POST"
                var d = Data(); for _ in 0..<8 { d.append(body) }
                s.uploadTask(with: q, from: d).resume()
            } else { s.dataTask(with: URL(string: "https://speed.cloudflare.com/__down?bytes=50000000")!).resume() }
        }
        let streams = up ? 4 : 5
        for _ in 0..<streams { launch() }
        let t0 = Date()
        var marks: [(Double, Int64)] = []
        while Date().timeIntervalSince(t0) < seconds, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            let now = meter.total, at = Date().timeIntervalSince(t0)
            marks.append((at, now))
            if let p = marks.dropLast(3).last { rate = Double(now - p.1) * 8 / 1e6 / (at - p.0); curve.append(rate) }
            if now >= cap || meter.refused != nil { break }
            if at > 3.4, marks.count > 16 {
                let a = marks[marks.count - 17], b = marks[marks.count - 9]
                let before = Double(b.1 - a.1) / (b.0 - a.0), lately = Double(now - b.1) / (at - b.0)
                if abs(before - lately) < 0.04 * before { break }
            }
            let left = await s.allTasks.filter { $0.state == .running }.count
            if left < streams { for _ in left..<streams { launch() } }
        }
        megabytes += Double(meter.total) / 1e6
        // Skip the first quarter, while the connections are still speeding up.
        guard meter.refused == nil, let last = marks.last, last.1 > 0, let first = marks.first(where: { $0.0 >= min(2, last.0 * 0.25) }), last.0 > first.0 else { return nil }
        return Double(last.1 - first.1) * 8 / 1e6 / (last.0 - first.0)
    }

    private func run(_ router: String?, _ rssi: Double?) async {
        let budget = await Self.budget()
        let idle = await pings(router, skip: 0) { $0 < 3 }
        guard !Task.isCancelled else { return }
        guard let rest = median(idle.net) else { problem = "The internet did not answer, so there is nothing to test."; phase = .idle; return }
        let meter = self.meter
        let full: @Sendable (Int) -> Bool = { _ in meter.loading }
        func side(up: Bool) async -> (Double?, Pings) {
            meter.loading = true
            // Skip the first second, while the line is still filling.
            async let p = pings(router, skip: 1, while: full)
            let v = await load(up: up, seconds: 9, cap: up ? budget.up : budget.down)
            return (v, await p)
        }
        phase = .down; curve = []
        let (down, downPings) = await side(up: false)
        guard !Task.isCancelled else { return }
        guard let down else { problem = refusal; phase = .idle; rate = 0; return }
        phase = .up; curve = []
        let (up, upPings) = await side(up: true)
        guard !Task.isCancelled else { return }
        rate = 0
        guard let up else { problem = refusal; phase = .idle; return }
        guard let loaded = [median(downPings.net), median(upPings.net)].compactMap({ $0 }).max() else { problem = "The line was never busy long enough to time it. Try again."; phase = .idle; return }
        let rl = [median(downPings.router), median(upPings.router)].compactMap { $0 }.max()
        let r = SpeedRecord(t: Int(Date().timeIntervalSince1970), down: down, up: up, idle: rest, loaded: loaded, routerIdle: median(idle.router), routerLoaded: rl, grade: SpeedRecord.grade(max(0, loaded - rest)), megabytes: megabytes, rssi: rssi)
        if let d = try? JSONEncoder().encode(r), let o = try? JSONSerialization.jsonObject(with: d) { try? await Core.run("doc_put", ["kind": "speed", "id": "\(r.t)", "json": o]) }
        withAnimation(.settle) { result = r; phase = .done }
        // The test needed tens of megabytes; nobody else should have to live with that.
        malloc_zone_pressure_relief(nil, 0)
    }
}

struct SpeedPage: View {
    @Environment(Monitor.self) private var m
    @Environment(SpeedTest.self) private var t
    @State private var past: [SpeedRecord] = []
    @AppStorage("planMbps") private var plan = 0

    var body: some View {
        Page(title: "Speed", lead: "Not just how fast, but whether the line stays usable while it is busy. That is what ruins calls when someone starts a download.") {
            HStack(spacing: 14) {
                if t.running { Button("Stop") { t.stop() }.buttonStyle(Quiet()) } else { Button("Test now") { t.start(router: m.route.isVPN ? nil : m.route.router, rssi: m.link.rssi) }.buttonStyle(Primary()).disabled(!m.online || !m.heavyAllowed) }
                Note(t.running ? t.phase.rawValue : m.heavyAllowed ? "Takes about 20 seconds. Uses more data on faster lines, at most 480 MB, or 45 MB on a hotspot" : "Paused while the Mac is saving power or hot"); Spacer()
            }
            if let p = t.problem { Banner(symbol: "exclamationmark.triangle", color: Ink.fair, text: p) }
            if t.running {
                live
            } else if let r = t.result ?? past.first { card(r) }
            if !t.running && t.result == nil && past.isEmpty { Waiting(symbol: "gauge.with.needle", title: "How fast, and how steady under load", points: ["Download and upload speed", "How much delay grows while the line is busy", "Whether the wait builds up in your Wi-Fi or past it"]) }
            if past.count > 1 { history }
        }
        .task(id: t.phase) { if !t.running { past = await SpeedTest.all() } }
    }
    private var live: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(0xFBF3E4, 0x16242B), Color(0xE4EFEF, 0x12343F)], startPoint: .top, endPoint: .bottom)
            Flow(values: t.curve).padding(.top, 110)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) { ForEach([SpeedTest.Phase.rest, .down, .up], id: \.self) { p in
                    let now = p == t.phase
                    Text(p == .rest ? "At rest" : p == .down ? "Download" : "Upload").font(.system(size: 12, weight: now ? .semibold : .regular)).foregroundStyle(now ? Ink.text : Ink.soft)
                        .padding(.horizontal, 11).padding(.vertical, 5).background(Ink.text.opacity(now ? 0.09 : 0), in: Capsule())
                } }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(t.phase == .rest ? "–" : String(format: "%.0f", t.rate)).font(.number(72)).foregroundStyle(Ink.text).monospacedDigit().contentTransition(.numericText()).animation(.easeOut(duration: 0.18), value: Int(t.rate))
                    Text(t.phase == .rest ? "Timing the quiet line first" : "Mbps").font(.system(size: 15)).foregroundStyle(Ink.soft)
                }.accessibilityElement(children: .combine)
            }.padding(24)
        }
        .frame(height: 300).clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous)).overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Ink.text.opacity(0.07)))
        .animation(.settle, value: t.phase)
    }
    private func card(_ r: SpeedRecord) -> some View {
        Card {
            HStack(alignment: .top, spacing: 34) {
                VStack(alignment: .leading, spacing: 0) { Text(r.grade).font(.display(64)).foregroundStyle(r.added < 30 ? Ink.good : r.added < 60 ? Ink.fair : Ink.bad); Note("Under load") }
                Figure(label: "Download", value: String(format: "%.0f", r.down), unit: "Mbps", size: 34)
                Figure(label: "Upload", value: String(format: "%.0f", r.up), unit: "Mbps", size: 34)
                Figure(label: "Delay at rest", value: ms(r.idle), unit: "ms", size: 34)
                Figure(label: "Delay when busy", value: ms(r.loaded), unit: "ms", size: 34)
                Spacer(minLength: 0)
            }
            Text(r.blame).font(.body13).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text("My plan promises").font(.body13); TextField("0", value: $plan, format: .number).textFieldStyle(.roundedBorder).frame(width: 64); Text("Mbps").font(.body13)
                if plan > 0 { Text("You got \(Int((r.down / Double(plan) * 100).rounded()))%.").font(.body13).foregroundStyle(r.down >= Double(plan) * 0.8 ? Ink.good : Ink.fair) }
            }
            Note("The grade is the extra delay under load: A+ under 5 ms, A under 30, B under 60, C under 200, D under 400. Measured \(Date(timeIntervalSince1970: Double(r.t)).formatted(date: .abbreviated, time: .shortened)) with Cloudflare’s test servers, using \(Int(r.megabytes)) MB.")
        }
    }
    private var history: some View {
        Card { Heading("Earlier tests"); ForEach(past.prefix(12)) { r in HStack { Text(Date(timeIntervalSince1970: Double(r.t)).formatted(date: .abbreviated, time: .shortened)); Spacer(); Text("\(Int(r.down)) down  ·  \(Int(r.up)) up  ·  \(r.grade)").monospacedDigit() }.font(.body13).foregroundStyle(Ink.soft) } }
    }
}

/// The line filling up, as it happens.
struct Flow: View {
    let values: [Double]
    var body: some View {
        Canvas { c, s in
            guard values.count > 1 else { return }
            let top = max(10, (values.max() ?? 10) * 1.12), n = max(values.count - 1, 24)
            let p = values.enumerated().map { CGPoint(x: (s.width - 28) * CGFloat($0.offset) / CGFloat(n), y: s.height * (1 - CGFloat($0.element / top))) }
            let line = Path(WaterPlot.Plot.curve(p)), end = p.last!
            var body = line
            body.addLine(to: .init(x: end.x, y: s.height)); body.addLine(to: .init(x: 0, y: s.height)); body.closeSubpath()
            c.fill(body, with: .linearGradient(Gradient(colors: [Ink.accent.opacity(0.45), Ink.accent.opacity(0.08)]), startPoint: .zero, endPoint: .init(x: 0, y: s.height)))
            for (w, o) in [(14.0, 0.06), (8.0, 0.12)] { c.stroke(line, with: .color(Ink.crest.opacity(o)), style: .init(lineWidth: w, lineCap: .round, lineJoin: .round)) }
            c.stroke(line, with: .linearGradient(Gradient(colors: [Ink.crest.opacity(0.35), Ink.crest]), startPoint: .zero, endPoint: .init(x: end.x, y: 0)), style: .init(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
            c.fill(Path(ellipseIn: .init(x: end.x - 10, y: end.y - 10, width: 20, height: 20)), with: .color(Ink.crest.opacity(0.25)))
            c.fill(Path(ellipseIn: .init(x: end.x - 4.5, y: end.y - 4.5, width: 9, height: 9)), with: .color(Ink.crest))
        }.accessibilityHidden(true)
    }
}
