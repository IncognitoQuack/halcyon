import AppKit
import SwiftUI

extension Color {
    /// One colour for light, one for dark.
    init(_ light: UInt32, _ dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        })
    }
}

/// Paper, ink, and the blue of the bird the app is named after.
enum Ink {
    static let paper = Color(0xF7F4EE, 0x1A1917)
    static let card = Color(0xFFFDF9, 0x242320)
    static let text = Color(0x22201C, 0xEFEBE3)
    static let soft = Color(0x6A655C, 0xA7A196)
    static let line = Color(0xE4DED2, 0x37342F)
    static let accent = Color(0x0F6A85, 0x5DB9D2)
    /// The lit edge of the water.
    static let crest = Color(0x0B7896, 0x8FDDF0)
    static let good = Color(0x2F6F4E, 0x86C49C)
    static let fair = Color(0x96610C, 0xE3B25F)
    static let bad = Color(0xA83A30, 0xEE9086)
}

extension Font {
    static func display(_ size: CGFloat) -> Font { .system(size: size, weight: .regular, design: .serif) }
    static func number(_ size: CGFloat) -> Font { .system(size: size, weight: .regular, design: .serif).monospacedDigit() }
    static let body13 = Font.system(size: 13)
    static let small = Font.system(size: 11.5)
}

extension Animation { static let settle = Animation.spring(response: 0.45, dampingFraction: 0.86) }

extension Health {
    var color: Color { switch self { case .good: Ink.good; case .fair: Ink.fair; case .bad: Ink.bad; case .unknown: Ink.soft } }
    var word: String { switch self { case .good: "Good"; case .fair: "Fair"; case .bad: "Poor"; case .unknown: "Not known" } }
    /// A shape as well as a colour, so it reads without colour vision.
    var symbol: String { switch self { case .good: "checkmark.circle.fill"; case .fair: "exclamationmark.circle.fill"; case .bad: "xmark.octagon.fill"; case .unknown: "questionmark.circle" } }
}

func ms(_ v: Double?) -> String { v.map { $0 < 10 ? String(format: "%.1f", $0) : String(format: "%.0f", $0) } ?? "–" }

/// Cards rise into place one after another when a screen opens.
struct Rise: ViewModifier {
    let order: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var still
    func body(content: Content) -> some View {
        content.opacity(shown || still ? 1 : 0).offset(y: shown || still ? 0 : 14)
            .onAppear { withAnimation(.spring(response: 0.55, dampingFraction: 0.88).delay(Double(min(order, 7)) * 0.045)) { shown = true } }
    }
}
extension View { func rise(_ order: Int = 0) -> some View { modifier(Rise(order: order)) } }

/// The score as an arc that fills to its value.
struct ScoreArc: View {
    let score: Int
    var size: CGFloat = 112
    @State private var filled = 0.0
    @Environment(\.accessibilityReduceMotion) private var still
    private var tone: Color { score >= 80 ? Ink.accent : score >= 50 ? Ink.fair : Ink.bad }
    var body: some View {
        ZStack {
            Circle().trim(from: 0, to: 0.75).stroke(Ink.text.opacity(0.10), style: .init(lineWidth: size * 0.06, lineCap: .round)).rotationEffect(.degrees(135))
            Circle().trim(from: 0, to: 0.75 * filled).stroke(tone, style: .init(lineWidth: size * 0.06, lineCap: .round)).rotationEffect(.degrees(135))
            VStack(spacing: -2) { Text("\(score)").font(.number(size * 0.36)).foregroundStyle(Ink.text).contentTransition(still ? .identity : .numericText()); Text("of 100").font(.system(size: size * 0.095)).foregroundStyle(Ink.soft) }
        }
        .frame(width: size, height: size).animation(.settle, value: score)
        .onAppear { withAnimation(still ? nil : .spring(response: 1.0, dampingFraction: 0.85).delay(0.15)) { filled = Double(score) / 100 } }
        .onChange(of: score) { _, s in withAnimation(still ? nil : .spring(response: 0.8, dampingFraction: 0.9)) { filled = Double(s) / 100 } }
    }
}

