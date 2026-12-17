import SwiftUI

struct ChannelsPage: View {
    @Environment(Monitor.self) private var m
    @State private var band: Band?
    @State private var radar = false
    @State private var problem: String?
    @State private var trial = ChannelTrial()
    @State private var grown = false
    private var shown: Band { band ?? m.link.band ?? .b5 }

    var body: some View {
        Page(title: "Channels", lead: "Which channels your neighbours fill, seen from where you sit. Halcyon suggests a move only when it would clearly help.") {
            HStack(spacing: 14) {
                Picker("Band", selection: Binding(get: { shown }, set: { band = $0 })) { ForEach([Band.b24, .b5, .b6], id: \.self) { Text("\($0.rawValue) GHz").tag($0) } }.pickerStyle(.segmented).labelsHidden().frame(width: 230)
                Button(m.scanning ? "Scanning…" : "Scan now") { Task { problem = await m.scan() } }.buttonStyle(Quiet()).disabled(m.scanning || !m.link.on)
                Note("A scan interrupts Wi-Fi for about 3 seconds."); Spacer()
            }
            if let p = problem { Banner(symbol: "hand.raised", color: Ink.fair, text: p, action: ("OK", { problem = nil })) }
            if let p = try? m.plan(shown, dfs: radar) { plan(p) } else { Banner(text: "Channel advice is not available yet.") }
            TrialCard(trial: trial)
        }
        .onAppear { withAnimation(.spring(response: 0.7, dampingFraction: 0.8).delay(0.2)) { grown = true } }
        .onChange(of: m.link.channel) { _, c in if let c { trial.channelChanged(to: c, m) } }
        .onDisappear { if trial.phase != .waiting { trial.cancel() } }
    }
    private func plan(_ p: ChannelPlan) -> some View {
        Group {
            Card {
                Text(p.suggestion.map { "Try channel \($0)." } ?? (p.current == nil ? "You are not on this band." : "Stay where you are.")).font(.display(26))
                Text(p.reason).font(.body13).foregroundStyle(Ink.soft).fixedSize(horizontal: false, vertical: true)
                if p.suggestion != nil { Button("Test the move") { trial.begin(m) }.buttonStyle(Primary()).disabled(trial.phase != .idle && trial.phase != .done) }
            }
            Card {
                HStack { Heading("Who is where"); Spacer(); Note("Hover to pick one out") }
                Spectrum(networks: m.networks.filter { $0.band == shown }, band: shown).frame(height: 210)
            }
            Card {
                HStack { Heading("Competition on each channel"); Spacer(); Toggle("Consider radar channels", isOn: $radar).toggleStyle(.switch).controlSize(.mini).font(.small).opacity(shown == .b5 ? 1 : 0) }
                let top = max(1, p.options.map(\.crowding).max() ?? 1)
                HStack(alignment: .bottom, spacing: 10) {
                    ForEach(p.options) { o in
                        VStack(spacing: 6) {
                            Text(String(format: "%.1f", o.crowding)).font(.small).monospacedDigit().foregroundStyle(Ink.soft)
                            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(o.current ? Ink.accent : Ink.accent.opacity(0.3)).frame(height: grown ? 4 + 130 * o.crowding / top : 4)
                            Text("\(o.channel)").font(.system(size: 12, weight: o.current ? .semibold : .regular)).monospacedDigit()
                            Text(o.current ? "Yours" : o.dfs ? "Radar" : " ").font(.system(size: 10)).foregroundStyle(o.current ? Ink.accent : Ink.soft)
                        }
                        .frame(maxWidth: 70).accessibilityElement(children: .ignore).accessibilityLabel("Channel \(o.channel), competition \(String(format: "%.1f", o.crowding))\(o.current ? ", your channel" : "")")
                        .opacity(o.dfs && !radar && !o.current ? 0.4 : 1)
                        .help("\(o.heard) networks overlap this channel")
                    }
                    Spacer(minLength: 0)
                }.frame(height: 190, alignment: .bottom).animation(.settle, value: p.options.map(\.crowding))
                Note("1.0 is like one strong neighbour sharing the channel. Counted from \(p.radios) nearby radios\(m.networksAt.map { ", heard \($0.formatted(date: .omitted, time: .shortened))" } ?? ""). It cannot see microwaves or how busy each neighbour is.\(p.country_known ? " Channels follow the rules for \(Locale.current.localizedString(forRegionCode: m.link.country ?? "") ?? m.link.country ?? "")\(m.link.countryIsRegion ? ", from this Mac’s region setting" : "")." : " Your country is unknown, so only channels open almost everywhere are compared.")")
                if radar { Note("Radar channels are often quiet, but the router must leave at once if it detects radar, and it listens for a minute or more before using one.") }
            }
        }
    }
}

