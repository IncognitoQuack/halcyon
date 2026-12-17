import AppKit
import SwiftUI

struct Resolver: Identifiable, Equatable {
    let name: String, servers: [String], about: String
    var id: String { servers[0] }
    static let all: [Resolver] = [
        .init(name: "Cloudflare", servers: ["1.1.1.1", "1.0.0.1"], about: "No filtering"),
        .init(name: "Cloudflare Malware", servers: ["1.1.1.2", "1.0.0.2"], about: "Blocks malware"),
        .init(name: "Cloudflare Family", servers: ["1.1.1.3", "1.0.0.3"], about: "Blocks malware and adult sites"),
        .init(name: "Google", servers: ["8.8.8.8", "8.8.4.4"], about: "No filtering"),
        .init(name: "Quad9", servers: ["9.9.9.9", "149.112.112.112"], about: "Blocks malware"),
        .init(name: "Quad9 Unfiltered", servers: ["9.9.9.10", "149.112.112.10"], about: "No filtering"),
        .init(name: "OpenDNS", servers: ["208.67.222.222", "208.67.220.220"], about: "Blocks phishing"),
        .init(name: "OpenDNS Family", servers: ["208.67.222.123", "208.67.220.123"], about: "Blocks adult sites"),
        .init(name: "AdGuard", servers: ["94.140.14.14", "94.140.15.15"], about: "Blocks ads and trackers"),
        .init(name: "AdGuard Unfiltered", servers: ["94.140.14.140", "94.140.14.141"], about: "No filtering"),
        .init(name: "CleanBrowsing", servers: ["185.228.168.9", "185.228.169.9"], about: "Blocks malware"),
        .init(name: "ControlD", servers: ["76.76.2.0", "76.76.10.0"], about: "No filtering"),
        .init(name: "ControlD Malware", servers: ["76.76.2.1", "76.76.10.1"], about: "Blocks malware"),
        .init(name: "DNS.SB", servers: ["185.222.222.222", "45.11.45.11"], about: "No filtering"),
        .init(name: "Level3", servers: ["4.2.2.1", "4.2.2.2"], about: "No filtering"),
        .init(name: "Verisign", servers: ["64.6.64.6", "64.6.65.6"], about: "No filtering"),
        .init(name: "Comodo", servers: ["8.26.56.26", "8.20.247.20"], about: "Blocks malware"),
        .init(name: "Yandex", servers: ["77.88.8.8", "77.88.8.1"], about: "No filtering"),
    ]
}

@MainActor @Observable final class DNSLab {
    struct Row: Identifiable, Equatable {
        let resolver: Resolver
        var known: [Double] = [], fresh: [Double] = [], failed = 0
        var isCurrent = false
        var id: String { resolver.id }
        static func median(_ v: [Double]) -> Double? { let s = v.sorted(); return s.isEmpty ? nil : s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2 }
        var score: Double? { guard failed <= 2, let a = Row.median(known), let b = Row.median(fresh) else { return nil }; return (a + b) / 2 }
    }
    enum Phase: Equatable { case idle, heats(Int), final(Int), done, stopped(String) }

