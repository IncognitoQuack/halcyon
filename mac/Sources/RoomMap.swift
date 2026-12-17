import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct Reading: Codable, Identifiable, Equatable { var id = UUID(); let x: Double, y: Double, rssi: Double }
struct Plan: Codable, Identifiable { var id: String; var name: String; var t: Int; var aspect: Double; var image: String?; var points: [Reading] }

@MainActor @Observable final class RoomMapModel {
    private(set) var plans: [Plan] = []
    var current: Plan?
    private(set) var map: SignalMap?
    private(set) var picture: CGImage?
    private(set) var floor: NSImage?
    private(set) var measuring: CGPoint?
    private(set) var problem: String?
    private var folder: URL { Places.support.appendingPathComponent("Floor plans") }
    static let reads = 6

    func load() async {
        plans = ((try? await Core.call("docs", ["kind": "plan"])) ?? []).sorted { $0.t > $1.t }
        if current == nil, let p = plans.first { open(p) }
    }
    func open(_ p: Plan) { current = p; floor = p.image.flatMap { NSImage(contentsOf: folder.appendingPathComponent($0)) }; redraw() }
    func new() { open(Plan(id: UUID().uuidString, name: "My home", t: Int(Date().timeIntervalSince1970), aspect: 0.62, image: nil, points: [])) }
    func rename(_ s: String) { current?.name = s; save() }

