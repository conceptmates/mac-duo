import Foundation
import CoreGraphics
import CVirtualDisplay
import BeamCore

/// An extra display on this Mac, sized to one viewer's screen (like a Sidecar iPad).
/// It exists for as long as this object does.
final class VirtualDisplay {
    private var display: CGVirtualDisplay? // main thread only
    let displayID: CGDirectDisplayID
    let request: DisplayRequest
    private let points: (w: Int, h: Int), pixels: (w: Int, h: Int)
    /// False once macOS took the display away on its own.
    private(set) var alive = true

    /// Biggest size we'll make (5K). Bigger than that and the direct link can't keep up anyway.
    static let vendor: UInt32 = 0x4D44 // "MD"
    static let maxPixels = (w: 5120, h: 2880)

    init?(for req: DisplayRequest, serial: UInt32) {
        var px = (w: req.pixelWidth, h: req.pixelHeight)
        var pt = (w: req.pointWidth, h: req.pointHeight)
        if px.w > Self.maxPixels.w || px.h > Self.maxPixels.h {
            let f = min(Double(Self.maxPixels.w) / Double(px.w), Double(Self.maxPixels.h) / Double(px.h))
            px = (Int(Double(px.w) * f), Int(Double(px.h) * f))
            pt = (Int(Double(pt.w) * f), Int(Double(pt.h) * f))
        }
        px = (px.w & ~1, px.h & ~1)
        pt = (pt.w & ~1, pt.h & ~1)
        guard px.w >= 640, px.h >= 480, pt.w > 0, pt.h > 0 else { return nil }
        let hiDPI = req.hiDPI

        let d = CGVirtualDisplayDescriptor()
        d.queue = DispatchQueue.main
        d.name = "Mac Duo – \(req.viewerName)"
        d.maxPixelsWide = UInt32(px.w)
        d.maxPixelsHigh = UInt32(px.h)
        // Real size from the viewer keeps text the size it is on that screen; guess ~110 dpi otherwise.
        let mm = req.mmWidth > 0 && req.mmHeight > 0
            ? CGSize(width: req.mmWidth, height: req.mmHeight)
            : CGSize(width: Double(pt.w) * 25.4 / 110, height: Double(pt.h) * 25.4 / 110)
        d.sizeInMillimeters = mm
        d.vendorID = Self.vendor
        d.productID = 0x0001
        d.serialNum = serial
        let gone = Gone()
        d.terminationHandler = { _, _ in log("virtual display: terminated by the system"); gone.fire() }
        guard let v = CGVirtualDisplay(descriptor: d) else { return nil }

        let s = CGVirtualDisplaySettings()
        s.hiDPI = hiDPI ? 1 : 0
        s.modes = [CGVirtualDisplayMode(width: UInt(pt.w), height: UInt(pt.h), refreshRate: Double(max(30, req.fps)))]
        guard v.apply(s), v.displayID != 0 else { return nil }
        display = v
        displayID = v.displayID
        request = req
        points = pt
        pixels = px
        gone.handler = { [weak self] in self?.alive = false }
        log("virtual display \(displayID) created for \(req.viewerName)")
    }

    private final class Gone {
        var handler: (() -> Void)?
        func fire() { handler?() }
    }

    /// Same Mac + same size → same serial, so macOS remembers where the display sits.
    static func serial(for req: DisplayRequest) -> UInt32 {
        var h: UInt32 = 2166136261
        for b in "\(req.viewerID)|\(req.pixelWidth)x\(req.pixelHeight)".utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return max(1, h)
    }

    /// A new display has no modes for a moment. Wait until it does, then pick the right one:
    /// macOS starts a HiDPI virtual display in its 1x mode, so the 2x one is chosen explicitly.
    func prepare(timeout: Double = 5) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        var asked = false
        while Date() < end {
            if !alive { return false }
            if let m = CGDisplayCopyDisplayMode(displayID), m.pixelWidth > 1 {
                if !request.hiDPI || (m.width == points.w && m.pixelWidth > m.width) {
                    log("virtual display \(displayID) for \(request.viewerName): \(m.width)x\(m.height) pt, \(m.pixelWidth)x\(m.pixelHeight) px")
                    return true
                }
                if !asked { asked = await MainActor.run { Self.selectMode(displayID, points: points, pixels: pixels) } }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // A 1x picture is better than none.
        let m = CGDisplayCopyDisplayMode(displayID)
        log("virtual display \(displayID): no 2x mode after \(Int(timeout)) s, using \(m?.pixelWidth ?? 0)x\(m?.pixelHeight ?? 0)")
        return (m?.pixelWidth ?? 0) > 1
    }

    /// False while the mode isn't there yet (try again).
    private static func selectMode(_ id: CGDirectDisplayID, points: (w: Int, h: Int), pixels: (w: Int, h: Int)) -> Bool {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode],
              let mode = modes.first(where: { $0.width == points.w && $0.height == points.h && $0.pixelWidth == pixels.w })
                ?? modes.first(where: { $0.width == points.w && $0.pixelWidth > $0.width }) else { return false }
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
        let err = CGCompleteDisplayConfiguration(cfg, .forSession)
        if err != .success { log("virtual display: mode switch failed (\(err.rawValue))") }
        return err == .success
    }

    /// Removes the display; its windows move back to another one. Call on main.
    func close() {
        guard display != nil else { return }
        alive = false
        display = nil
        log("virtual display \(displayID) removed")
    }
}

/// Safety net. Making displays over and over wedges WindowServer, and then no app on this Mac
/// can open until it is reset (it happened after 153 of them). Whatever goes wrong, stop long
/// before that. Kept on disk so relaunching the host doesn't start the count again.
enum DisplayBudget {
    static let perTenMinutes = 6, perBoot = 25

    private static var bootID: String {
        var n = 0
        sysctlbyname("kern.bootsessionuuid", nil, &n, nil, 0)
        var buf = [CChar](repeating: 0, count: max(1, n))
        sysctlbyname("kern.bootsessionuuid", &buf, &n, nil, 0)
        return String(cString: buf)
    }

    static func take() -> Bool {
        let d = UserDefaults.standard, now = Date().timeIntervalSince1970, boot = bootID
        var made = d.string(forKey: "displayBoot") == boot ? (d.array(forKey: "displaysMade") as? [Double] ?? []) : []
        guard made.count < perBoot, made.filter({ abs(now - $0) < 600 }).count < perTenMinutes else { return false }
        made.append(now)
        d.set(boot, forKey: "displayBoot")
        d.set(made, forKey: "displaysMade")
        return true
    }
}