    private(set) var rows: [Row] = []
    private(set) var phase = Phase.idle
    private(set) var report: Report?
    private(set) var challenger: Resolver?
    private(set) var honesty: Honesty?
    @ObservationIgnored private var task: Task<Void, Never>?
    static let heats = 6, finals = 14
    static let popular = ["www.google.com", "www.youtube.com", "www.apple.com", "github.com", "www.wikipedia.org", "www.amazon.com", "www.microsoft.com", "www.netflix.com"]
    static func made() -> String { String((0..<16).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! }) + ".com" }

    var running: Bool { switch phase { case .heats, .final: true; default: false } }
    var progress: Double { switch phase { case .heats(let n): 0.7 * Double(n) / Double(Self.heats); case .final(let n): 0.7 + 0.3 * Double(n) / Double(Self.finals); case .done: 1; default: 0 } }

    func cancel() { task?.cancel(); task = nil; phase = .idle }

    func start(current: [String]) {
        guard !running else { return }
        report = nil; challenger = nil; honesty = nil
        rows = Resolver.all.map { Row(resolver: $0, isCurrent: !Set($0.servers).isDisjoint(with: current)) }
        if let c = current.first, !rows.contains(where: \.isCurrent) { rows.insert(Row(resolver: Resolver(name: "What you use now", servers: [c], about: "Set by your router or provider"), isCurrent: true), at: 0) }
        phase = .heats(0)
        task = Task { await self.run() }
    }

    private func ask(_ server: String, _ name: String) async -> Double? {
        let a: Answer? = try? await Core.call("resolve", ["server": server, "name": name, "timeout_ms": 1000])
        return a?.rcode == 0 || a?.rcode == 3 ? a?.ms : nil
    }
    /// One popular name and one nobody has cached, averaged: the mix a browser sees.
    private func turn(_ server: String, _ k: Int) async -> (Double, Double)? {
        guard let a = await ask(server, Self.popular[k % Self.popular.count]), let b = await ask(server, Self.made()) else { return nil }
        return (a, b)
    }

    private func run() async {
        for k in 0..<Self.heats {
            for id in rows.map(\.id).shuffled() {
                let r = await turn(id, k)
                if Task.isCancelled { return }
                guard let i = rows.firstIndex(where: { $0.id == id }) else { continue }
                if let r { rows[i].known.append(r.0); rows[i].fresh.append(r.1) } else { rows[i].failed += 1 }
            }
            withAnimation(.settle) { rows.sort { ($0.score ?? 1e9) < ($1.score ?? 1e9) }; phase = .heats(k + 1) }
            if k == 1, rows.allSatisfy({ $0.known.isEmpty }) {
                phase = .stopped("No DNS service answered directly. Security software or this network may be blocking it. Your normal lookups are measured on Overview and are not affected.")
                return
            }
        }
        guard let now = rows.first(where: \.isCurrent) else { phase = .done; return }
        honesty = try? await Core.call("dns_honesty", ["server": now.id, "timeout_ms": 1000])
        guard let best = rows.first(where: { !$0.isCurrent && $0.score != nil }) else { phase = .done; return }
        challenger = best.resolver
        // Judged on fresh rounds only. Reusing the heats would flatter whoever got lucky in them.
        phase = .final(0)
        var old: [Double] = [], new: [Double] = []
        for k in 0..<Self.finals {
            var a: Double?, b: Double?
            for arm in k % 2 == 0 ? ["A", "B"] : ["B", "A"] {
                let t = await turn(arm == "A" ? now.id : best.id, k)
                if Task.isCancelled { return }
                let v = t.map { ($0.0 + $0.1) / 2 } ?? 1000
                if arm == "A" { a = v } else { b = v }
            }
            old.append(a!); new.append(b!)
            phase = .final(k + 1)
        }
        report = try? await Core.call("judge", ["old": old, "new": new, "threshold": 3.0, "lower_is_better": true])
        if let r = report { await Proofs.save(title: "\(best.resolver.name) instead of \(now.resolver.name)", kind: "DNS lookup time", unit: "ms", report: r) }
        withAnimation(.settle) { phase = .done }
    }
}

/// Switches DNS the way a Mac changes screen resolution: it goes back by itself unless you say keep.
@MainActor @Observable final class DNSSwitch {
    enum Phase: Equatable { case idle, applying, testing, trial(Date), message(String, Bool) }
    private(set) var phase = Phase.idle
    private(set) var interrupted: ChangeRecord?
    @ObservationIgnored private var id: Int?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var wanted: [String] = []
    static let seconds = 40