    func importFloor() {
        let o = NSOpenPanel(); o.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .pdf]; o.message = "Choose a floor plan"
        guard o.runModal() == .OK, let u = o.url, let img = NSImage(contentsOf: u), img.size.width > 0 else { return }
        if current == nil { new() }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let n = "\(UUID().uuidString).\(u.pathExtension)"
            try FileManager.default.copyItem(at: u, to: folder.appendingPathComponent(n))
            let fits = abs(img.size.height / img.size.width - (current?.aspect ?? 0)) < 0.01
            current?.image = n; current?.aspect = (img.size.height / img.size.width).clamped(0.2, 2)
            // Readings belong to places on the old picture, so they cannot be carried over.
            if !fits { current?.points = [] }
            floor = img; save(); redraw()
        } catch { problem = "The picture could not be copied: \(error.localizedDescription)" }
    }

    func measure(_ x: Double, _ y: Double) async {
        guard measuring == nil, current != nil else { return }
        problem = nil; measuring = CGPoint(x: x, y: y)
        defer { measuring = nil }
        var v: [Double] = []
        for i in 0..<Self.reads {
            if i > 0 { try? await Task.sleep(for: .milliseconds(400)) }
            let l = await Task.detached { Radio.link() }.value
            if let r = l.rssi { v.append(r) }
        }
        guard v.count >= 4, let m = DNSLab.Row.median(v) else { problem = "No steady signal here, so nothing was recorded."; return }
        current?.points.append(Reading(x: x, y: y, rssi: m)); save(); redraw()
    }
    func undo() { _ = current?.points.popLast(); save(); redraw() }
    func delete() {
        guard let p = current else { return }
        if let i = p.image { try? FileManager.default.removeItem(at: folder.appendingPathComponent(i)) }
        current = nil; map = nil; picture = nil; floor = nil
        Task { try? await Core.run("doc_delete", ["kind": "plan", "id": p.id]); await load() }
    }
    private func save() {
        guard let p = current, let d = try? JSONEncoder().encode(p), let o = try? JSONSerialization.jsonObject(with: d) else { return }
        Task { try? await Core.run("doc_put", ["kind": "plan", "id": p.id, "json": o]) }
    }

    private func redraw() {
        guard let p = current, !p.points.isEmpty else { map = nil; picture = nil; return }
        Task {
            let pts = p.points.map { ["x": $0.x, "y": $0.y * p.aspect, "rssi": $0.rssi] }
            guard let m: SignalMap = try? await Core.call("survey", ["points": pts, "aspect": p.aspect, "nx": 90, "reach": 0.2]), current?.points == p.points else { return }
            map = m; picture = Self.paint(m)
        }
    }
    /// Dark blue is strong, pale amber is weak. Lightness alone carries the order.
    static func tint(_ r: Double) -> (Double, Double, Double) {
        let stops: [(Double, (Double, Double, Double))] = [(-85, (0.80, 0.42, 0.26)), (-72, (0.93, 0.74, 0.42)), (-62, (0.55, 0.76, 0.74)), (-50, (0.16, 0.52, 0.64)), (-35, (0.04, 0.29, 0.42))]
        if r <= stops[0].0 { return stops[0].1 }
        for i in 1..<stops.count where r <= stops[i].0 {
            let a = stops[i - 1], b = stops[i], t = (r - a.0) / (b.0 - a.0)
            return (a.1.0 + (b.1.0 - a.1.0) * t, a.1.1 + (b.1.1 - a.1.1) * t, a.1.2 + (b.1.2 - a.1.2) * t)
        }
        return stops.last!.1
    }
    private static func paint(_ m: SignalMap) -> CGImage? {
        var b = [UInt8](repeating: 0, count: m.nx * m.ny * 4)
        for i in 0..<m.nx * m.ny {
            let c = tint(m.values[i]), a = m.trust[i] * 0.8
            b[i * 4] = UInt8(c.0 * a * 255); b[i * 4 + 1] = UInt8(c.1 * a * 255); b[i * 4 + 2] = UInt8(c.2 * a * 255); b[i * 4 + 3] = UInt8(a * 255)
        }
        guard let d = CGDataProvider(data: Data(b) as CFData) else { return nil }
        return CGImage(width: m.nx, height: m.ny, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: m.nx * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: d, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    var advice: String {
        guard let p = current, let m = map else { return "" }
        guard p.points.count >= 5 else { return "\(5 - p.points.count) more \(p.points.count == 4 ? "reading" : "readings") and Halcyon can judge how accurate the map is." }
        let weak = p.points.filter { $0.rssi < -70 }
        if weak.isEmpty { return m.covered < 0.6 ? "Good everywhere you measured. Parts of the home are still unmeasured." : "Good signal everywhere you measured. No need to move anything." }
        let best = p.points.max { $0.rssi < $1.rssi }!, cx = weak.map(\.x).reduce(0, +) / Double(weak.count), cy = weak.map(\.y).reduce(0, +) / Double(weak.count)
        let dx = cx - best.x, dy = cy - best.y
        let side = abs(dx) > abs(dy) ? (dx > 0 ? "right" : "left") : (dy > 0 ? "bottom" : "top")
        return "\(weak.count) of \(p.points.count) spots are weak, mostly towards the \(side) of the plan. Moving the router that way, high up and in the open, is the first thing to try. If it cannot move, a wired access point there beats a repeater."
    }
}

struct MapPage: View {
    @Environment(Monitor.self) private var m
    @Environment(RoomMapModel.self) private var r
    @State private var sure = false
    var body: some View {
        Page(title: "Room Map", lead: "Walk around with your Mac and click where you are standing. Each click takes six readings over two seconds.") {
            HStack(spacing: 12) {
                if r.current == nil { Button("Start a map") { r.new() }.buttonStyle(Primary()); Button("Use a floor plan…") { r.importFloor() }.buttonStyle(Quiet()) } else {
                    TextField("Name", text: Binding(get: { r.current?.name ?? "" }, set: { r.rename($0) })).textFieldStyle(.roundedBorder).frame(width: 170)
                    Button("Floor plan…") { r.importFloor() }.buttonStyle(Quiet())
                    Button("Undo last") { r.undo() }.buttonStyle(Quiet()).disabled(r.current?.points.isEmpty ?? true)
                    Menu("Maps") { ForEach(r.plans) { p in Button(p.name) { r.open(p) } }; Divider(); Button("New map") { r.new() }; Button("Delete this map…", role: .destructive) { sure = true } }.fixedSize()
                }
                Spacer()
                Figure(label: "Signal here", value: m.link.rssi.map { "\(Int($0))" } ?? "–", unit: "dBm", size: 20)
            }
            if let p = r.problem { Banner(symbol: "exclamationmark.triangle", color: Ink.fair, text: p) }
            if r.current == nil { Waiting(symbol: "map", title: "Find the weak corner", points: ["Stand somewhere, click there on the plan, repeat in each room", "Halcyon fills in what lies between, and says how sure it is", "Places it knows nothing about stay blank"]) }
            if let p = r.current {
                canvas(p)
                legend
                Card {
                    HStack(spacing: 34) {
                        Figure(label: "Readings", value: "\(p.points.count)"); Figure(label: "Covered", value: r.map.map { "\(Int($0.covered * 100))" } ?? "0", unit: "%")
                        Figure(label: "Weak", value: r.map.map { "\(Int($0.weak * 100))" } ?? "–", unit: "% of covered"); Figure(label: "Typical error", value: r.map?.typical_error.map { String(format: "±%.1f", $0) } ?? "–", unit: "dB"); Spacer()
                    }
                    Text(r.advice).font(.body13).fixedSize(horizontal: false, vertical: true)
                    Note("Typical error is found by hiding each reading and predicting it from the others. Blank areas were not measured.")
                }
            }
        }
        .task { await r.load() }
        .confirmationDialog("Delete this map?", isPresented: $sure) { Button("Delete", role: .destructive) { r.delete() } } message: { Text("Its readings and floor plan copy are removed. This cannot be undone.") }
    }
    private func canvas(_ p: Plan) -> some View {
        GeometryReader { g in
            ZStack {
                Ink.card
                if let f = r.floor { Image(nsImage: f).resizable().opacity(0.85) } else { grid }
                if let c = r.picture { Image(decorative: c, scale: 1).resizable().interpolation(.high).blendMode(r.floor == nil ? .normal : .multiply).transition(.opacity) }
                ForEach(p.points) { q in
                    Text("\(Int(q.rssi))").font(.system(size: 10, weight: .semibold)).monospacedDigit().foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.black.opacity(0.55), in: Capsule()).position(x: q.x * g.size.width, y: q.y * g.size.height).accessibilityLabel("Reading \(Int(q.rssi)) dBm").transition(.scale.combined(with: .opacity))
                }
                if let c = r.measuring { ProgressView().controlSize(.small).padding(8).background(Ink.card, in: Circle()).position(x: c.x * g.size.width, y: c.y * g.size.height) }
                if p.points.isEmpty && r.measuring == nil { Text("Click where you are standing now.").font(.display(20)).foregroundStyle(Ink.soft) }
            }
            .contentShape(Rectangle())
            .onTapGesture { at in Task { await r.measure(at.x / g.size.width, at.y / g.size.height) } }
            .animation(.settle, value: p.points)
        }
        .aspectRatio(1 / p.aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous)).overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Ink.line))
        .accessibilityLabel("Map. Click to take a reading where you stand.")
    }
    private var grid: some View {
        Canvas { c, s in
            var p = Path(); let k: CGFloat = s.width / 20
            for x in stride(from: k, to: s.width, by: k) { p.move(to: .init(x: x, y: 0)); p.addLine(to: .init(x: x, y: s.height)) }
            for y in stride(from: k, to: s.height, by: k) { p.move(to: .init(x: 0, y: y)); p.addLine(to: .init(x: s.width, y: y)) }
            c.stroke(p, with: .color(Ink.line.opacity(0.6)), lineWidth: 0.5)
        }.accessibilityHidden(true)
    }
    private var legend: some View {
        HStack(spacing: 10) {
            Note("Weak −85")
            LinearGradient(colors: stride(from: -85.0, through: -35, by: 5).map { let c = RoomMapModel.tint($0); return Color(red: c.0, green: c.1, blue: c.2) }, startPoint: .leading, endPoint: .trailing).frame(width: 180, height: 7).clipShape(Capsule())
            Note("−35 strong, in dBm")
        }
    }
}
