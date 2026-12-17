import Darwin
import SwiftUI

enum AirDrop {
    /// Is the AirDrop radio interface switched on? Read from the kernel, never assumed.
    static func isUp() -> Bool? {
        let s = socket(AF_INET, SOCK_DGRAM, 0); defer { close(s) }
        var p: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&p) == 0 else { return nil }
        defer { freeifaddrs(p) }
        var c = p
        while let i = c { if String(cString: i.pointee.ifa_name) == "awdl0" { return i.pointee.ifa_flags & UInt32(IFF_UP) != 0 }; c = i.pointee.ifa_next }
        return nil
    }
    static func packets() -> Double { Double(System.counters()["awdl0"]?.packets ?? 0) }
}

@MainActor @Observable final class StutterTest {
    enum Phase: Equatable { case idle, listening, asking, trial, done }
    private(set) var phase = Phase.idle
    private(set) var dots: [Double?] = []
    private(set) var result: StutterResult?
    private(set) var report: Report?
    private(set) var message: String?
    private(set) var total = 300
    private(set) var started = Date()
    private(set) var pausedUntil: Date?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var folder: URL?
    var running: Bool { phase == .listening || phase == .trial || phase == .asking }
    static let pairs = 8, block = 6

    private func follow() -> Task<Void, Never> {
        Task { while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            guard let l: [[Double]] = try? await Core.call("burst_live") else { continue }
            var d = [Double?](repeating: nil, count: (l.map { Int($0[0]) }.max() ?? -1) + 1)
            for x in l { d[Int(x[0])] = x[1] }
            dots = d
        } }
    }
    /// Ten pings a second to the router, with what the AirDrop radio was doing at each moment.
    private func listen(_ ip: String, _ count: Int) async -> (pings: [Double?], radio: [(up: Bool?, packets: Double)]) {
        total = count; dots = []; started = Date()
        let f = follow()
        async let replies: [ProbeReply] = (try? await Core.call("burst", ["target": ["ip": ip], "count": count, "interval_ms": 100, "timeout_ms": 1000])) ?? []
        var radio: [(Bool?, Double)] = [], last = AirDrop.packets(), clock = ContinuousClock.now
        for _ in 0..<count {
            clock += .milliseconds(100)
            try? await Task.sleep(until: clock, tolerance: .milliseconds(5))
            if Task.isCancelled { break }
            let p = AirDrop.packets(); radio.append((AirDrop.isUp(), max(0, p - last))); last = p
        }
        let r = await replies
        f.cancel()
        dots = r.map(\.ms)
        return (r.map(\.ms), radio.map { (up: $0.0, packets: $0.1) })
    }

    func start(router: String) {
        guard !running else { return }
        result = nil; report = nil; message = nil; phase = .listening
        task = Task {
            let x = await listen(router, 300)
            guard !Task.isCancelled, x.radio.count == x.pings.count else { if phase == .listening { phase = .idle }; return }
            result = try? await Core.call("stutter", ["samples": j(x.pings), "interval_s": 0.1, "airdrop": x.radio.map(\.packets)])
            withAnimation(.settle) { phase = .done }
        }
    }
    func stop() { signal("undo"); task?.cancel(); task = nil; phase = .idle }
    private func signal(_ s: String) { if let f = folder { FileManager.default.createFile(atPath: f.appendingPathComponent(s).path, contents: nil) } }
    private func fresh() throws -> String {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("halcyon-air-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        folder = f
        return f.path
    }

    /// Switches the AirDrop radio off and on in alternating blocks and compares.
    func prove(router: String) {
        guard !running else { return }
        report = nil; message = nil; phase = .asking
        task = Task {
            guard let path = try? fresh(), let s: String = try? await Core.call("airdrop_trial", ["pairs": Self.pairs, "seconds": Self.block, "signal": path]),
                  await Admin.run(s, why: "Halcyon wants to switch AirDrop’s radio off and on for two minutes, to test whether it causes lag.") else { phase = .done; message = "The test did not start. Nothing was changed."; return }
            phase = .trial
            let x = await listen(router, Self.pairs * 2 * Self.block * 10 + 30)
            guard !Task.isCancelled else { return }
            // Use what the radio really did, not what it was told.
            var blocks: [(up: Bool, values: [Double])] = []
            for (i, r) in x.radio.enumerated() where i < x.pings.count {
                guard let up = r.up else { continue }
                let v = min(x.pings[i] ?? 300, 300)
                if blocks.last?.up == up { blocks[blocks.count - 1].values.append(v) } else { blocks.append((up, [v])) }
            }
            let solid = blocks.filter { $0.values.count >= 30 }.map { b in (b.up, b.values.dropFirst(10).reduce(0, +) / Double(b.values.count - 10)) }
            var on: [Double] = [], off: [Double] = [], i = 0
            // Neighbouring blocks form a pair. A double-length block splits naturally between two pairs.
            while i + 1 < solid.count { if solid[i].0 != solid[i + 1].0 { let (a, b) = solid[i].0 ? (solid[i].1, solid[i + 1].1) : (solid[i + 1].1, solid[i].1); on.append(a); off.append(b) }; i += 1 }
            if on.count < 6 { message = "macOS did not keep the radio off for long enough to compare. No conclusion." }
            else if let r: Report = try? await Core.call("judge", ["old": on, "new": off, "threshold": 1.0, "lower_is_better": true]) {
                report = r
                await Proofs.save(title: "AirDrop’s radio off instead of on", kind: "Average delay to the router", unit: "ms", report: r)
            }
            withAnimation(.settle) { phase = .done }
        }
    }

    func pause(minutes: Int) async {
        guard let path = try? fresh(), let s: String = try? await Core.call("airdrop_session", ["minutes": minutes, "pid": Int(getpid()), "signal": path]),
              await Admin.run(s, why: "Halcyon wants to pause AirDrop’s radio. It comes back by itself.") else { message = "Nothing was changed."; return }
        pausedUntil = Date().addingTimeInterval(Double(minutes) * 60)
        Task { try? await Task.sleep(for: .seconds(Double(minutes) * 60)); pausedUntil = nil }
    }
    func resume() { signal("undo"); pausedUntil = nil }
}

