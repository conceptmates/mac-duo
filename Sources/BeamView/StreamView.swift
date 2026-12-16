import AppKit
import AVFoundation
import CoreMedia
import BeamCore

/// Shows the hardware-decoded stream and turns local mouse input into events for the host.
final class StreamView: NSView {
    let videoLayer = AVSampleBufferDisplayLayer()
    var videoSize = CGSize(width: 16, height: 9)
    var sendInput: ((Data) -> Void)?
    private var format: CMVideoFormatDescription?
    private var formatBytes = Data()
    var onNeedKeyframe: (() -> Void)?

    private static let blankCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 1, height: 1))
        return NSCursor(image: img, hotSpot: .zero)
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = NSColor.black.cgColor
        registerForDraggedTypes([.fileURL])
        toast.isBezeled = false
        toast.isEditable = false
        toast.drawsBackground = true
        toast.backgroundColor = NSColor.black.withAlphaComponent(0.72)
        toast.textColor = .white
        toast.font = .systemFont(ofSize: 13, weight: .medium)
        toast.alignment = .center
        toast.wantsLayer = true
        toast.layer?.cornerRadius = 8
        toast.isHidden = true
        addSubview(toast)
        hud.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        hud.frame.origin = CGPoint(x: (frame.width - TransferHUD.size.width) / 2, y: 20)
        addSubview(hud)
    }

    let hud = TransferHUD(frame: .zero)

    // MARK: Message while there is no picture

    private let messageTitle = NSTextField(labelWithString: "")
    private let messageDetail = NSTextField(wrappingLabelWithString: "")
    private lazy var messageBox: NSStackView = {
        messageTitle.font = .systemFont(ofSize: 22, weight: .semibold)
        messageTitle.textColor = .white
        messageTitle.alignment = .center
        messageDetail.font = .systemFont(ofSize: 14)
        messageDetail.textColor = NSColor.white.withAlphaComponent(0.7)
        messageDetail.alignment = .center
        messageDetail.isSelectable = false
        let s = NSStackView(views: [messageTitle, messageDetail])
        s.orientation = .vertical
        s.spacing = 8
        s.wantsLayer = true
        s.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        s.layer?.cornerRadius = 14
        s.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        s.translatesAutoresizingMaskIntoConstraints = false
        addSubview(s)
        NSLayoutConstraint.activate([
            s.centerXAnchor.constraint(equalTo: centerXAnchor),
            s.centerYAnchor.constraint(equalTo: centerYAnchor),
            s.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.9),
            messageDetail.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
        ])
        return s
    }()

    /// Says why the window has no live picture. nil = there is one. Call on main.
    func showMessage(_ title: String?, _ detail: String = "") {
        guard let title else { messageBox.isHidden = true; return }
        messageTitle.stringValue = title
        messageDetail.stringValue = detail
        messageDetail.isHidden = detail.isEmpty
        messageBox.isHidden = false
    }

    /// Progress card for file transfers (replaces the plain text toast for those).
    func showTransfer(_ s: TransferStatus) {
        toastHide?.cancel()
        toast.isHidden = true
        hud.frame.origin = CGPoint(x: (bounds.width - TransferHUD.size.width) / 2, y: 20)
        hud.update(s)
    }

    // MARK: Drag & drop files → the other Mac

    var onDropFiles: (([URL]) -> Void)?
    var canDrop: () -> Bool = { false }
    private let toast = NSTextField(labelWithString: "")
    private var toastHide: DispatchWorkItem?

    /// Small status pill at the bottom of the window ("Sending photo.jpg… 40%").
    func showToast(_ text: String, autoHide: Bool) {
        toastHide?.cancel()
        toast.stringValue = "  \(text)  "
        toast.sizeToFit()
        toast.frame.size.width += 16
        toast.frame.size.height += 8
        toast.frame.origin = CGPoint(x: (bounds.width - toast.frame.width) / 2, y: 20)
        toast.isHidden = false
        guard autoHide else { return }
        let w = DispatchWorkItem { [weak self] in self?.toast.isHidden = true }
        toastHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func droppedURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canDrop(), !droppedURLs(sender).isEmpty else { return [] }
        showToast("Drop to send to the other Mac", autoHide: false)
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { toast.isHidden = true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = droppedURLs(sender)
        guard !urls.isEmpty else { return false }
        onDropFiles?(urls)
        return true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { videoLayer }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // The remote cursor is part of the video, so hide ours over the view.
    /// Local cursor by default: it moves instantly instead of waiting for the video round trip.
    var remoteCursor = false
    override func resetCursorRects() { addCursorRect(bounds, cursor: remoteCursor ? Self.blankCursor : .arrow) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }
    override func cursorUpdate(with event: NSEvent) { (remoteCursor ? Self.blankCursor : NSCursor.arrow).set() }

    // MARK: Video

    /// Called off the main thread for every `.format` message.
    func applyFormat(_ payload: Data) -> CGSize? {
        if payload == formatBytes, format != nil { return nil }
        var r = ByteReader(payload)
        guard let codec = Codec(rawValue: (try? r.u8()) ?? 255),
              let w = try? r.u32(), let h = try? r.u32(),
              let nal = try? r.u8(), let n = try? r.u8() else { return nil }
        var sets: [Data] = []
        for _ in 0..<n {
            guard let len = try? r.u16(), let d = try? r.take(Int(len)) else { return nil }
            sets.append(d)
        }
        guard let desc = Self.makeFormat(codec: codec, sets: sets, nalLength: Int32(nal)) else { return nil }
        format = desc
        formatBytes = payload
        return CGSize(width: Int(w), height: Int(h))
    }

    /// Called off the main thread for every `.frame` message.
    // MARK: Playout buffer (AirPlay-style smoothness)
    //
    // Frames carry their capture time on the host clock. We track the smallest
    // (arrival − capture) seen — clock offset + best-case network delay — and show each
    // frame at capture + that offset + `bufferMs`, paced by the display's refresh. Wi-Fi
    // jitter up to `bufferMs` disappears; 0 ms = show on arrival (lowest latency).

    /// Fixed wait in ms, or `autoBuffer`: only as long as the link's hiccups of the last few seconds need.
    var bufferMs: Double = StreamView.autoBuffer
    static let autoBuffer = -1.0
    private var autoMs = 40.0, lastArrival: Int64 = 0
    private var lateness: [Double] = []
    /// Call with `lock` held. `late`: ms this frame took longer than the best ones.
    private func adapt(late: Double, now: Int64) -> Double {
        let dt = Double(now - lastArrival) / 1e9
        lastArrival = now
        // A single update on a still screen (a typed letter, a click): nothing to smooth, show it.
        if dt > 0.15 { return 10 }
        // Moving picture: wait as long as 9 of 10 recent frames need. Waiting for the worst one
        // would make everything late because of it; that one just shows a moment later.
        lateness.append(late)
        if lateness.count > 180 { lateness.removeFirst(60) }
        let recent = lateness.suffix(120).sorted()
        let want = min(120, max(15, recent[recent.count * 9 / 10] + 5))
        autoMs += max(-30 * dt, min(150 * dt, want - autoMs)) // glide: a sudden change shows as a skip
        return autoMs
    }
    private var waits: [Double] = [] // what frames really waited, for the log
    private let lock = NSLock()
    private var pending: [(due: Int64, payload: Data)] = []
    private var minDelay: Int64?
    private var displayLinkObj: CADisplayLink?
    private(set) var lateFrames = 0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, displayLinkObj == nil else { return }
        let dl = displayLink(target: self, selector: #selector(tick))
        dl.add(to: .main, forMode: .common)
        displayLinkObj = dl
    }

    private static func nowNs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds) }

    /// Called on the network queue for every `.frame` message.
    func receive(_ payload: Data) {
        guard payload.count > frameHeaderSize else { return }
        var r = ByteReader(payload.prefix(frameHeaderSize))
        _ = try? r.u8(); _ = try? r.u32()
        let captured = Int64(bitPattern: (try? r.u64()) ?? 0)
        let now = Self.nowNs()
        lock.lock()
        let fixed = bufferMs
        if captured == 0 || fixed == 0 {
            lock.unlock()
            decode(payload)
            DispatchQueue.main.async { self.showTimes.append(Double(Self.nowNs()) / 1e6) }
            return
        }
        let d = now - captured
        // Track the best-case delay; creep up slowly (~1 ms/s) so clock drift or a route
        // change can't leave us showing frames too early forever.
        if let m = minDelay, d >= m { minDelay = m + 15_000 } else { minDelay = d }
        let buffer = fixed < 0 ? adapt(late: Double(d - minDelay!) / 1e6, now: now) : fixed
        let due = captured + minDelay! + Int64(buffer * 1e6)
        pending.append((due, payload))
        waits.append(max(0, Double(due - now) / 1e6) + max(0, Double(d - minDelay!) / 1e6))
        lock.unlock()
    }

    @objc private func tick(_ link: CADisplayLink) {
        // Release everything due by the next refresh; the last one is what's on screen.
        let horizon = Self.nowNs() + Int64((link.targetTimestamp - link.timestamp) * 1e9 / 2)
        lock.lock()
        var ready: [Data] = []
        while let f = pending.first, f.due <= horizon { ready.append(f.payload); pending.removeFirst() }
        // If a Wi-Fi stall left us way behind, don't replay the backlog in slow motion.
        if pending.count > 30 { ready += pending.map(\.payload); pending.removeAll(); lateFrames += 1 }
        lock.unlock()
        for p in ready { decode(p) }
        if !ready.isEmpty { showTimes.append(Double(Self.nowNs()) / 1e6) }
        reportPacing()
    }

    // Frame-to-screen cadence, logged every 5 s (Console / `log show --process BeamView`).
    private var showTimes: [Double] = []
    private func reportPacing() {
        guard let f = showTimes.first, let l = showTimes.last, l - f > 5000 else { return }
        let gaps = zip(showTimes.dropFirst(), showTimes).map { $0 - $1 }.sorted()
        let p95 = gaps[min(gaps.count - 1, Int(Double(gaps.count) * 0.95))]
        BeamLog.info(String(format: "beam-pacing: %@buffer %.0f ms, %.1f fps shown, gap median %.1f p95 %.1f max %.1f ms, >50ms gaps %d, catch-ups %d",
              window?.occlusionState.contains(.visible) == true ? "" : "(window covered) ", bufferMs < 0 ? autoMs : bufferMs, Double(showTimes.count - 1) / ((l - f) / 1000), gaps[gaps.count / 2], p95, gaps.last ?? 0,
              gaps.filter { $0 > 50 }.count, lateFrames))
        showTimes.removeAll()
        lock.lock(); let w = waits.sorted(); waits.removeAll(); lock.unlock()
        if !w.isEmpty { BeamLog.info(String(format: "beam-delay: typical %.0f ms, slowest 5%% %.0f ms on top of the best case (%d frames)", w[w.count / 2], w[min(w.count - 1, w.count * 95 / 100)], w.count)) }
    }

    func resetPacing() {
        lock.lock(); pending.removeAll(); minDelay = nil; lateness.removeAll(); lock.unlock()
    }

    private func decode(_ payload: Data) {
        guard let format, payload.count > frameHeaderSize else { return }
        let renderer = videoLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            if payload.first != 1 { onNeedKeyframe?(); return }
        }
        guard let sb = Self.makeSample(payload.dropFirst(frameHeaderSize), format: format) else { return }
        renderer.enqueue(sb)
    }

    private static func makeFormat(codec: Codec, sets: [Data], nalLength: Int32) -> CMVideoFormatDescription? {
        guard !sets.isEmpty else { return nil }
        let ptrs: [UnsafeMutablePointer<UInt8>] = sets.map { d in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { ptrs.forEach { $0.deallocate() } }
        let cptrs = ptrs.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var desc: CMFormatDescription?
        let st = cptrs.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { sp in
                codec == .h264
                    ? CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count,
                                                                          parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!,
                                                                          nalUnitHeaderLength: nalLength, formatDescriptionOut: &desc)
                    : CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count,
                                                                          parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!,
                                                                          nalUnitHeaderLength: nalLength, extensions: nil, formatDescriptionOut: &desc)
            }
        }
        return st == noErr ? desc : nil
    }

    private static func makeSample(_ data: Data, format: CMFormatDescription) -> CMSampleBuffer? {
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &bb) == noErr, let bb else { return nil }
        data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: data.count) }
        var sb: CMSampleBuffer?
        var size = data.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sb
    }

    // MARK: Mouse

    private func normalized(_ e: NSEvent) -> (Float, Float) {
        let r = AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
        let p = convert(e.locationInWindow, from: nil)
        let x = (p.x - r.minX) / max(r.width, 1)
        let y = 1 - (p.y - r.minY) / max(r.height, 1)
        return (Float(min(max(x, 0), 1)), Float(min(max(y, 0), 1)))
    }

    private func sendMove(_ e: NSEvent) {
        let (x, y) = normalized(e)
        var w = ByteWriter(); w.u8(InputKind.move.rawValue); w.f32(x); w.f32(y)
        sendInput?(w.data)
    }

    private func sendButton(_ e: NSEvent, down: Bool, button: Int) {
        let (x, y) = normalized(e)
        var w = ByteWriter()
        w.u8((down ? InputKind.down : InputKind.up).rawValue)
        w.u8(UInt8(clamping: button)); w.f32(x); w.f32(y); w.u8(UInt8(clamping: e.clickCount))
        sendInput?(w.data)
    }

    override func mouseMoved(with e: NSEvent) { sendMove(e) }
    override func mouseDragged(with e: NSEvent) { sendMove(e) }
    override func rightMouseDragged(with e: NSEvent) { sendMove(e) }
    override func otherMouseDragged(with e: NSEvent) { sendMove(e) }
    override func mouseDown(with e: NSEvent) { sendButton(e, down: true, button: 0) }
    override func mouseUp(with e: NSEvent) { sendButton(e, down: false, button: 0) }
    override func rightMouseDown(with e: NSEvent) { sendButton(e, down: true, button: 1) }
    override func rightMouseUp(with e: NSEvent) { sendButton(e, down: false, button: 1) }
    override func otherMouseDown(with e: NSEvent) { sendButton(e, down: true, button: e.buttonNumber) }
    override func otherMouseUp(with e: NSEvent) { sendButton(e, down: false, button: e.buttonNumber) }

    override func scrollWheel(with e: NSEvent) {
        var w = ByteWriter()
        w.u8(InputKind.scroll.rawValue)
        if e.hasPreciseScrollingDeltas {
            w.f32(Float(e.scrollingDeltaX)); w.f32(Float(e.scrollingDeltaY)); w.u8(1)
        } else {
            w.f32(Float(e.deltaX)); w.f32(Float(e.deltaY)); w.u8(0)
        }
        sendInput?(w.data)
    }
}
