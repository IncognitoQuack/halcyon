import SwiftUI

struct OverviewPage: View {
    @Environment(Monitor.self) private var m
    @Binding var page: PageID
    @State private var why = false
    @State private var lastSpeed: SpeedRecord?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                hero.rise(0)
                if let p = m.storeProblem { Banner(symbol: "externaldrive.badge.exclamationmark", color: Ink.fair, text: p) }
                PathRow().rise(1)
                if let f = m.diagnosis?.findings, !f.isEmpty { findings(f).rise(2) }
                ready.rise(3)
                linkCard.rise(4)
            }
            .frame(maxWidth: 860, alignment: .leading)
            .padding(.horizontal, 36).padding(.top, 30).padding(.bottom, 44)
            .frame(maxWidth: .infinity)
        }
        .background(Ink.paper)
        .task { lastSpeed = await SpeedTest.latest() }
    }

    @Environment(\.accessibilityReduceMotion) private var still
    private var hero: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(0xFBF3E4, 0x16242B), Color(0xE4EFEF, 0x12343F)], startPoint: .top, endPoint: .bottom)
            Waves(jitter: m.internetStats?.jitter ?? 2, moving: !still && m.pace == .active).frame(height: 190).frame(maxHeight: .infinity, alignment: .bottom)
            Water(samples: m.internet, times: m.times, beats: m.beats, height: 262).frame(maxHeight: .infinity, alignment: .bottom)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(m.diagnosis?.headline ?? "Getting a first reading.").font(.display(38)).foregroundStyle(Ink.text).lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader).contentTransition(.opacity)
                        Text(m.diagnosis?.detail ?? "This takes a few seconds.").font(.system(size: 14)).foregroundStyle(Ink.text.opacity(0.72))
                            .frame(maxWidth: 500, alignment: .leading).fixedSize(horizontal: false, vertical: true).contentTransition(.opacity)
                    }.animation(still ? nil : .easeInOut(duration: 0.4), value: m.diagnosis?.headline)
                    Spacer(minLength: 12)
                    if let s = m.diagnosis?.score {
                        Button { why.toggle() } label: { ScoreArc(score: s).contentShape(Circle()) }.buttonStyle(.plain)
                            .accessibilityLabel("Score \(s) out of 100. Show why.").help("Show how this is worked out")
                            .popover(isPresented: $why, arrowEdge: .bottom) { breakdown(s) }.transition(.scale(scale: 0.8).combined(with: .opacity))
                    }
                }
                Spacer(minLength: 190)
                HStack(spacing: 30) {
                    Figure(label: "Typical delay", value: ms(m.internetStats?.median), unit: "ms")
                    Figure(label: "Jitter", value: ms(m.internetStats?.jitter), unit: "ms")
                    Figure(label: "Lost", value: m.internetStats.map { "\($0.sent - $0.received)" } ?? "–", unit: "of \(m.internetStats?.sent ?? 0)")
                    Figure(label: "This Mac is moving", value: String(format: m.busyMbps < 10 ? "%.1f" : "%.0f", m.busyMbps), unit: "Mbps")
                    Spacer()
                }.padding(.top, 14)
            }.padding(26).animation(still ? nil : .settle, value: m.diagnosis?.score == nil)
        }
        .frame(minHeight: 420)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Ink.text.opacity(0.07)))
    }

    private func breakdown(_ s: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Heading("How \(s) is worked out")
            row("Start", "100")
            ForEach(m.diagnosis?.deductions ?? [], id: \.self) { d in row(d.reason, "−\(Int(d.points))") }
            if m.diagnosis?.deductions.isEmpty ?? true { Note("Nothing measured was poor enough to take points away.") }
            Divider()
            Note("Built from the last \(m.internetStats?.sent ?? 0) readings. Anything not measured is left out, not guessed.")
        }.padding(16).frame(width: 290)
    }
    private func row(_ a: String, _ b: String) -> some View { HStack { Text(a); Spacer(); Text(b).monospacedDigit() }.font(.body13) }

    private func findings(_ f: [Finding]) -> some View {
        Card {
            ForEach(Array(f.enumerated()), id: \.element.id) { i, x in
                if i > 0 { Divider() }
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "arrow.turn.down.right").foregroundStyle(Ink.accent).padding(.top, 2)
                    VStack(alignment: .leading, spacing: 5) {
                        Heading(x.title)
                        Text(x.advice).font(.body13).foregroundStyle(Ink.text).fixedSize(horizontal: false, vertical: true)
                        Note((x.evidence + ["Confidence: \(x.confidence)"]).joined(separator: "  ·  "))
                    }
                    Spacer()
                    if let p = destination(x.id) { Button(p.1) { page = p.0 }.buttonStyle(Quiet()) }
                }
            }
        }
    }
    private func destination(_ id: String) -> (PageID, String)? {
        switch id {
        case "weak_signal", "weak_signal_ok": (.map, "Room Map"); case "crowded": (.channels, "Channels")
        case "local_unknown": (.stutter, "Stutter Test"); case "dns": (.dns, "DNS Lab"); case "provider": (.history, "History"); default: nil
        }
    }

    private var ready: some View {
        Card {
            Heading("Right now this connection can handle")
            HStack(alignment: .top, spacing: 18) {
                ForEach(Readiness.all(m.internetStats, lastSpeed), id: \.name) { r in
                    VStack(alignment: .leading, spacing: 5) {
                        Label(r.name, systemImage: r.symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text)
                        Label(r.answer, systemImage: r.health.symbol).font(.small).foregroundStyle(r.health.color)
                        Note(r.why)
                    }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var linkCard: some View {
        Card {
            HStack { Heading("Your Wi-Fi link"); Spacer(); if !m.names.granted { Button("Show network names") { page = .settings }.buttonStyle(Quiet()) } }
            let l = m.link
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4), alignment: .leading, spacing: 16) {
                Figure(label: "Signal", value: l.rssi.map { "\(Int($0))" } ?? "–", unit: "dBm", color: signalTone(l.rssi), size: 21)
                Figure(label: "Above the noise", value: l.snr.map { "\(Int($0))" } ?? "–", unit: "dB", size: 21)
                Figure(label: "Link speed", value: l.rate.map { "\(Int($0))" } ?? "–", unit: "Mbps", size: 21)
                Figure(label: "Channel", value: l.channel.map(String.init) ?? "–", unit: l.width.map { "\($0) MHz wide" } ?? "", size: 21)
                Figure(label: "Band", value: l.band?.rawValue ?? "–", unit: "GHz", size: 21)
                Figure(label: "Generation", value: l.generation ?? "–", size: 21)
                Figure(label: "Security", value: l.security ?? "–", size: 21)
                Figure(label: "Network", value: l.name ?? "Hidden", size: 21)
            }
        }
    }
    private func signalTone(_ r: Double?) -> Color { guard let r else { return Ink.text }; return r > -67 ? Ink.text : r > -75 ? Ink.fair : Ink.bad }
}

/// This Mac, the router, the provider, the internet: where the delay comes from.
struct PathRow: View {
    @Environment(Monitor.self) private var m
    var body: some View {
        let d = m.diagnosis
        HStack(alignment: .top, spacing: 0) {
            stop("laptopcomputer", "This Mac")
            leg("Wi-Fi", m.routerStats, d?.wifi)
            stop("wifi.router", "Router")
            leg("Provider", m.providerStats, d?.provider)
            stop("building.2", "Provider")
            leg("Beyond", m.internetStats, d?.internet)
            stop("globe", "Internet")
        }
        .overlay { Pulse(beats: m.beats, alive: m.internet.last.map { $0 != nil } ?? false).padding(.horizontal, 33).frame(height: 24).frame(maxHeight: .infinity, alignment: .top) }
        .padding(.vertical, 18).padding(.horizontal, 20)
        .background(Ink.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Ink.line))
    }
    private func stop(_ symbol: String, _ name: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(Ink.text).frame(height: 24)
            Text(name).font(.small).foregroundStyle(Ink.soft)
        }.frame(width: 66).accessibilityHidden(true)
    }
    private func leg(_ name: String, _ l: Latency?, _ h: Health?) -> some View {
        let h = h ?? .unknown
        return VStack(spacing: 6) {
            ZStack {
                Capsule().fill(h.color.opacity(0.35)).frame(height: 2)
                Image(systemName: h.symbol).font(.system(size: 13)).foregroundStyle(h.color).padding(.horizontal, 5).background(Ink.card)
            }.frame(height: 24)
            Text(l?.median.map { "\(ms($0)) ms" } ?? (l == nil ? "Not measured" : "No reply")).font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.text).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name): \(h.word), \(ms(l?.median)) milliseconds from this Mac")
        .help("Round trip from this Mac to the end of this section")
        .animation(.settle, value: h)
    }
}

