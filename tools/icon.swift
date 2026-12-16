// Mac Duo app icon: one plain MacBook on a macOS squircle.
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

// --- the MacBook: a white lid with the background showing through as its screen, and the base
func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil) }
cg.setFillColor(color(0xFFFFFF))

let lid = CGRect(x: 272, y: 400, width: 480, height: 316)
cg.addPath(rounded(lid, 40))
cg.addPath(rounded(lid.insetBy(dx: 32, dy: 32), 14))
cg.fillPath(using: .evenOdd)

// Base: wider than the lid, round at the bottom, with the notch you open it by.
let base = CGRect(x: 200, y: 324, width: 624, height: 48)
let slab = CGMutablePath()
slab.move(to: CGPoint(x: base.minX, y: base.maxY))
slab.addLine(to: CGPoint(x: base.maxX, y: base.maxY))
slab.addArc(tangent1End: CGPoint(x: base.maxX, y: base.minY), tangent2End: CGPoint(x: base.midX, y: base.minY), radius: 40)
slab.addArc(tangent1End: CGPoint(x: base.minX, y: base.minY), tangent2End: CGPoint(x: base.minX, y: base.maxY), radius: 40)
slab.closeSubpath()
let notch = CGMutablePath()
notch.addRoundedRect(in: CGRect(x: 512 - 66, y: base.maxY - 18, width: 132, height: 40), cornerWidth: 16, cornerHeight: 16)
cg.addPath(slab.subtracting(notch))
cg.fillPath()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
