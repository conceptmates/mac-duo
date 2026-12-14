// Heavy test: near-full-screen window with 40 moving colored boxes (lots of changed pixels per frame).
import AppKit
let secs = Double(CommandLine.arguments.dropFirst().first ?? "10") ?? 10
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let f = NSScreen.main!.visibleFrame.insetBy(dx: 40, dy: 40)
let w = NSWindow(contentRect: f, styleMask: [.titled], backing: .buffered, defer: false)
w.title = "Beam heavy animation test"
w.level = .floating
let root = w.contentView!
var boxes: [NSView] = []
for i in 0..<40 {
    let b = NSView(frame: NSRect(x: 0, y: 0, width: 140, height: 140))
    b.wantsLayer = true
    b.layer?.backgroundColor = NSColor(hue: CGFloat(i) / 40, saturation: 0.8, brightness: 0.9, alpha: 1).cgColor
    root.addSubview(b); boxes.append(b)
}
w.orderFrontRegardless()
let t0 = Date()
Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { _ in
    let t = Date().timeIntervalSince(t0)
    if t > secs { app.terminate(nil) }
    for (i, b) in boxes.enumerated() {
        let p = Double(i) * 0.37
        b.frame.origin = NSPoint(x: (sin(t * 1.3 + p) * 0.5 + 0.5) * (f.width - 140), y: (cos(t * 1.7 + p * 1.3) * 0.5 + 0.5) * (f.height - 180))
    }
}
app.run()
