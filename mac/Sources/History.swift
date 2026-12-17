import AppKit
import SwiftUI

struct ProofRecord: Codable, Identifiable { let t: Int, title: String, kind: String, unit: String, report: Report; var id: String { "\(t)\(title)" } }
enum Proofs {
    static func save(title: String, kind: String, unit: String, report: Report) async {
        let p = ProofRecord(t: Int(Date().timeIntervalSince1970), title: title, kind: kind, unit: unit, report: report)
        if let d = try? JSONEncoder().encode(p), let o = try? JSONSerialization.jsonObject(with: d) { try? await Core.run("doc_put", ["kind": "proof", "id": "\(p.t)", "json": o]) }
    }
    static func all() async -> [ProofRecord] { ((try? await Core.call("docs", ["kind": "proof"])) ?? []).sorted { $0.t > $1.t } }
}
func when(_ t: Int) -> String { Date(timeIntervalSince1970: Double(t)).formatted(date: .abbreviated, time: .shortened) }

struct HistoryPage: View {
    @Environment(Monitor.self) private var m
    @State private var hours = 3
    @State private var data: [String: [Sample]] = [:]
    @State private var events: [Event] = []
    @State private var copied = false
    private var now: Int { Int(Date().timeIntervalSince1970) }

    var body: some View {
        Page(title: "History", lead: "Kept on this Mac only. Gaps mean Halcyon or the Mac was not running, not that all was well.") {
            HStack(spacing: 14) {
                Picker("Range", selection: $hours) { Text("3 hours").tag(3); Text("24 hours").tag(24); Text("7 days").tag(168); Text("30 days").tag(720) }.pickerStyle(.segmented).labelsHidden().frame(width: 330)
                Spacer()
                Button(copied ? "Copied" : "Copy report") { Task { await copy() } }.buttonStyle(Quiet()).help("Plain text you can send to your provider")
            }
            Card {
                HStack(spacing: 34) {
                    let up = data["up"] ?? [], n = up.reduce(0) { $0 + $1.n }
                    Figure(label: "Internet answered", value: n == 0 ? "–" : String(format: "%.2f", up.reduce(0) { $0 + $1.value * Double($1.n) } / Double(n) * 100), unit: "% of checks")
                    Figure(label: "Outages", value: "\(events.filter { $0.kind == "down" }.count)")
                    Figure(label: "Checks", value: n.formatted()); Spacer()
                }
            }
            chart("Delay to the internet", "internet", "ms", 0, nil)
            chart("Delay to your router", "router", "ms", 0, nil)
            chart("Signal", "signal", "dBm", -90, -30)
            if !events.isEmpty { Card { Heading("What happened"); ForEach(events.prefix(40)) { e in HStack(spacing: 10) { Image(systemName: icon(e.kind)).frame(width: 18).foregroundStyle(e.kind == "down" ? Ink.bad : Ink.soft); Text(e.text); Spacer(); Text(when(e.t)).foregroundStyle(Ink.soft) }.font(.body13) } } }
        }
        .task(id: hours) { while !Task.isCancelled { m.saveNow(); await load(); try? await Task.sleep(for: .seconds(60)) } }
    }
    private func icon(_ k: String) -> String { ["down": "wifi.slash", "up": "wifi", "channel": "arrow.left.arrow.right", "network": "point.3.connected.trianglepath.dotted", "device": "plus.circle"][k] ?? "circle" }
    private func load() async {
        var d: [String: [Sample]] = [:]
        for s in ["internet", "router", "signal", "up"] { d[s] = (try? await Core.call("samples", ["series": s, "from": now - hours * 3600, "to": now + 60, "points": 240])) ?? [] }
        data = d
        events = (try? await Core.call("events", ["from": now - hours * 3600, "limit": 200])) ?? []
    }
    private func chart(_ title: String, _ key: String, _ unit: String, _ low: Double, _ high: Double?) -> some View {
        let s = data[key] ?? [], top = high ?? max(20, (s.map(\.value).max() ?? 20) * 1.15), to = now
        return Card {
            HStack { Heading(title); Spacer(); if let l = s.last { Text("\(ms(abs(l.value)).withSign(l.value)) \(unit)").font(.body13).monospacedDigit().foregroundStyle(Ink.soft) } }
            if s.isEmpty { Note("Nothing recorded yet. The first points appear after a minute.").frame(height: 90, alignment: .center).frame(maxWidth: .infinity) } else {
                Trend(points: s.map { ($0.t, $0.value) }, from: to - hours * 3600, to: to, low: low, high: top, step: max(60, hours * 15)).frame(height: 100)
                    .overlay(alignment: .topLeading) { Note("\(Int(top)) \(unit)") }.accessibilityLabel("\(title), latest \(ms(s.last?.value)) \(unit)")
                HStack { Note(when(to - hours * 3600)); Spacer(); Note("Now") }
            }
        }
    }
    private func copy() async {
        let proofs = await Proofs.all(), d = m.diagnosis
        func l(_ n: String, _ x: Latency?) -> String { x.map { "\(n): \(ms($0.median)) ms typical, \(ms($0.p95)) ms slowest 5%, \(ms($0.jitter)) ms jitter, \($0.sent - $0.received) of \($0.sent) lost" } ?? "\(n): not measured" }
        let up = data["up"] ?? [], n = up.reduce(0) { $0 + $1.n }
        // No names, addresses or identifiers: this is meant to be sent to other people.
        let t = """
        Halcyon connection report, \(Date().formatted(date: .long, time: .shortened))

        \(d?.headline ?? "No verdict yet.") \(d?.detail ?? "")
        \(l("Router", m.routerStats))
        \(l("Provider", m.providerStats))
        \(l("Internet", m.internetStats))
        \(l("Name lookups", m.dnsStats))
        Wi-Fi: \(m.link.rssi.map { "\(Int($0)) dBm" } ?? "unknown"), channel \(m.link.channel.map(String.init) ?? "unknown"), \(m.link.width.map { "\($0) MHz" } ?? ""), \(m.link.generation ?? "")

        Last \(hours) hours: internet answered \(n == 0 ? "no checks recorded" : String(format: "%.2f%% of %d checks", up.reduce(0) { $0 + $1.value * Double($1.n) } / Double(n) * 100, n))
        Outages:
        \(events.filter { $0.kind == "down" || $0.kind == "up" }.prefix(30).map { "  \(when($0.t))  \($0.text)" }.joined(separator: "\n"))
        Tests:
        \(proofs.prefix(8).map { "  \(when($0.t))  \($0.title): \(ProofPage.word($0.report.verdict))" }.joined(separator: "\n"))
        """
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(t, forType: .string)
        withAnimation { copied = true }; try? await Task.sleep(for: .seconds(2)); withAnimation { copied = false }
    }
}
extension String { func withSign(_ v: Double) -> String { v < 0 ? "−" + self : self } }

