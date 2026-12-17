// Draws the app icon: a Wi-Fi signal rising over calm water, with its reflection below.
// build.sh runs it. By hand: swiftc -swift-version 5 mac/icon.swift -o /tmp/icon && /tmp/icon <out.iconset>
import AppKit

let out = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func rgb(_ h: Int, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a) }

func draw(_ px: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!, k = CGFloat(px) / 1024, small = px <= 32
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: k, y: k)
    func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient { CGGradient(colorsSpace: space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))! }
    func down(_ stops: [(CGFloat, CGColor)], _ from: CGFloat, _ to: CGFloat) { c.drawLinearGradient(gradient(stops), start: .init(x: 512, y: from), end: .init(x: 512, y: to), options: [.drawsAfterEndLocation, .drawsBeforeStartLocation]) }
    func glow(_ at: CGPoint, _ r: CGFloat, _ color: Int, _ a: CGFloat) { c.drawRadialGradient(gradient([(0, rgb(color, a)), (0.5, rgb(color, a * 0.32)), (1, rgb(color, 0))]), startCenter: at, startRadius: 0, endCenter: at, endRadius: r, options: []) }

    // Plate
    let box = CGRect(x: 100, y: 100, width: 824, height: 824), plate = CGPath(roundedRect: box, cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState(); c.setShadow(offset: .init(width: 0, height: -10 * k), blur: 26 * k, color: rgb(0, 0.38)); c.addPath(plate); c.setFillColor(rgb(0x0C2733)); c.fillPath(); c.restoreGState()
    c.saveGState(); c.addPath(plate); c.clip()

    let horizon: CGFloat = small ? 372 : 404, source = CGPoint(x: 512, y: horizon + (small ? 64 : 58))
    // Sky, lit from the horizon
    down([(0, rgb(0x081A26)), (0.55, rgb(0x0E3B4C)), (1, rgb(0x1E7188))], 924, horizon)
    glow(source, 470, 0x67D3EA, 0.42)
    glow(source, 210, 0xFFD9A0, 0.42)

    // Signal
    let radii: [CGFloat] = small ? [196, 352] : [140, 246, 352], width: CGFloat = small ? 92 : 57
    for (i, r) in radii.enumerated() {
        let arc = CGMutablePath(); arc.addArc(center: source, radius: r, startAngle: .pi * 0.25, endAngle: .pi * 0.75, clockwise: false)
        c.saveGState()
        c.addPath(arc); c.setLineWidth(width); c.setLineCap(.round); c.replacePathWithStrokedPath(); c.clip()
        let far = CGFloat(i) / CGFloat(radii.count - 1)
        down([(0, rgb(0xFFFFFF, 1 - far * 0.04)), (1, rgb(0x8FE3F6, 1 - far * 0.10))], source.y + r + width / 2, source.y + r * 0.62)
        c.restoreGState()
    }

    // Water
    c.saveGState(); c.clip(to: CGRect(x: 0, y: 0, width: 1024, height: horizon))
    down([(0, rgb(0x2F93AC)), (0.35, rgb(0x17586C)), (1, rgb(0x08222E))], horizon, 100)
    glow(.init(x: 512, y: horizon), 360, 0x9DEBFB, 0.34)
    c.restoreGState()
    // A hairline of light where water meets sky
    c.saveGState(); c.clip(to: CGRect(x: 100, y: horizon - (small ? 5 : 2), width: 824, height: small ? 10 : 4))
    c.drawLinearGradient(gradient([(0, rgb(0xD8F8FF, 0)), (0.5, rgb(0xFFFFFF, 0.9)), (1, rgb(0xD8F8FF, 0))]), start: .init(x: 130, y: 0), end: .init(x: 894, y: 0), options: [])
    c.restoreGState()

    // The same arcs, broken into ripples
    let ripples: [(y: CGFloat, w: CGFloat, a: CGFloat)] = small ? [(84, 330, 0.75), (176, 190, 0.45)] : [(60, 372, 0.80), (122, 270, 0.56), (180, 176, 0.38), (232, 92, 0.24)]
    let thick: CGFloat = small ? 46 : 26
    for (i, r) in ripples.enumerated() {
        let h = thick * (1 - CGFloat(i) * 0.13), x = 512 - r.w / 2 + (small ? 0 : [0, 16, -12, 6][i])
        c.addPath(CGPath(roundedRect: CGRect(x: x, y: horizon - r.y - h / 2, width: r.w, height: h), cornerWidth: h / 2, cornerHeight: h / 2, transform: nil))
        c.setFillColor(rgb(i == 0 ? 0xE9FBFF : 0xA9E7F5, r.a)); c.fillPath()
    }

    // The source: one warm point
    let d: CGFloat = small ? 74 : 54
    c.saveGState(); c.setShadow(offset: .zero, blur: 50 * k, color: rgb(0xFFC46B, 0.9))
    c.setFillColor(rgb(0xFFE3B3)); c.fillEllipse(in: .init(x: source.x - d, y: source.y - d, width: 2 * d, height: 2 * d)); c.restoreGState()
    c.saveGState(); c.addEllipse(in: .init(x: source.x - d, y: source.y - d, width: 2 * d, height: 2 * d)); c.clip()
    down([(0, rgb(0xFFF8EA)), (1, rgb(0xFFC978))], source.y + d, source.y - d); c.restoreGState()
    c.restoreGState()

    // Edge light
    if !small {
        c.saveGState(); c.addPath(CGPath(roundedRect: box.insetBy(dx: 2, dy: 2), cornerWidth: 184, cornerHeight: 184, transform: nil)); c.setLineWidth(4); c.replacePathWithStrokedPath(); c.clip()
        down([(0, rgb(0xFFFFFF, 0.22)), (0.4, rgb(0xFFFFFF, 0.06)), (1, rgb(0xFFFFFF, 0.02))], 924, 100); c.restoreGState()
    }
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

for s in [16, 32, 128, 256, 512] {
    for k in [1, 2] { try! draw(s * k).write(to: URL(fileURLWithPath: "\(out)/icon_\(s)x\(s)\(k == 2 ? "@2x" : "").png")) }
}