/// One real reading, travelling the path it took. If no answer came, it fades out on the way.
struct Pulse: NSViewRepresentable {
    let beats: Int, alive: Bool
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorScheme) private var scheme
    func makeNSView(context: Context) -> V { V() }
    func updateNSView(_ v: V, context: Context) { v.set(beats, alive, still, scheme == .dark) }
    final class V: NSView {
        private let spark = CAGradientLayer()
        private var last: Int?
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            spark.bounds = CGRect(x: 0, y: 0, width: 38, height: 3); spark.cornerRadius = 1.5
            spark.startPoint = .init(x: 0, y: 0.5); spark.endPoint = .init(x: 1, y: 0.5); spark.opacity = 0
            layer?.addSublayer(spark)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        func set(_ beats: Int, _ alive: Bool, _ still: Bool, _ dark: Bool) {
            defer { last = beats }
            guard let l = last, l != beats, !still, bounds.width > 40 else { return }
            let c = dark ? NSColor(srgbRed: 0.56, green: 0.87, blue: 0.94, alpha: 1) : NSColor(srgbRed: 0.04, green: 0.47, blue: 0.59, alpha: 1)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            spark.colors = [c.withAlphaComponent(0).cgColor, c.cgColor]; spark.position = CGPoint(x: 0, y: bounds.midY)
            CATransaction.commit()
            let go = CABasicAnimation(keyPath: "position.x"), fade = CAKeyframeAnimation(keyPath: "opacity"), g = CAAnimationGroup()
            go.fromValue = 0; go.toValue = bounds.width * (alive ? 1 : 0.55); go.timingFunction = .init(name: .easeInEaseOut)
            fade.values = [0, 1, 1, 0]; fade.keyTimes = [0, 0.08, 0.78, 1]
            g.animations = [go, fade]; g.duration = 1.15
            spark.add(g, forKey: "run")
        }
    }
}