/// Every network as a hill: as wide as its channel, as tall as its signal.
struct Spectrum: View {
    @Environment(Monitor.self) private var m
    let networks: [HeardNetwork], band: Band
    @State private var up: CGFloat = 0
    @State private var mouse: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var still
    private var range: (Double, Double) { switch band { case .b24: (2397, 2487); case .b5: (5160, 5900); case .b6: (5935, 6435) } }
    private func span(_ n: HeardNetwork) -> (Double, Double) {
        let c = centre(n.channel), w = Double(max(n.width, 20))
        if band == .b24 { return n.width <= 20 ? (c - 10, c + 10) : n.channel <= 7 ? (c - 10, c + 30) : (c - 30, c + 10) }
        if n.width <= 20 { return (c - 10, c + 10) }
        let base: Double = band == .b6 ? 5945 : n.channel >= 149 ? 5735 : n.channel >= 100 ? 5490 : 5170, k = ((c - 10 - base) / w).rounded(.down)
        return (base + k * w, base + (k + 1) * w)
    }
    private func centre(_ ch: Int) -> Double { band == .b24 ? (ch == 14 ? 2484 : 2407 + 5 * Double(ch)) : (band == .b5 ? 5000 : 5950) + 5 * Double(ch) }
    private var ticks: [Int] { switch band { case .b24: [1, 6, 11]; case .b5: [36, 52, 100, 116, 132, 149, 165]; case .b6: [5, 21, 37, 53, 69, 85] } }

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height - 20
            let x = { (f: Double) in CGFloat((f - range.0) / (range.1 - range.0)) * w }, top = { (r: Double) in h - CGFloat(((r + 98) / 68).clamped(0.03, 1)) * (h - 26) }
            let order = networks.sorted { ($0.own ? 1 : 0, -$0.rssi) < ($1.own ? 1 : 0, -$1.rssi) }
            let hit = mouse.flatMap { p in order.filter { let s = span($0); return x(s.0) <= p.x && p.x <= x(s.1) }.min { abs(top($0.rssi) - p.y) < abs(top($1.rssi) - p.y) } }
            ZStack(alignment: .topLeading) {
                ForEach([-50.0, -70, -90], id: \.self) { r in Rectangle().fill(Ink.line.opacity(0.6)).frame(height: 1).offset(y: top(r)); Text("\(Int(r))").font(.system(size: 9)).foregroundStyle(Ink.soft).offset(y: top(r) - 12) }
                ForEach(ticks, id: \.self) { t in Text("\(t)").font(.system(size: 10)).monospacedDigit().foregroundStyle(Ink.soft).position(x: x(centre(t)), y: h + 12) }
                ZStack { ForEach(order) { n in
                    let s = span(n), on = n.own || n.id == hit?.id, c = n.own ? Ink.accent : on ? Ink.fair : Ink.soft
                    Hill(a: x(s.0), b: x(s.1), top: top(n.rssi), base: h).fill(LinearGradient(colors: [c.opacity(on ? 0.42 : 0.13), c.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    Hill(a: x(s.0), b: x(s.1), top: top(n.rssi), base: h).stroke(c.opacity(on ? 1 : 0.38), lineWidth: on ? 2 : 1).shadow(color: n.own ? Ink.accent.opacity(0.6) : .clear, radius: 6)
                } }.frame(height: h).scaleEffect(y: still ? 1 : up, anchor: .bottom).frame(height: h, alignment: .top)
                if let n = hit ?? order.last(where: \.own) {
                    let s = span(n)
                    Text("\(n.own ? "Yours" : n.name ?? (m.names.granted ? "Hidden network" : "Name not shown"))  \(Int(n.rssi)) dBm").font(.system(size: 11, weight: .medium)).monospacedDigit().padding(.horizontal, 9).padding(.vertical, 4).background(.regularMaterial, in: Capsule()).fixedSize()
                        .position(x: ((x(s.0) + x(s.1)) / 2).clamped(70, w - 70), y: max(12, top(n.rssi) - 14)).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle()).onContinuousHover { if case .active(let p) = $0 { mouse = p } else { mouse = nil } }
            .onAppear { withAnimation(.spring(response: 0.8, dampingFraction: 0.78).delay(0.15)) { up = 1 } }
        }
        .accessibilityElement().accessibilityLabel("\(networks.count) networks on this band, strongest \(Int(networks.map(\.rssi).max() ?? 0)) dBm")
    }
    struct Hill: Shape {
        var a: CGFloat, b: CGFloat, top: CGFloat, base: CGFloat
        func path(in _: CGRect) -> Path {
            let e = (b - a) * 0.22; var p = Path()
            p.move(to: .init(x: a, y: base)); p.addCurve(to: .init(x: a + e, y: top), control1: .init(x: a + e * 0.35, y: base), control2: .init(x: a + e * 0.4, y: top))
            p.addLine(to: .init(x: b - e, y: top)); p.addCurve(to: .init(x: b, y: base), control1: .init(x: b - e * 0.4, y: top), control2: .init(x: b - e * 0.35, y: base))
            return p
        }
    }
}

/// You change the channel on the router; Halcyon notices by itself and compares the two.
@MainActor @Observable final class ChannelTrial {
    enum Phase: Equatable { case idle, before, waiting, settling, after, done }
    private(set) var phase = Phase.idle
    private(set) var old: Latency?
    private(set) var new: Latency?
    private(set) var from = 0
    private(set) var to = 0
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    func cancel() { task?.cancel(); phase = .idle }

    private func record(_ m: Monitor) async -> Latency? {
        guard let r = m.route.router, let x: [ProbeReply] = try? await Core.call("burst", ["target": ["ip": r], "count": 300, "interval_ms": 200, "timeout_ms": 1000]) else { return nil }
        let l: Latency? = try? await Core.call("latency", ["samples": j(x.map(\.ms))])
        return l.flatMap { $0.received > 100 ? $0 : nil }
    }
    func begin(_ m: Monitor) {
        old = nil; new = nil; problem = nil; from = m.link.channel ?? 0; phase = .before
        task = Task {
            let l = await record(m)
            guard !Task.isCancelled else { return }
            guard let l else { problem = "Your router does not answer often enough to compare."; phase = .idle; return }
            old = l; phase = .waiting
        }
    }
    func channelChanged(to c: Int, _ m: Monitor) {
        guard phase == .waiting, c != from else { return }
        to = c; phase = .settling
        task = Task {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            phase = .after
            let l = await record(m)
            guard !Task.isCancelled else { return }
            new = l; phase = .done
            if l == nil { problem = "The second reading failed, so there is nothing to compare." }
        }
    }
}

struct TrialCard: View {
    @Environment(Monitor.self) private var m
    let trial: ChannelTrial
    var body: some View {
        if let p = trial.problem { Banner(symbol: "exclamationmark.triangle", color: Ink.fair, text: p) }
        if trial.phase != .idle {
            Card {
                switch trial.phase {
                case .before: Heading("Reading how channel \(trial.from) behaves"); ProgressView().controlSize(.small); Note("One minute. Keep the Mac where it is.")
                case .waiting:
                    Heading("Now change the channel on your router")
                    Text("Sign in to your router, open its Wireless settings, choose the new channel and save. The Wi-Fi will drop for a few seconds. Halcyon notices the move by itself.").font(.body13).fixedSize(horizontal: false, vertical: true)
                    HStack { if let r = m.route.router, let u = URL(string: "http://\(r)") { SwiftUI.Link("Open router page", destination: u).buttonStyle(Quiet()) }; Button("Cancel") { trial.cancel() }.buttonStyle(Quiet()) }
                case .settling: Heading("You moved to channel \(trial.to)"); Note("Letting things settle for 20 seconds.")
                case .after: Heading("Reading how channel \(trial.to) behaves"); ProgressView().controlSize(.small)
                case .done:
                    if let a = trial.old, let b = trial.new {
                        Heading("Channel \(trial.from) against \(trial.to)")
                        HStack(spacing: 34) { side("Before", a); Image(systemName: "arrow.right").foregroundStyle(Ink.soft); side("After", b); Spacer() }
                        Note("One switch can suggest, but not prove: the evening may have changed too. To be sure, switch back and see if the old figures return.")
                    }
                    Button("Done") { trial.cancel() }.buttonStyle(Quiet())
                case .idle: EmptyView()
                }
            }
        }
    }
    private func side(_ t: String, _ l: Latency) -> some View {
        VStack(alignment: .leading, spacing: 8) { Note(t); HStack(spacing: 22) { Figure(label: "Typical", value: ms(l.median), unit: "ms"); Figure(label: "Slowest 5%", value: ms(l.p95), unit: "ms"); Figure(label: "Lost", value: "\(l.sent - l.received)", unit: "of \(l.sent)") } }
    }
}

struct NetworksPage: View {
    @Environment(Monitor.self) private var m
    @State private var query = ""
    @State private var problem: String?
    private var list: [HeardNetwork] { query.isEmpty ? m.networks : m.networks.filter { ($0.name ?? "").localizedCaseInsensitiveContains(query) || "\($0.channel)" == query } }
    /// The same name with weaker security than its twin is worth a look.
    private var odd: Set<String> {
        let weak: Set<String> = ["None", "WEP", "WPA"]
        return Set(Dictionary(grouping: m.networks.filter { $0.name != nil }, by: { $0.name! }).filter { g in g.value.contains { weak.contains($0.security) } && g.value.contains { !weak.contains($0.security) } }.keys)
    }
    var body: some View {
        Page(title: "Networks", lead: "Everything your Mac can hear. The list comes from what macOS already heard, so looking costs nothing.") {
            HStack(spacing: 12) {
                TextField("Name or channel", text: $query).textFieldStyle(.roundedBorder).frame(width: 220)
                Button(m.scanning ? "Scanning…" : "Scan now") { Task { problem = await m.scan() } }.buttonStyle(Quiet()).disabled(m.scanning || !m.link.on)
                Note("\(list.count) heard"); Spacer()
            }
            if !m.names.granted { Banner(symbol: "eye.slash", text: "macOS hides network names until you allow Location. Halcyon uses it only for names and never stores where you are.", action: (m.names.denied ? "Open Settings" : "Allow", { Permissions.names(m) })) }
            if let p = problem { Banner(symbol: "hand.raised", color: Ink.fair, text: p, action: ("OK", { problem = nil })) }
            ForEach(odd.sorted(), id: \.self) { n in Banner(symbol: "person.2.badge.key", color: Ink.fair, text: "“\(n)” appears both with and without proper security. It may be an old router, or a copycat. Join only the secure one.") }
            Card(pad: 6) {
                LazyVStack(spacing: 0) {
                    ForEach(list) { n in
                        HStack(spacing: 12) {
                            Bars(rssi: n.rssi)
                            Text(n.name ?? (m.names.granted ? "Hidden network" : "Name not shown")).font(.system(size: 13, weight: n.own ? .semibold : .regular)).foregroundStyle(n.name == nil ? Ink.soft : Ink.text).lineLimit(1)
                            if n.own { Text("Yours").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.accent) }
                            Spacer()
                            if let l = n.load { Text("\(Int(l * 100))% busy").help("Reported by the access point itself") }
                            Text(n.security).frame(width: 96, alignment: .trailing).foregroundStyle(["None", "WEP", "WPA"].contains(n.security) ? Ink.bad : Ink.soft)
                            Text("\(n.band.rawValue) GHz").frame(width: 56, alignment: .trailing)
                            Text("ch \(n.channel)").frame(width: 50, alignment: .trailing)
                            Text("\(Int(n.rssi)) dBm").frame(width: 62, alignment: .trailing)
                        }
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.soft).padding(.horizontal, 12).frame(height: 34).accessibilityElement(children: .combine)
                    }
                }
                if list.isEmpty { Note(query.isEmpty ? "Nothing heard yet. Scan to look." : "Nothing matches “\(query)”.").padding(14) }
            }
        }
    }
}

struct Bars: View {
    let rssi: Double
    var body: some View {
        let n = rssi > -55 ? 4 : rssi > -67 ? 3 : rssi > -78 ? 2 : 1
        HStack(alignment: .bottom, spacing: 2) { ForEach(1...4, id: \.self) { i in RoundedRectangle(cornerRadius: 1).fill(i <= n ? Ink.accent : Ink.line).frame(width: 3, height: CGFloat(3 + i * 3)) } }.accessibilityLabel("Signal \(n) of 4")
    }
}
