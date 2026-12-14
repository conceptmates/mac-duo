import Foundation
import ScreenCaptureKit
import CoreMedia

/// Captures the main display with ScreenCaptureKit and hands complete frames to `onFrame`.
final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    let queue: DispatchQueue
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var showsCursor = false
    var onStop: ((Error) -> Void)?
    private(set) var displayID: CGDirectDisplayID = CGMainDisplayID()

    init(queue: DispatchQueue) { self.queue = queue }

    var isRunning: Bool { stream != nil }

    /// Returns the encoded size (pixels, even numbers).
    func start(maxWidth: Int, fps: Int) async throws -> (Int, Int) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let main = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else {
            throw NSError(domain: "Beam", code: 2, userInfo: [NSLocalizedDescriptionKey: "no display to capture"])
        }
        displayID = display.displayID
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        var w = mode?.pixelWidth ?? display.width
        var h = mode?.pixelHeight ?? display.height
        if w > maxWidth { h = h * maxWidth / w; w = maxWidth }
        w &= ~1; h &= ~1

        let cfg = SCStreamConfiguration()
        cfg.width = w
        cfg.height = h
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.queueDepth = 8 // encoder + kept last frame hold surfaces; a small pool starves capture
        cfg.showsCursor = showsCursor

        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        log("capture: display \(display.displayID) \(w)x\(h)@\(fps)")
        return (w, h)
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
        self.stream = nil
        onStop?(error)
    }
}
