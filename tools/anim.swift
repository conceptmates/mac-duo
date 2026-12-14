// Test animation: a square sliding across a small window at display rate, for N seconds.
import AppKit
let secs = Double(CommandLine.arguments.dropFirst().first ?? "8") ?? 8
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
w.title = "Beam animation test"
w.level = .floating
let box = NSView(frame: NSRect(x: 0, y: 30, width: 160, height: 160))
box.wantsLayer = true
box.layer?.backgroundColor = NSColor.systemOrange.cgColor
w.contentView?.addSubview(box)
w.orderFrontRegardless()
let t0 = Date()
let dl = w.contentView!.displayLink(target: box, selector: #selector(NSView.setNeedsDisplay(_:)))
_ = dl
Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { _ in
    let t = Date().timeIntervalSince(t0)
    if t > secs { app.terminate(nil) }
    let x = (sin(t * 2 * .pi / 1.5) * 0.5 + 0.5) * 740
    box.frame.origin.x = x
}
app.run()