/// Layers of water whose height follows measured jitter. Drawn once, then moved by the system
/// compositor, so the app itself does no work per frame.
struct Waves: NSViewRepresentable {
    let jitter: Double
    let moving: Bool
    @Environment(\.colorScheme) private var scheme
    final class V: NSView {
        private let layers = (0..<3).map { _ in CAShapeLayer() }
        private var swell: CGFloat = 3, moving = true, dark = false, built = CGSize.zero
        override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer?.masksToBounds = true; layers.forEach { $0.actions = ["path": NSNull(), "position": NSNull(), "bounds": NSNull(), "fillColor": NSNull()]; layer?.addSublayer($0) } }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        func set(_ s: CGFloat, _ m: Bool, _ d: Bool) { guard abs(s - swell) > 0.4 || m != moving || d != dark else { return }; let was = swell; swell = s; moving = m; dark = d; build(from: was) }
        override func layout() { super.layout(); if bounds.size != built { build(from: swell) } }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); build(from: swell) }
        private func wave(_ i: Int, _ s: CGFloat) -> CGPath {
            let w = bounds.width, span = w / [1.0, 1.6, 2.3][i], a = s * [1.0, 0.75, 0.55][i], y = bounds.height * [0.52, 0.36, 0.20][i], p = CGMutablePath()
            p.move(to: CGPoint(x: 0, y: 0))
            var x: CGFloat = 0
            while x <= w + span + 8 { p.addLine(to: CGPoint(x: x, y: y + a * sin(2 * .pi * x / span) + a * 0.35 * sin(4 * .pi * x / span + 1))); x += 8 }
            p.addLine(to: CGPoint(x: x, y: 0)); p.closeSubpath()
            return p
        }
        private func build(from was: CGFloat) {
            guard bounds.width > 10, window != nil else { return }
            built = bounds.size
            for (i, l) in layers.enumerated() {
                l.frame = bounds
                let c: NSColor = dark ? NSColor(srgbRed: 0.36, green: 0.73, blue: 0.82, alpha: [0.06, 0.08, 0.10][i]) : NSColor(srgbRed: 0.06, green: 0.42, blue: 0.52, alpha: [0.05, 0.07, 0.09][i])
                l.fillColor = c.cgColor
                let path = wave(i, swell)
                if was != swell { let a = CABasicAnimation(keyPath: "path"); a.fromValue = wave(i, was); a.toValue = path; a.duration = 1.2; a.timingFunction = .init(name: .easeInEaseOut); l.add(a, forKey: "swell") }
                l.path = path
                l.removeAnimation(forKey: "drift")
                guard moving else { continue }
                let d = CABasicAnimation(keyPath: "transform.translation.x")
                d.fromValue = 0; d.toValue = -bounds.width / [1.0, 1.6, 2.3][i]
                d.duration = [26, 19, 14][i]; d.repeatCount = .infinity; d.isRemovedOnCompletion = false
                d.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
                l.add(d, forKey: "drift")
            }
        }
    }
    func makeNSView(context: Context) -> V { V() }
    func updateNSView(_ v: V, context: Context) { v.set(CGFloat(min(16, 2 + sqrt(max(0, jitter)) * 2.2)), moving, scheme == .dark) }
}

struct Page<Content: View>: View {
    let title: String, lead: String
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.display(32)).foregroundStyle(Ink.text).accessibilityAddTraits(.isHeader)
                    Text(lead).font(.body13).foregroundStyle(Ink.soft).fixedSize(horizontal: false, vertical: true)
                }.rise(0)
                content.rise(1)
            }
            .frame(maxWidth: 860, alignment: .leading)
            .padding(.horizontal, 36).padding(.top, 26).padding(.bottom, 44)
            .frame(maxWidth: .infinity)
        }
        .background(Ink.paper)
    }
}

struct Card<Content: View>: View {
    var pad: CGFloat = 20
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .padding(pad)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Ink.line, lineWidth: 1))
    }
}

struct Heading: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Text(text).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text).accessibilityAddTraits(.isHeader) }
}

struct Note: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Text(text).font(.small).foregroundStyle(Ink.soft).fixedSize(horizontal: false, vertical: true) }
}