    var busy: Bool { switch phase { case .applying, .testing, .trial: true; default: false } }
    private static func text(_ s: [String]) -> [String: String] { ["dns": s.isEmpty ? "automatic" : s.joined(separator: " ")] }
    static func list(_ s: [String: String]) -> [String] { let v = s["dns"] ?? "automatic"; return v == "automatic" ? [] : v.split(separator: " ").map(String.init) }

    /// After a crash or power cut: was a trial left half done?
    func checkInterrupted() async {
        guard let open: [ChangeRecord] = try? await Core.call("changes", ["open": true]) else { return }
        for c in open where c.target.hasPrefix("dns:") {
            let now = System.route()
            guard now.serviceName == String(c.target.dropFirst(4)) else { continue }
            if now.manualDNS == Self.list(c.before) { await finish(c.id, "undone") }
            else if now.manualDNS == Self.list(c.after) { interrupted = c }
            else { await finish(c.id, "conflict") }
        }
    }
    func settleInterrupted(keep: Bool) async {
        guard let c = interrupted else { return }
        if keep { await finish(c.id, "kept"); interrupted = nil; return }
        if await put(Self.list(c.before), on: String(c.target.dropFirst(4))) { await finish(c.id, "undone"); interrupted = nil }
    }
    private func finish(_ id: Int, _ s: String) async { try? await Core.run("change_finish", ["id": id, "state": s]) }

    /// Runs as the person first. macOS only asks for a password when this account needs it.
    private static func shell(_ script: String, check: @escaping () -> Bool) async -> Bool {
        _ = await System.run("/bin/sh", ["-c", script])
        for _ in 0..<15 { if check() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
        return await Admin.run(script, why: "Halcyon wants to change this Mac’s DNS servers.") && {
            for _ in 0..<20 { if check() { return true }; usleep(100_000) }
            return false
        }()
    }

    func begin(_ r: Resolver) async {
        let now = System.route()
        guard !busy, let service = now.serviceName, !now.isVPN else { phase = .message("This connection is managed by a VPN, so its DNS is left alone.", false); return }
        phase = .applying
        wanted = r.servers
        do {
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("halcyon-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            folder = f
            let script: String = try await Core.call("dns_script", ["service": service, "before": now.manualDNS, "after": r.servers, "signal": f.path, "seconds": Self.seconds + 5])
            id = try await Core.call("change_begin", ["t": Int(Date().timeIntervalSince1970), "target": "dns:\(service)", "before": Self.text(now.manualDNS), "after": Self.text(r.servers), "note": r.name])
            guard await Self.shell(script, check: { System.route().manualDNS == r.servers }) else {
                signal("undo"); await done("undone")
                phase = .message("Nothing was changed.", false); return
            }
        } catch { signal("undo"); if id != nil { await done("undone") }; phase = .message("Nothing was changed. \(error.localizedDescription)", false); return }
        let deadline = Date().addingTimeInterval(Double(Self.seconds))
        phase = .testing
        var good = 0
        for _ in 0..<5 { if let a: Answer = try? await Core.call("lookup", ["timeout_ms": 2000]), a.ms != nil { good += 1 } }
        guard good >= 4 else { await undo(because: "Lookups failed with \(r.name), so your old setting was put back."); return }
        phase = .trial(deadline)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            if case .trial(let d) = self?.phase, d == deadline { await self?.undo(because: "No answer, so your old setting was put back.") }
        }
    }
    private func signal(_ s: String) { if let f = folder { FileManager.default.createFile(atPath: f.appendingPathComponent(s).path, contents: nil) } }
    private func done(_ s: String) async { if let i = id { await finish(i, s) }; id = nil }

    func keep() async {
        guard case .trial = phase else { return }
        signal("keep")
        await done("kept")
        phase = .message("Kept. You can undo it any time from Proof.", true)
    }
    func undo(because: String = "Your old setting is back.") async {
        signal("undo")
        for _ in 0..<40 { if System.route().manualDNS != wanted { break }; try? await Task.sleep(for: .milliseconds(150)) }
        let back = System.route().manualDNS != wanted
        if back { await done("undone") }
        phase = .message(back ? because : "The old setting is still being put back. If it is not back in a minute, undo it from Proof.", back)
    }
    /// Undo something kept earlier.
    func put(_ servers: [String], on service: String) async -> Bool {
        guard let s: String = try? await Core.call("dns_plain", ["service": service, "to": servers]) else { return false }
        return await Self.shell(s, check: { System.route().manualDNS == servers })
    }
    func revert(_ c: ChangeRecord) async -> Bool {
        let ok = await put(Self.list(c.before), on: String(c.target.dropFirst(4)))
        if ok { await finish(c.id, "undone") }
        return ok
    }
    func clear() { if case .message = phase { phase = .idle } }
}

/// One administrator prompt, shown by macOS itself. Halcyon never sees the password.
enum Admin {
    static func run(_ script: String, why: String) async -> Bool {
        let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n") }
        let src = "do shell script \"\(esc(script))\" with prompt \"\(esc(why))\" with administrator privileges"
        return await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                var e: NSDictionary?
                NSAppleScript(source: src)?.executeAndReturnError(&e)
                c.resume(returning: e == nil)
            }
        }
    }
}