struct Readiness {
    let name: String, symbol: String, health: Health, answer: String, why: String
    static func all(_ l: Latency?, _ s: SpeedRecord?) -> [Readiness] {
        func live(_ name: String, _ symbol: String, _ delay: Double, _ jitter: Double, _ loss: Double) -> Readiness {
            guard let l, l.sent >= 6 else { return .init(name: name, symbol: symbol, health: .unknown, answer: "Measuring", why: "A few more readings are needed.") }
            guard let m = l.median, let v = l.jitter else { return .init(name: name, symbol: symbol, health: .bad, answer: "No", why: "The internet is not answering.") }
            let w = max(m / delay, v / jitter, l.received < l.sent - 1 ? l.loss / loss : 0)
            let h: Health = w < 1 ? .good : w < 2 ? .fair : .bad
            let reason = w < 1 ? "\(ms(m)) ms delay, \(ms(v)) ms jitter" : m / delay == w ? "Delay is \(ms(m)) ms" : v / jitter == w ? "Jitter is \(ms(v)) ms" : "\(Int(l.loss * 100))% is being lost"
            return .init(name: name, symbol: symbol, health: h, answer: h == .good ? "Yes" : h == .fair ? "With hiccups" : "Not well", why: reason)
        }
        func pipe(_ name: String, _ symbol: String, _ need: Double) -> Readiness {
            guard let s, Date().timeIntervalSince1970 - Double(s.t) < 86400 * 2 else { return .init(name: name, symbol: symbol, health: .unknown, answer: "Not tested", why: "Run Speed to find out.") }
            let h: Health = s.down >= need ? .good : s.down >= need / 2 ? .fair : .bad
            return .init(name: name, symbol: symbol, health: h, answer: h == .good ? "Yes" : h == .fair ? "Just about" : "No", why: "\(Int(s.down)) Mbps when last tested")
        }
        return [live("Video calls", "video", 150, 30, 0.02), live("Gaming", "gamecontroller", 60, 15, 0.01), pipe("4K video", "play.tv", 25), pipe("Big downloads", "arrow.down.circle", 100)]
    }
}