/// What a screen will show, before it has anything to show.
struct Waiting: View {
    let symbol: String, title: String, points: [String]
    @State private var lit = false
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                ForEach(0..<3, id: \.self) { i in Circle().stroke(Ink.accent.opacity(0.30 - Double(i) * 0.09), lineWidth: 1).frame(width: 84 + CGFloat(i) * 46).scaleEffect(lit || still ? 1 : 0.6).opacity(lit || still ? 1 : 0).animation(.spring(response: 0.9, dampingFraction: 0.7).delay(Double(i) * 0.1), value: lit) }
                Circle().fill(Ink.accent.opacity(0.12)).frame(width: 66)
                Image(systemName: symbol).font(.system(size: 26, weight: .light)).foregroundStyle(Ink.accent)
            }.frame(height: 180).accessibilityHidden(true)
            Text(title).font(.display(22)).foregroundStyle(Ink.text)
            VStack(alignment: .leading, spacing: 7) { ForEach(points, id: \.self) { p in HStack(alignment: .firstTextBaseline, spacing: 8) { Circle().fill(Ink.accent).frame(width: 4, height: 4).offset(y: -3); Text(p).font(.body13).foregroundStyle(Ink.soft) } } }
        }.frame(maxWidth: .infinity).padding(.vertical, 26).onAppear { lit = true }
    }
}

/// Rolling digits redraw at full frame rate while they turn, so they are kept for moments that matter.
private struct RollKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues { var rolls: Bool { get { self[RollKey.self] } set { self[RollKey.self] = newValue } } }

struct Figure: View {
    let label: String, value: String
    var unit = ""
    var color = Ink.text
    var size: CGFloat = 26
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.rolls) private var rolls
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.small).foregroundStyle(Ink.soft)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.number(size)).foregroundStyle(color).contentTransition(still || !rolls ? .identity : .numericText())
                if !unit.isEmpty { Text(unit).font(.small).foregroundStyle(Ink.soft) }
            }
        }
        .animation(still || !rolls ? nil : .easeOut(duration: 0.3), value: value)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(value) \(unit)")
    }
}

struct Banner: View {
    var symbol = "info.circle"
    var color = Ink.accent
    let text: String
    var action: (String, () -> Void)?
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).font(.body13).foregroundStyle(Ink.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let a = action { Button(a.0, action: a.1).buttonStyle(Quiet()) }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct Primary: ButtonStyle {
    @Environment(\.isEnabled) private var on
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.paper)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Ink.accent.opacity(on ? 1 : 0.4), in: Capsule())
            .scaleEffect(c.isPressed ? 0.97 : 1).animation(.settle, value: c.isPressed)
            .contentShape(Capsule())
    }
}
struct Quiet: ButtonStyle {
    @Environment(\.isEnabled) private var on
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.accent.opacity(on ? 1 : 0.4))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Ink.accent.opacity(c.isPressed ? 0.18 : 0.09), in: Capsule())
            .contentShape(Capsule())
    }
}

/// Where readings sit on the water. Log scale from 4 to 600 ms, so 10 ms of change matters more at 10
/// than at 300.
struct Shore {
    let w: CGFloat, h: CGFloat, count: Int, range: CGFloat, detail: Bool
    static func level(_ v: Double) -> CGFloat { CGFloat((log10(max(v, 4)) - log10(4)) / (log10(600) - log10(4))).clamped(0, 1) }
    var lead: CGFloat { detail ? 78 : 18 }
    var step: CGFloat { (w - lead) / CGFloat(max(count - 1, 1)) }
    /// Distance from the top.
    func y(_ v: Double) -> CGFloat { let t: CGFloat = detail ? 34 : 8; return t + (1 - Shore.level(v)) * (h * range - t) }
}