struct DNSPage: View {
    @Environment(Monitor.self) private var m
    @Environment(DNSLab.self) private var lab
    @Environment(DNSSwitch.self) private var sw

    var body: some View {
        Page(title: "DNS Lab", lead: "Every site starts with a name lookup. This races \(Resolver.all.count) public services against the one you use, then runs a fair final between the best one and yours.") {
            if let c = sw.interrupted {
                Card {
                    Heading("A DNS trial was interrupted")
                    Text("This Mac is still using \(c.note). Keep it, or go back to what you had?").font(.body13)
                    HStack { Button("Put it back") { Task { await sw.settleInterrupted(keep: false) } }.buttonStyle(Primary()); Button("Keep") { Task { await sw.settleInterrupted(keep: true) } }.buttonStyle(Quiet()) }
                }
            }
            HStack(spacing: 14) {
                if lab.running { Button("Stop") { lab.cancel() }.buttonStyle(Quiet()); ProgressView(value: lab.progress).frame(width: 220).animation(.settle, value: lab.progress) }
                else { Button(lab.rows.isEmpty ? "Start the race" : "Race again") { lab.start(current: m.route.dns) }.buttonStyle(Primary()).disabled(!m.online || !m.heavyAllowed || sw.busy) }
                Note(status)
                Spacer()
            }
            if case .stopped(let t) = lab.phase { Banner(symbol: "hand.raised", color: Ink.fair, text: t) }
            if let h = lab.honesty, h.conclusive, h.intercepted || h.rewrites_missing {
                Banner(symbol: "exclamationmark.triangle", color: Ink.bad, text: h.intercepted ? "Something on this network answers DNS questions meant for other servers. Switching service may have no effect." : "Your DNS gives an address for names that do not exist, usually to show adverts.")
            }
            if let r = lab.report, let c = lab.challenger { verdict(r, c) }
            SwitchCard()
            if !lab.rows.isEmpty { table } else { Waiting(symbol: "flag.checkered", title: "\(Resolver.all.count) services, one fair final", points: ["Each service answers known and brand-new names, in shuffled order", "The best one then meets yours in 14 fresh head-to-head pairs", "You are told to switch only if the gain is real"]) }
        }
    }
    private var status: String {
        switch lab.phase {
        case .heats(let n): "Round \(min(n + 1, DNSLab.heats)) of \(DNSLab.heats)"
        case .final(let n): "Final, \(n) of \(DNSLab.finals) pairs"
        case .done: "Finished"
        default: m.heavyAllowed ? "About 30 seconds and 60 KB" : "Paused while the Mac is saving power or hot"
        }
    }
    private func verdict(_ r: Report, _ c: Resolver) -> some View {
        Card {
            Text(r.verdict == "better" ? "\(c.name) is faster for you." : r.verdict == "worse" ? "What you have is faster." : r.verdict == "no_real_difference" ? "No difference you would notice." : "Too close to call.")
                .font(.display(24))
            if let e = r.change {
                Text("\(c.name) was \(ms(abs(e.effect))) ms \(e.effect < 0 ? "quicker" : "slower") per lookup in the final. The true figure is between \(span(e)), with \(Int(e.coverage * 100))% confidence over \(e.pairs) pairs.").font(.body13).foregroundStyle(Ink.soft).fixedSize(horizontal: false, vertical: true)
            }
            if r.verdict == "better" {
                HStack(spacing: 12) {
                    Button("Try \(c.name)") { Task { await sw.begin(c) } }.buttonStyle(Primary()).disabled(sw.busy)
                    Note("It goes back by itself after \(DNSSwitch.seconds) seconds unless you keep it. \(c.about).")
                }
            } else { Note("Halcyon suggests staying as you are.") }
        }
    }
    private func span(_ e: Effect) -> String {
        func side(_ v: Double) -> String { "\(ms(abs(v))) ms \(v < 0 ? "quicker" : "slower")" }
        return "\(side(e.low)) and \(side(e.high))"
    }
    private var table: some View {
        let top = lab.rows.compactMap(\.score).max() ?? 1
        return Card(pad: 8) {
            VStack(spacing: 0) {
                ForEach(lab.rows) { r in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) { Text(r.resolver.name).font(.system(size: 13, weight: .medium)); if r.isCurrent { Text("Yours").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.accent) } }
                            Note(r.resolver.about)
                        }.frame(width: 210, alignment: .leading)
                        GeometryReader { g in
                            Capsule().fill(r.isCurrent ? Ink.accent : Ink.accent.opacity(0.35)).frame(width: max(3, g.size.width * (r.score ?? 0) / top), height: 7).frame(maxHeight: .infinity)
                        }
                        Text(r.score.map { "\(ms($0)) ms" } ?? (r.failed > 2 ? "Unreliable" : "…")).font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.soft).frame(width: 74, alignment: .trailing)
                    }
                    .padding(.horizontal, 12).frame(height: 44).accessibilityElement(children: .combine)
                }
            }
        }
    }
}