struct ProofPage: View {
    @Environment(DNSSwitch.self) private var sw
    @State private var proofs: [ProofRecord] = []
    @State private var changes: [ChangeRecord] = []
    @State private var problem: String?
    static func word(_ v: String) -> String { ["better": "Better", "worse": "Worse", "no_real_difference": "No real difference", "not_sure": "Not proven"][v] ?? v }
    var body: some View {
        Page(title: "Proof", lead: "Every comparison and every change, with the numbers behind it. Old and new are measured in turns, so a busy evening cannot pass for an improvement.") {
            if let p = problem { Banner(symbol: "exclamationmark.triangle", color: Ink.fair, text: p) }
            SwitchCard()
            Card {
                Heading("Changes Halcyon made")
                if changes.isEmpty { Note("None. Halcyon never changes anything without asking you, and can put back everything it changed.") }
                ForEach(changes) { c in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) { Text("DNS to \(c.note)").font(.body13); Note("\(when(c.t))  ·  was \(c.before["dns"] ?? "?")") }
                        Spacer()
                        Text(["kept": "Kept", "undone": "Undone", "conflict": "Changed by someone else", "started": "In progress"][c.state] ?? c.state).font(.small).foregroundStyle(Ink.soft)
                        if c.state == "kept", c.id == changes.first(where: { $0.state == "kept" })?.id, !sw.busy { Button("Undo") { Task { problem = await sw.revert(c) ? nil : "The old setting could not be put back. Nothing was lost: it was \(c.before["dns"] ?? "automatic")."; await load() } }.buttonStyle(Quiet()) }
                    }
                }
            }
            Card {
                Heading("Comparisons")
                if proofs.isEmpty { Waiting(symbol: "checkmark.seal", title: "Proof, not promises", points: ["Old and new settings take turns, again and again", "The result is a range, with “no real difference” allowed to win", "DNS Lab and the AirDrop test save their results here"]) }
                ForEach(proofs) { p in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack { Text(p.title).font(.system(size: 13, weight: .medium)); Spacer(); Text(Self.word(p.report.verdict)).font(.small).foregroundStyle(p.report.verdict == "better" ? Ink.good : p.report.verdict == "worse" ? Ink.bad : Ink.soft) }
                        if let e = p.report.change { Interval(e: e, threshold: p.report.threshold).frame(height: 22) ; Note("\(p.kind): \(String(format: "%+.1f", e.effect)) \(p.unit), between \(String(format: "%+.1f and %+.1f", e.low, e.high)), \(Int(e.coverage * 100))% confidence, \(e.pairs) pairs, \(when(p.t))") }
                    }.padding(.vertical, 4)
                }
            }
        }.task { await load() }.onChange(of: sw.phase) { Task { await load() } }
    }
    private func load() async { proofs = await Proofs.all(); changes = (try? await Core.call("changes", ["open": false])) ?? [] }
}

/// The range the true difference lies in, against a band too small to notice.
struct Interval: View {
    let e: Effect, threshold: Double
    var body: some View {
        Canvas { c, s in
            let span = max(abs(e.low), abs(e.high), threshold * 2) * 1.15, x = { (v: Double) in s.width / 2 + CGFloat(v / span) * s.width / 2 }, y = s.height / 2
            c.fill(Path(CGRect(x: x(-threshold), y: 2, width: x(threshold) - x(-threshold), height: s.height - 4)), with: .color(Ink.line.opacity(0.7)))
            c.fill(Path(CGRect(x: x(0) - 0.5, y: 0, width: 1, height: s.height)), with: .color(Ink.soft))
            c.fill(Path(roundedRect: CGRect(x: x(e.low), y: y - 2, width: max(2, x(e.high) - x(e.low)), height: 4), cornerRadius: 2), with: .color(Ink.accent.opacity(0.5)))
            c.fill(Path(ellipseIn: CGRect(x: x(e.effect) - 4, y: y - 4, width: 8, height: 8)), with: .color(Ink.accent))
        }.accessibilityHidden(true)
    }
}