struct StutterPage: View {
    @Environment(Monitor.self) private var m
    @Environment(StutterTest.self) private var t
    private var ready: Bool { m.route.router != nil && !m.route.isVPN && m.heavyAllowed }

    var body: some View {
        Page(title: "Stutter Test", lead: "Short freezes in games and calls rarely show up in a speed test. This listens to your Wi-Fi ten times a second and looks for a pattern behind them.") {
            if let u = t.pausedUntil { Banner(symbol: "pause.circle", text: "AirDrop, AirPlay and Sidecar are paused until \(u.formatted(date: .omitted, time: .shortened)), or until you quit Halcyon.", action: ("Turn back on", { t.resume() })) }
            HStack(spacing: 14) {
                if t.running { Button("Stop") { t.stop() }.buttonStyle(Quiet()) } else { Button("Listen for 30 seconds") { t.start(router: m.route.router!) }.buttonStyle(Primary()).disabled(!ready) }
                Note(t.phase == .trial ? "Switching AirDrop’s radio off and on. Takes about 100 seconds." : t.phase == .asking ? "Waiting for your permission" : ready ? "Uses about 11 KB" : "Needs a direct Wi-Fi connection"); Spacer()
            }
            if !t.dots.isEmpty { Card { Dots(values: t.dots, total: t.total, limit: t.result?.threshold).frame(height: 150); Note("Each dot is one reply from your router. Higher is slower. Red lines are lost.") } }
            if let r = t.result, t.phase == .done {
                Card {
                    Text(r.headline).font(.display(26)).fixedSize(horizontal: false, vertical: true)
                    Text(r.detail).font(.body13).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 30) {
                        Figure(label: "Typical", value: ms(r.latency.median), unit: "ms"); Figure(label: "Slowest 5%", value: ms(r.latency.p95), unit: "ms"); Figure(label: "Worst", value: ms(r.latency.max), unit: "ms")
                        Figure(label: "Stutters", value: "\(r.spikes)"); Spacer()
                    }
                    Note("A stutter is a reply slower than \(ms(r.threshold)) ms here, or none at all.")
                }
            }
            if let msg = t.message { Banner(text: msg) }
            if let r = t.report { proof(r) }
            Card {
                Heading("Is AirDrop to blame?")
                Text("AirDrop, AirPlay and Sidecar share your Wi-Fi radio and can pull it away for a moment. Halcyon can prove whether that hurts you, by switching that radio off and on eight times and comparing.").font(.body13).fixedSize(horizontal: false, vertical: true)
                if let c = m.link.channel, [6, 44, 149].contains(c) { Note("You are on channel \(c), one of the channels AirDrop itself uses. The effect is usually smaller here.") }
                HStack(spacing: 12) {
                    Button("Prove it") { t.prove(router: m.route.router!) }.buttonStyle(Quiet()).disabled(!ready || t.running || t.pausedUntil != nil)
                    Note("Asks for your password once. AirDrop stops working during the test and returns after it.")
                }
            }
        }
    }
    private func proof(_ r: Report) -> some View {
        Card {
            Text(r.verdict == "better" ? "Yes. Your Wi-Fi is smoother without it." : r.verdict == "not_sure" ? "Not proven either way." : "No. AirDrop is not your problem.").font(.display(26))
            if let e = r.change { Text("Average delay \(ms(r.old)) ms with it on, \(ms(r.new)) ms with it off. The difference is \(String(format: "%+.1f", e.effect)) ms, and lies between \(String(format: "%+.1f and %+.1f", e.low, e.high)) ms with \(Int(e.coverage * 100))% confidence.").font(.body13).fixedSize(horizontal: false, vertical: true) }
            if r.verdict == "better" { HStack { Button("Pause AirDrop for 2 hours") { Task { await t.pause(minutes: 120) } }.buttonStyle(Primary()); Note("It comes back by itself, or when you quit Halcyon.") } }
        }
    }
}

struct Dots: View {
    let values: [Double?], total: Int, limit: Double?
    var body: some View {
        Canvas { c, s in
            let w = s.width / CGFloat(max(total, 1))
            if let l = limit { let y = s.height - 6 - Shore.level(l) * (s.height - 12); var p = Path(); p.move(to: .init(x: 0, y: y)); p.addLine(to: .init(x: s.width, y: y)); c.stroke(p, with: .color(Ink.fair.opacity(0.7)), style: .init(lineWidth: 1, dash: [3, 4])) }
            for (i, v) in values.enumerated() {
                let x = (CGFloat(i) + 0.5) * w
                // The newest few may still be on their way.
                guard let v else { if i < values.count - 10 || values.count >= total { c.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: s.height)), with: .color(Ink.bad.opacity(0.5))) }; continue }
                let y = s.height - 6 - Shore.level(v) * (s.height - 12), hot = limit.map { v > $0 } ?? false, r: CGFloat = hot ? 3 : 1.8
                c.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)), with: .color(hot ? Ink.fair : Ink.accent))
            }
        }.accessibilityLabel("\(values.count) replies from your router")
    }
}