struct SwitchCard: View {
    @Environment(DNSSwitch.self) private var sw
    var body: some View {
        switch sw.phase {
        case .idle: EmptyView()
        case .applying: Banner(symbol: "gearshape", text: "Changing DNS…")
        case .testing: Banner(symbol: "stethoscope", text: "Changed. Checking that lookups work…")
        case .trial(let end):
            Card {
                HStack(spacing: 18) {
                    TimelineView(.periodic(from: .now, by: 1)) { t in
                        let left = max(0, end.timeIntervalSince(t.date))
                        ZStack {
                            Circle().stroke(Ink.line, lineWidth: 4)
                            Circle().trim(from: 0, to: left / Double(DNSSwitch.seconds)).stroke(Ink.accent, style: .init(lineWidth: 4, lineCap: .round)).rotationEffect(.degrees(-90)).animation(.linear(duration: 1), value: left)
                            Text("\(Int(left.rounded(.up)))").font(.number(19))
                        }.frame(width: 54, height: 54)
                    }
                    VStack(alignment: .leading, spacing: 3) { Text("It works. Keep it?").font(.display(22)); Note("If you do nothing, your old setting returns, even if Halcyon quits.") }
                    Spacer()
                    Button("Undo") { Task { await sw.undo() } }.buttonStyle(Quiet())
                    Button("Keep") { Task { await sw.keep() } }.buttonStyle(Primary())
                }
            }
        case .message(let t, let ok): Banner(symbol: ok ? "checkmark.circle" : "arrow.uturn.backward", color: ok ? Ink.good : Ink.fair, text: t, action: ("OK", { sw.clear() }))
        }
    }
}
