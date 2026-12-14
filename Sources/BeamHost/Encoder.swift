import Foundation
import VideoToolbox
import CoreMedia
import BeamCore

/// Hardware H.264/HEVC encoder tuned for latency: no B-frames, real-time,
/// low-latency rate control, keyframes on demand.
final class Encoder {
    let codec: Codec
    let queue: DispatchQueue            // capture + encode run here, in order
    private var session: VTCompressionSession?
    private var forceKey = true
    private var lastBuffer: CVPixelBuffer?
    /// (isKeyframe, formatPayload (only for keyframes), AVCC frame bytes)
    var onOutput: ((Bool, Data, Data, UInt64) -> Void)?  // isKey, format, frame, captureNs

    init(codec: Codec, queue: DispatchQueue) {
        self.codec = codec
        self.queue = queue
    }

    func setup(width: Int, height: Int, fps: Int, bitrate: Int) throws {
        invalidate()
        let type = codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        func make(_ spec: [CFString: Any]?) -> VTCompressionSession? {
            var s: VTCompressionSession?
            let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: type, encoderSpecification: spec as CFDictionary?,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            return st == noErr ? s : nil
        }
        let lowLatency: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        let ll = make(lowLatency)
        lowLatencyMode = ll != nil
        guard let s = ll ?? make(nil) else {
            throw NSError(domain: "Beam", code: 1, userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed"])
        }
        func set(_ k: CFString, _ v: CFTypeRef) {
            let st = VTSessionSetProperty(s, key: k, value: v)
            if st != noErr { log("encoder: property \(k) not set (\(st))") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel,
            codec == .h264 ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (fps * 10) as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        forceKey = true
        log("encoder: \(codec) \(width)x\(height)@\(fps) \(bitrate / 1_000_000) Mbps, low-latency RC: \(lowLatencyMode)")
    }

    /// Live bitrate change (adaptive rate control). Call on `queue`.
    func setBitrate(_ bps: Int) {
        guard let s = session else { return }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
    }

    func invalidate() {
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
        lastBuffer = nil
        paused = false
        heldFrame = false
        lastPTS = .zero
    }

    /// Call on `queue`.
    // capture → encoded-frame latency, ms (reset by stats())
    private var latSum = 0.0, latMax = 0.0, latN = 0
    private(set) var lowLatencyMode = false

    func stats() -> String {
        defer { latSum = 0; latMax = 0; latN = 0 }
        guard latN > 0 else { return "no frames" }
        return String(format: "encode %.1f ms avg / %.1f max over %d frames", latSum / Double(latN), latMax, latN)
    }

    /// Flow control gate (set on `queue`). While paused, new captures are held, not encoded:
    /// the reference chain stays intact, so no keyframe is needed when the link recovers.
    var paused = false {
        didSet {
            guard oldValue, !paused, heldFrame, let pb = lastBuffer else { return }
            heldFrame = false
            encode(pb, captured: lastCaptured)
        }
    }
    private var heldFrame = false
    private var lastCaptured: CMTime?
    private var lastPTS = CMTime.zero
    private(set) var held = 0

    func takeHeld() -> Int { defer { held = 0 }; return held }

    func encode(_ pb: CVPixelBuffer, captured: CMTime? = nil) {
        guard let s = session else { return }
        lastBuffer = pb
        lastCaptured = captured
        if paused && !forceKey { heldFrame = true; held += 1; return }
        let props: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        forceKey = false
        var pts = captured ?? CMClockGetTime(CMClockGetHostTimeClock())
        if pts <= lastPTS { pts = CMClockGetTime(CMClockGetHostTimeClock()) }
        lastPTS = pts
        VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard status == noErr, let sb, let self else { return }
            let ms = (CMClockGetTime(CMClockGetHostTimeClock()) - pts).seconds * 1000
            self.queue.async { self.latSum += ms; self.latMax = max(self.latMax, ms); self.latN += 1 }
            self.emit(sb)
        }
    }

    /// Next frame is a keyframe. The screen may be static (no new frames),
    /// so re-encode the last captured buffer right away.
    func requestKeyframe() {
        queue.async {
            self.forceKey = true
            if let pb = self.lastBuffer { self.encode(pb) }
        }
    }

    private func emit(_ sb: CMSampleBuffer) {
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = arr.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        var format = Data()
        if isKey, let desc = sb.formatDescription { format = formatPayload(desc) }
        guard let bb = sb.dataBuffer else { return }
        let len = CMBlockBufferGetDataLength(bb)
        var frame = Data(count: len)
        frame.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
        let pts = sb.presentationTimeStamp
        let ns = pts.isValid ? UInt64(max(0, pts.seconds) * 1e9) : 0
        onOutput?(isKey, format, frame, ns)
    }

    private func formatPayload(_ desc: CMFormatDescription) -> Data {
        var count = 0
        var nalLen: Int32 = 4
        var sets: [Data] = []
        let get: (Int, UnsafeMutablePointer<UnsafePointer<UInt8>?>?, UnsafeMutablePointer<Int>?,
                  UnsafeMutablePointer<Int>?, UnsafeMutablePointer<Int32>?) -> OSStatus = { i, p, s, c, n in
            self.codec == .h264
                ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: i, parameterSetPointerOut: p,
                                                                     parameterSetSizeOut: s, parameterSetCountOut: c, nalUnitHeaderLengthOut: n)
                : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(desc, parameterSetIndex: i, parameterSetPointerOut: p,
                                                                     parameterSetSizeOut: s, parameterSetCountOut: c, nalUnitHeaderLengthOut: n)
        }
        _ = get(0, nil, nil, &count, &nalLen)
        for i in 0..<count {
            var p: UnsafePointer<UInt8>?
            var size = 0
            if get(i, &p, &size, nil, nil) == noErr, let p { sets.append(Data(bytes: p, count: size)) }
        }
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        var w = ByteWriter()
        w.u8(codec.rawValue)
        w.u32(UInt32(dims.width))
        w.u32(UInt32(dims.height))
        w.u8(UInt8(nalLen))
        w.u8(UInt8(sets.count))
        for s in sets { w.u16(UInt16(s.count)); w.bytes(s) }
        return w.data
    }
}