/// The signature. The waterline is the graph: every reading shapes the surface, so a steady
/// connection is literally calm water.
struct Water: View {
    let samples: [Double?]
    var times: [Date] = []
    let beats: Int
    var height: CGFloat = 250
    /// Share of the height the surface can move in. The rest is depth.
    var range: CGFloat = 0.56
    var detail = true
    @State private var hover: Int?
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        GeometryReader { g in
            let s = Shore(w: g.size.width, h: g.size.height, count: samples.count, range: range, detail: detail)
            ZStack(alignment: .topLeading) {
                if detail { guide(100, s.w, s); guide(10, s.w, s) }
                WaterPlot(samples: samples, beats: beats, range: range, detail: detail, still: still)
                if detail, let i = hover, samples.indices.contains(i) { reading(i, s.w, s.h, s.step, s) }
            }
            .clipped().contentShape(Rectangle())
            .onContinuousHover { p in
                guard detail, samples.count > 1 else { return }
                if case .active(let at) = p { let i = Int((at.x / s.step).rounded()); hover = samples.indices.contains(i) ? i : nil } else { hover = nil }
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("Internet delay over the last \(samples.count) readings")
        .accessibilityValue("Latest \(ms(samples.last ?? nil)) milliseconds, \(samples.filter { $0 == nil }.count) lost")
    }

    private func guide(_ v: Double, _ w: CGFloat, _ s: Shore) -> some View {
        HStack(spacing: 8) { Text("\(Int(v)) ms").font(.system(size: 10)).foregroundStyle(Ink.soft); Rectangle().fill(Ink.text.opacity(0.07)).frame(height: 1) }
            .padding(.leading, 26).frame(width: w).position(x: w / 2, y: s.y(v)).accessibilityHidden(true)
    }
    private func reading(_ i: Int, _ w: CGFloat, _ h: CGFloat, _ st: CGFloat, _ s: Shore) -> some View {
        let x = CGFloat(i) * st, v = samples[i], top = s.y(v ?? 600)
        let ago = times.indices.contains(i) ? Int(Date().timeIntervalSince(times[i])) : nil
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(LinearGradient(colors: [Ink.text.opacity(0.35), Ink.text.opacity(0)], startPoint: .top, endPoint: .bottom)).frame(width: 1, height: h - top).offset(x: x, y: top)
            if v != nil { Circle().fill(Ink.card).overlay(Circle().strokeBorder(Ink.crest, lineWidth: 2)).frame(width: 10, height: 10).offset(x: x - 5, y: top - 5) }
            HStack(spacing: 6) { Text(v.map { "\(ms($0)) ms" } ?? "No answer").fontWeight(.semibold); if let a = ago { Text(a < 60 ? "\(a) s ago" : "\(a / 60) min ago").foregroundStyle(Ink.soft) } }
                .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Ink.text).padding(.horizontal, 10).padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule()).overlay(Capsule().strokeBorder(Ink.text.opacity(0.08))).fixedSize().position(x: x.clamped(74, w - 74), y: max(14, top - 24))
        }.allowsHitTesting(false).transition(.opacity)
    }
}

/// Draws the surface once per reading, then hands it to the system compositor to slide. While it moves,
/// and while it waits, Halcyon itself does nothing.
struct WaterPlot: NSViewRepresentable {
    let samples: [Double?], beats: Int, range: CGFloat, detail: Bool, still: Bool
    @Environment(\.colorScheme) private var scheme
    func makeNSView(context: Context) -> Plot { Plot() }
    func updateNSView(_ v: Plot, context: Context) { v.set(self, dark: scheme == .dark) }

    final class Painter: NSObject, CALayerDelegate {
        var paint: (CGContext, CGSize) -> Void = { _, _ in }
        func draw(_ l: CALayer, in c: CGContext) { paint(c, l.bounds.size) }
        func action(for l: CALayer, forKey k: String) -> CAAction? { NSNull() }
    }

