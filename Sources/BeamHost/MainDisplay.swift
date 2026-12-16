import AppKit
import ApplicationServices
import CoreGraphics

/// Makes a viewer's virtual display this Mac's main one (menu bar, Dock, all windows), with the
/// Mac's own monitor mirroring it, and back. Both then show the same picture, at the viewer's
/// size, so no window is ever out of the viewer's reach. Everything here runs on `queue`.
enum MainDisplay {
    static let queue = DispatchQueue(label: "beam.main-display", qos: .userInitiated)
    /// The display that was main before any viewer took over.
    private static var home: CGDirectDisplayID?
    private static var homeBounds = CGRect.zero
    /// Where windows were before that, so they go back exactly there.
    private static var original: [(window: AXUIElement, frame: CGRect)] = []

    private static var remembered = false
    /// The display that already got its windows. Another viewer or a reconnect must not move them again.
    private static var given: CGDirectDisplayID?

    /// Note the monitor and where its windows are, before anything moves them.
    static func remember() {
        let now = CGMainDisplayID()
        guard !isOurs(now) else { return }
        home = now
        homeBounds = CGDisplayBounds(now)
        original = windowsOn(homeBounds)
        remembered = true
    }

    /// `switched` runs as soon as the display is the main one, before windows are tidied up.
    static func give(to id: CGDirectDisplayID, switched: () -> Void) {
        defer { switched() } // also when there was nothing to do or it failed: don't keep anyone waiting
        let old = CGMainDisplayID()
        guard online().contains(id) else { return }
        if !remembered { remember() }
        remembered = false
        let monitors = online().filter { !isOurs($0) }
        // macOS remembers a display it has seen before and may have put everything in place already.
        let ready = old == id && monitors.allSatisfy { CGDisplayMirrorsDisplay($0) == id }
        let src = isOurs(old) && old != id ? CGDisplayBounds(old) : homeBounds
        let windows = isOurs(old) && old != id ? windowsOn(src) : original
        if ready, given == id { return }
        guard ready || configure(main: id, mirrored: true) else { return }
        given = id
        switched()
        let dst = CGDisplayBounds(id)
        let n = place(windows.map { ($0.window, fitted($0.frame, from: src, to: dst)) }, on: dst)
        log("main display: now \(id) (was \(old)), monitor mirrors it: \(monitors.allSatisfy { CGDisplayMirrorsDisplay($0) == id }), moved \(n) of \(windows.count) windows")
    }

    static func giveBack(from id: CGDirectDisplayID) {
        if given == id { given = nil }
        guard CGMainDisplayID() == id else { return }
        let ids = online()
        guard let target = home.flatMap({ ids.contains($0) ? $0 : nil }) ?? ids.first(where: { !isOurs($0) }) else {
            return // no monitor attached: the virtual display is all there is
        }
        let src = CGDisplayBounds(id)
        let windows = windowsOn(src)
        guard configure(main: target, mirrored: false) else { return }
        let dst = CGDisplayBounds(target)
        let n = place(windows.map { w in
            (w.window, original.first { CFEqual($0.window, w.window) }?.frame ?? fitted(w.frame, from: src, to: dst))
        }, on: dst)
        original.removeAll()
        log("main display: back to \(target), moved \(n) windows")
    }

    private static func isOurs(_ id: CGDirectDisplayID) -> Bool { CGDisplayVendorNumber(id) == VirtualDisplay.vendor }

    private static func online() -> [CGDirectDisplayID] {
        var n: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }

    /// The main display is the one at (0, 0); the others line up to its right. `mirrored`: this
    /// Mac's own monitors copy it, otherwise they are separate screens. All in one change, so
    /// windows aren't thrown around by steps in between.
    private static func configure(main id: CGDirectDisplayID, mirrored: Bool) -> Bool {
        func apply(mirror: Bool) -> CGError {
            var c: CGDisplayConfigRef?
            let e = CGBeginDisplayConfiguration(&c)
            guard e == .success else { return e }
            CGConfigureDisplayMirrorOfDisplay(c, id, kCGNullDirectDisplay)
            CGConfigureDisplayOrigin(c, id, 0, 0)
            var x = Int32(id == home && homeBounds.width > 0 ? homeBounds.width : CGDisplayBounds(id).width)
            for d in online() where d != id {
                if mirror, !isOurs(d) { CGConfigureDisplayMirrorOfDisplay(c, d, id); continue }
                CGConfigureDisplayMirrorOfDisplay(c, d, kCGNullDirectDisplay)
                CGConfigureDisplayOrigin(c, d, x, 0)
                x += Int32(CGDisplayBounds(d).width)
            }
            return CGCompleteDisplayConfiguration(c, .forSession)
        }
        var err = apply(mirror: mirrored)
        if err != .success, mirrored {
            log("main display: the monitor can't mirror it (\(err.rawValue)); it stays a second display")
            err = apply(mirror: false)
        }
        for _ in 0..<30 where CGMainDisplayID() != id { usleep(100_000) }
        guard err == .success, CGMainDisplayID() == id else {
            log("main display: macOS refused to make \(id) the main one (\(err.rawValue))")
            return false
        }
        usleep(500_000)
        return true
    }

    private static func windowsOn(_ area: CGRect) -> [(window: AXUIElement, frame: CGRect)] {
        guard AXIsProcessTrusted() else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        let pids = DispatchQueue.main.sync {
            NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != me }.map(\.processIdentifier)
        }
        var found: [(window: AXUIElement, frame: CGRect)] = []
        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.5) // a hung app must not hold up the rest
            for w in copy(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
                if copy(w, "AXFullScreen") as? Bool == true || copy(w, kAXMinimizedAttribute) as? Bool == true { continue }
                AXUIElementSetMessagingTimeout(w, 0.3)
                if let f = frame(w), area.contains(CGPoint(x: f.midX, y: f.midY)) { found.append((w, f)) }
            }
        }
        return found
    }

    /// Same place on the other display, kept on screen and below the menu bar.
    private static func fitted(_ f: CGRect, from src: CGRect, to dst: CGRect) -> CGRect {
        let w = min(f.width, dst.width), h = min(f.height, dst.height - 30)
        return CGRect(x: dst.minX + min(max(0, f.minX - src.minX), dst.width - w),
                      y: dst.minY + min(max(30, f.minY - src.minY), dst.height - h), width: w, height: h)
    }

    /// macOS keeps shuffling windows for a few seconds after a display change, so look again and
    /// bring back any that were pulled off `screen`. Where they are on it is left alone then.
    private static func place(_ windows: [(AXUIElement, CGRect)], on screen: CGRect) -> Int {
        var moved = Set<Int>()
        let end = Date().addingTimeInterval(6)
        for pass in 0..<8 where Date() < end {
            for (i, (w, target)) in windows.enumerated() {
                guard let now = frame(w) else { continue }
                let there = screen.contains(CGPoint(x: now.midX, y: now.midY))
                if pass == 0 ? now != target : !there, set(w, target) { moved.insert(i) }
            }
            usleep(600_000)
        }
        return moved.count
    }

    private static func copy(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private static func frame(_ w: AXUIElement) -> CGRect? {
        guard let p = copy(w, kAXPositionAttribute), let s = copy(w, kAXSizeAttribute) else { return nil }
        var o = CGPoint.zero, z = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &z) else { return nil }
        return CGRect(origin: o, size: z)
    }

    private static func set(_ w: AXUIElement, _ f: CGRect) -> Bool {
        var o = f.origin, z = f.size
        guard let p = AXValueCreate(.cgPoint, &o), let s = AXValueCreate(.cgSize, &z) else { return false }
        let ok = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, p) == .success
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, s)
        return ok
    }
}
