// Mac Duo app icon: two displays joined by a signal arc on a macOS squircle.
//   swiftc -O tools/icon.swift -o icon && ./icon out.png [viewer|host]
// Renders 1024×1024 on Apple's icon grid (824 pt body, 100 pt margin).
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let host = CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "host"
let S: CGFloat = 1024

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let cg = NSGraphicsContext.current!.cgContext

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}

// --- body: squircle with drop shadow + vertical gradient
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.35))
cg.addPath(squircle); cg.setFillColor(color(0x0B1E3A)); cg.fillPath()
cg.restoreGState()

// Viewer: deep blue → teal. Host: indigo → violet (same mark, tells them apart in the Dock).
let (top, bottom): (UInt32, UInt32) = host ? (0x6D5BF5, 0x241A6B) : (0x1FC8C4, 0x0E3B8C)
cg.saveGState()
cg.addPath(squircle); cg.clip()
let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
cg.drawLinearGradient(grad, start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
// soft top sheen
let sheen = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
cg.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 560), options: [])
cg.restoreGState()

// --- two displays
func display(centerX x: CGFloat, mirrored: Bool) {
    let w: CGFloat = 278, h: CGFloat = 196, y: CGFloat = 392
    let frame = CGRect(x: x - w / 2, y: y, width: w, height: h)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: color(0x000000, 0.28))
    cg.addPath(CGPath(roundedRect: frame, cornerWidth: 26, cornerHeight: 26, transform: nil))
    cg.setFillColor(color(0xFFFFFF)); cg.fillPath()
    cg.restoreGState()
    // screen
    let screen = frame.insetBy(dx: 15, dy: 15)
    cg.saveGState()
    cg.addPath(CGPath(roundedRect: screen, cornerWidth: 13, cornerHeight: 13, transform: nil)); cg.clip()
    let sg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [color(top, 0.95), color(bottom)] as CFArray, locations: [0, 1])!
    cg.drawLinearGradient(sg, start: CGPoint(x: screen.minX, y: screen.maxY), end: CGPoint(x: screen.maxX, y: screen.minY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // the same window on both screens = "mirrored"
    let win = CGRect(x: screen.midX - 62, y: screen.midY - 36, width: 124, height: 78)
    cg.addPath(CGPath(roundedRect: win, cornerWidth: 10, cornerHeight: 10, transform: nil))
    cg.setFillColor(color(0xFFFFFF, 0.9)); cg.fillPath()
    cg.setFillColor(color(bottom, 0.55))
    cg.fill(CGRect(x: win.minX, y: win.maxY - 16, width: win.width, height: 16).insetBy(dx: 0, dy: 0))
    cg.restoreGState()
    // stand
    cg.setFillColor(color(0xFFFFFF, 0.95))
    cg.fill(CGRect(x: x - 19, y: y - 40, width: 38, height: 42))
    cg.addPath(CGPath(roundedRect: CGRect(x: x - 66, y: y - 54, width: 132, height: 18), cornerWidth: 9, cornerHeight: 9, transform: nil))
    cg.fillPath()
}
display(centerX: 512 - 152, mirrored: false)
display(centerX: 512 + 152, mirrored: true)

// --- signal arc linking them (direct link)
let c = CGPoint(x: 512, y: 640)
cg.setLineCap(.round)
for (i, r) in [CGFloat(46), 92, 138].enumerated() {
    cg.setStrokeColor(color(0xFFFFFF, 1 - CGFloat(i) * 0.22))
    cg.setLineWidth(24)
    cg.addArc(center: c, radius: r, startAngle: .pi * 0.22, endAngle: .pi * 0.78, clockwise: false)
    cg.strokePath()
}
cg.setFillColor(color(0xFFFFFF))
cg.fillEllipse(in: CGRect(x: c.x - 17, y: c.y - 17, width: 34, height: 34))

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
