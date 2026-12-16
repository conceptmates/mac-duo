import Foundation
import ScreenCaptureKit
import CoreMedia

/// Captures one display (main or a virtual one) with ScreenCaptureKit and hands complete frames to `onFrame`.
final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    private let lock = NSLock()
    private var _stream: SCStream?
    private var stream: SCStream? {
        get { lock.lock(); defer { lock.unlock() }; return _stream }
        set { lock.lock(); _stream = newValue; lock.unlock() }
    }
    let queue: DispatchQueue
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var showsCursor = false
    var onStop: ((Error) -> Void)?
    private(set) var displayID: CGDirectDisplayID = CGMainDisplayID()

    init(queue: DispatchQueue) { self.queue = queue }

    var isRunning: Bool { stream != nil }

    /// Fails if macOS won't let us capture. Asked before making a display nobody could see.
    static func checkAccess() async throws {
        _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    /// `ready` gets the encoded size (pixels, even numbers) before the first frame can arrive:
    /// a still screen may only ever produce that one frame, so the encoder must exist by then.
    /// `display` nil = the main display. A just-created virtual display can take a moment to show up.
    func start(display wanted: CGDirectDisplayID? = nil, maxWidth: Int, fps: Int,
               ready: (Int, Int) throws -> Void) async throws {
        let target = wanted ?? CGMainDisplayID()
        var found: SCDisplay?
        for _ in 0..<30 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            found = content.displays.first(where: { $0.displayID == target }) ?? (wanted == nil ? content.displays.first : nil)
            if found != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let display = found else {
            throw NSError(domain: "Beam", code: 2, userInfo: [NSLocalizedDescriptionKey: "no display to capture"])
        }
        displayID = display.displayID
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        var w = mode?.pixelWidth ?? display.width
        var h = mode?.pixelHeight ?? display.height
        if w > maxWidth { h = h * maxWidth / w; w = maxWidth }
        w &= ~1; h &= ~1
        guard w > 1, h > 1 else {
            throw NSError(domain: "Beam", code: 2, userInfo: [NSLocalizedDescriptionKey: "the display is not ready"])
        }

        let cfg = SCStreamConfiguration()
        cfg.width = w
        cfg.height = h
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.queueDepth = 8 // encoder + kept last frame hold surfaces; a small pool starves capture
        cfg.showsCursor = showsCursor

        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try ready(w, h)
        try await s.startCapture()
        stream = s
        log("capture: display \(display.displayID) \(w)x\(h)@\(fps)")
    }

    func stop() {
        guard let s = stream else { return }
        stream = nil
        s.stopCapture { _ in }
        log("capture: stopped")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        onFrame?(pb, sb.presentationTimeStamp)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("capture: stopped with error \(error.localizedDescription)")
        guard self.stream === stream else { return } // an old one, already replaced or stopped
        self.stream = nil
        onStop?(error)
    }
}