    final class Plot: NSView {
        private var now: WaterPlot?, dark = false, drawn = CGSize.zero, markerY: CGFloat?
        private let sheet = CALayer(), marker = CALayer(), halo = CAShapeLayer(), dot = CAShapeLayer(), ring = CAShapeLayer(), label = CATextLayer(), painter = Painter()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true; layer?.masksToBounds = true
            sheet.delegate = painter
            painter.paint = { [weak self] c, s in self?.paint(c, s) }
            layer?.addSublayer(sheet); layer?.addSublayer(marker)
            [ring, halo, dot, label].forEach(marker.addSublayer)
            label.alignmentMode = .center; label.frame = CGRect(x: -38, y: 13, width: 80, height: 24)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        override func layout() { super.layout(); if bounds.size != drawn { render(moving: false) } }
        override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); render(moving: false) }

        func set(_ n: WaterPlot, dark d: Bool) {
            let beat = n.beats != now?.beats, look = d != dark
            let first = now == nil
            now = n; dark = d
            if beat || look { render(moving: beat && !n.still && !first) }
        }

        private func color(_ c: Color, _ a: CGFloat = 1) -> CGColor {
            var out = CGColor.black
            NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { out = (NSColor(c).usingColorSpace(.sRGB) ?? .black).withAlphaComponent(a).cgColor }
            return out
        }
        private func shore(_ n: WaterPlot) -> Shore { Shore(w: bounds.width, h: bounds.height, count: n.samples.count, range: n.range, detail: n.detail) }

        private func render(moving: Bool) {
            guard let n = now, bounds.width > 20, bounds.height > 10 else { return }
            let s = shore(n), scale = window?.backingScaleFactor ?? 2
            drawn = bounds.size
            CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
            sheet.contentsScale = scale
            sheet.frame = CGRect(x: 0, y: 0, width: s.w + s.step, height: s.h)
            sheet.setNeedsDisplay()
            let last = n.samples.last(where: { $0 != nil }) ?? nil
            marker.isHidden = last == nil || n.samples.count < 2
            guard let v = last else { return }
            let alive = n.samples.last! != nil, tone = alive ? Ink.crest : Ink.bad, y = s.h - s.y(v)
            func disc(_ l: CAShapeLayer, _ d: CGFloat) { l.path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil) }
            disc(halo, n.detail ? 20 : 9); disc(dot, n.detail ? 9 : 5); disc(ring, 12)
            halo.fillColor = color(tone, 0.25); dot.fillColor = color(tone); ring.fillColor = nil; ring.strokeColor = color(tone); ring.lineWidth = 1.5; ring.opacity = 0
            label.isHidden = !n.detail; label.contentsScale = scale
            if n.detail {
                let big = NSFont.systemFont(ofSize: 17), serif = big.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: 17) } ?? big
                let t = NSMutableAttributedString(string: alive ? ms(v) : "Lost", attributes: [.font: serif, .foregroundColor: NSColor(cgColor: color(alive ? Ink.text : Ink.bad))!])
                if alive { t.append(NSAttributedString(string: " ms", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor(cgColor: color(Ink.soft))!])) }
                label.string = t
            }
            let from = markerY ?? y
            marker.position = CGPoint(x: s.w - s.lead, y: y); markerY = y
            guard moving, n.samples.count > 2 else { return }
            func add(_ l: CALayer, _ key: String, _ a: Any, _ b: Any, _ d: Double, _ t: CAMediaTimingFunctionName = .easeInEaseOut) {
                let x = CABasicAnimation(keyPath: key); x.fromValue = a; x.toValue = b; x.duration = d; x.timingFunction = .init(name: t)
                l.add(x, forKey: key)
            }
            // Until the window is full the spacing changes instead, so there is nothing to slide.
            if n.samples.count >= Monitor.window { add(sheet, "transform.translation.x", s.step, 0, 0.7) }
            add(marker, "position.y", from, y, 0.7)
            if n.detail { add(ring, "transform.scale", 1, 3.8, 1.3, .easeOut); add(ring, "opacity", 0.8, 0, 1.3, .easeOut) }
        }

        private func paint(_ c: CGContext, _ size: CGSize) {
            guard let n = now else { return }
            let s = shore(n), st = s.step, h = s.h, right = s.w + st
            var pts: [CGPoint] = [], gaps: [(CGPoint, CGPoint)] = [], lost: [CGFloat] = [], open = false
            for (i, v) in n.samples.enumerated() {
                let x = CGFloat(i) * st
                guard let v else { open = true; lost.append(x); continue }
                let p = CGPoint(x: x, y: h - s.y(v))
                if open, let l = pts.last { gaps.append((l, p)) }
                open = false; pts.append(p)
            }
            guard let end = pts.last, pts.count > 1 else { return }
            let line = Plot.curve(pts), space = CGColorSpace(name: CGColorSpace.sRGB)!
            func shade(_ path: CGPath, stroke: CGFloat?, dash: [CGFloat] = [], _ stops: [(CGFloat, CGColor)], _ a: CGPoint, _ b: CGPoint) {
                c.saveGState(); defer { c.restoreGState() }
                c.addPath(path)
                if let k = stroke { c.setLineWidth(k); c.setLineCap(.round); c.setLineJoin(.round); if !dash.isEmpty { c.setLineDash(phase: 0, lengths: dash) }; c.replacePathWithStrokedPath() }
                c.clip()
                c.drawLinearGradient(CGGradient(colorsSpace: space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            let body = CGMutablePath(); body.addPath(line)
            body.addLine(to: .init(x: right, y: end.y)); body.addLine(to: .init(x: right, y: 0)); body.addLine(to: .init(x: pts[0].x, y: 0)); body.closeSubpath()
            shade(body, stroke: nil, [(0, color(Ink.accent, 0.42)), (0.45, color(Ink.accent, 0.16)), (1, color(Ink.accent, 0.10))], .init(x: 0, y: pts.map(\.y).max()!), .zero)
            // Older readings recede, the present is bright. Wide faint strokes make the glow.
            func crest(_ k: CGFloat) -> [(CGFloat, CGColor)] { [(0, color(Ink.crest, 0.10 * k)), (0.55, color(Ink.crest, 0.65 * k)), (1, color(Ink.crest, k))] }
            if n.detail { for (w, o) in [(22.0, 0.035), (16.0, 0.05), (11.0, 0.08), (7.0, 0.13)] as [(CGFloat, CGFloat)] { shade(line, stroke: w, crest(o), .zero, .init(x: end.x, y: 0)) } }
            shade(line, stroke: n.detail ? 2.2 : 1.8, crest(1), .zero, .init(x: end.x, y: 0))
            let ahead = CGMutablePath(); ahead.move(to: end); ahead.addLine(to: .init(x: right, y: end.y))
            shade(ahead, stroke: 1.4, dash: [1, 5], [(0, color(Ink.crest, 0.55)), (1, color(Ink.crest, 0))], end, .init(x: s.w, y: end.y))
            // Lost packets: the surface breaks.
            c.setStrokeColor(color(Ink.bad)); c.setLineWidth(2.4); c.setLineCap(.round)
            for (a, b) in gaps { c.move(to: a); c.addLine(to: b); c.strokePath() }
            for x in lost { let t = h - s.y(600); shade(CGPath(rect: CGRect(x: x - 0.75, y: 0, width: 1.5, height: t), transform: nil), stroke: nil, [(0, color(Ink.bad, 0.8)), (1, color(Ink.bad, 0))], .init(x: 0, y: t), .zero) }
        }

        /// Monotone cubic: smooth like water, yet never rises above or dips below a real reading.
        static func curve(_ p: [CGPoint]) -> CGPath {
            let path = CGMutablePath()
            guard let f = p.first else { return path }
            path.move(to: f)
            guard p.count > 1 else { return path }
            let d: [CGFloat] = (1..<p.count).map { (p[$0].y - p[$0 - 1].y) / max(p[$0].x - p[$0 - 1].x, 0.001) }
            var m = [CGFloat](repeating: 0, count: p.count)
            m[0] = d[0]; m[p.count - 1] = d[d.count - 1]
            for i in 1..<d.count where d[i - 1] * d[i] > 0 { m[i] = (d[i - 1] + d[i]) / 2 }
            for i in d.indices {
                if d[i] == 0 { m[i] = 0; m[i + 1] = 0; continue }
                let a = m[i] / d[i], b = m[i + 1] / d[i], r = a * a + b * b
                if r > 9 { let t = 3 / r.squareRoot(); m[i] = t * a * d[i]; m[i + 1] = t * b * d[i] }
            }
            for i in 1..<p.count {
                let k = (p[i].x - p[i - 1].x) / 3
                path.addCurve(to: p[i], control1: .init(x: p[i - 1].x + k, y: p[i - 1].y + m[i - 1] * k), control2: .init(x: p[i].x - k, y: p[i].y - m[i] * k))
            }
            return path
        }
    }
}

extension Comparable { func clamped(_ a: Self, _ b: Self) -> Self { min(max(self, a), Swift.max(a, b)) } }

/// A line over time with honest gaps.
struct Trend: View {
    let points: [(Int, Double)]
    let from: Int, to: Int, low: Double, high: Double, step: Int
    var color = Ink.accent
    var body: some View {
        Canvas { c, s in
            var p = Path(); var last: Int?
            for (t, v) in points {
                let q = CGPoint(x: s.width * CGFloat(t - from) / CGFloat(max(to - from, 1)), y: s.height - 3 - CGFloat(((v - low) / max(high - low, 0.001)).clamped(0, 1)) * (s.height - 6))
                if let l = last, t - l <= step * 3 { p.addLine(to: q) } else { p.move(to: q); c.fill(Path(ellipseIn: CGRect(x: q.x - 1, y: q.y - 1, width: 2, height: 2)), with: .color(color)) }
                last = t
            }
            c.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        }
    }
}
