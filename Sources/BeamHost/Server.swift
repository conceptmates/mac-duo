import AppKit
import Network
import ScreenCaptureKit
import IOKit.pwr_mgt
import BeamCore

// MARK: - Session

/// One connected viewer Mac, with its own flow-control state.
final class Session {
    let conn: FramedConnection
    let link: Beam.Link
    var far: Bool { link.far }
    /// Fastest send→ack so far, ms: the link's own delay, which is not a queue.
    var bestRtt: Double?
    var seq: UInt32 = 0
    var acked: UInt32 = 0
    var sentAt: [UInt32: (at: UInt64, bytes: Int)] = [:]
    var gotKey = false // P-frames are useless before this viewer's first keyframe
    let files: FileTransfer
    /// The display stream this viewer watches (nil until it said which one it wants).
    weak var pipeline: Pipeline?
    var request: DisplayRequest?
    /// Set while this viewer has no picture and is due another try (see `Server.hold`).
    var retryAt: Date?
    var failures = 0
    var attachedAt = Date.distantPast
    var notice = ""
    var lastHeard = Date() // viewers ping every second
    /// Bumped on every new attempt to give this viewer a picture; late results of old ones are ignored.
    var attempt = 0
    init(_ conn: FramedConnection, link: Beam.Link, queue: DispatchQueue) {
        self.conn = conn; self.link = link
        files = FileTransfer(queue: queue)
        files.far = link.far
        files.send = { [weak conn] t, d in conn?.send(t, d) }
        files.onLog = { log($0) }
    }
    /// Frames still on their way count as delivered, or the next picture would start out "stalled".
    func leavePipeline() {
        pipeline = nil
        acked = seq
        sentAt.removeAll()
    }
    var unacked: UInt32 { seq &- acked }
    var id: ObjectIdentifier { ObjectIdentifier(conn) }
}

// MARK: - Pipeline

/// One display → one capture → one hardware encoder → the viewers watching it.
/// The main display is shared by every viewer that mirrors it; each "extra display" viewer
/// gets its own pipeline on its own virtual display.
///
/// Encoded frames are never dropped (that would break the reference chain). If any viewer's
/// link backs up, a gate in front of the encoder closes instead and the bitrate steps down.
final class Pipeline {
    let label: String
    let cfg: Config
    let net: DispatchQueue
    let media: DispatchQueue
    let capturer: Capturer
    let encoder: Encoder
    let virtual: VirtualDisplay?     // nil = this Mac's main display
    var sessions: [ObjectIdentifier: Session] = [:]
    var displayID: CGDirectDisplayID { virtual?.displayID ?? capturer.displayID }
    var size = (w: 0, h: 0)

    var gated = false
    var drops = 0
    var bitrate = 0, maxBitrate = 0
    var lastBackoff: UInt64 = 0, lastRaise: UInt64 = 0
    var ackRttSum = 0.0, ackRttN = 0
    private(set) var starting = false
    private(set) var startedAt = Date.distantPast
    private var generation = 0   // bumped by stop(): a start that was under way is void
    private var abandoned = false
    var onStarted: ((Pipeline) -> Void)?
    private(set) var running = false
    /// Capture died (display gone, permission pulled): the server tells its viewers and retries.
    var onFailed: ((Pipeline, Error?) -> Void)?
    /// While a virtual-display pipeline has no viewers it is "parked" until this deadline.
    var parkedUntil: Date?
    /// How long this display stays the main one without its viewer, see `Server.mainGrace`.
    var grace = Server.mainGrace

    static let maxQueueAgeMs = 300.0
    static let maxUnacked: UInt32 = 24, maxUnackedFar: UInt32 = 45
    /// Over the internet: start low and let it climb, and go lower when the link needs it.
    static let farStartRate = 6_000_000, farMinRate = 1_500_000
    private var far: Bool { sessions.values.contains(where: \.far) }

    init(label: String, cfg: Config, net: DispatchQueue, virtual: VirtualDisplay?) {
        self.label = label
        self.cfg = cfg
        self.net = net
        self.virtual = virtual
        media = DispatchQueue(label: "beam.media.\(label)", qos: .userInteractive)
        capturer = Capturer(queue: media)
        encoder = Encoder(codec: cfg.codec, queue: media)
        capturer.showsCursor = cfg.remoteCursor
        capturer.onFrame = { [weak self] pb, t in self?.encoder.encode(pb, captured: t) }
        capturer.onStop = { [weak self] err in
            guard let self else { return }
            self.net.async { guard !self.abandoned else { return }; self.stop(); self.onFailed?(self, err) }
        }
        encoder.onOutput = { [weak self] isKey, fmt, frame, ns in
            self?.net.async { self?.send(isKey: isKey, format: fmt, frame: frame, captureNs: ns) }
        }
    }

    // All below on `net`.

    func add(_ s: Session) {
        sessions[s.id] = s
        s.notice = ""
        s.retryAt = nil
        s.pipeline = self
        s.gotKey = false
        parkedUntil = nil
        if sessions.count == 1 {
            gated = false
            media.async { self.encoder.paused = false }
            drops = 0
            if maxBitrate > 0 { setRate(s.far ? min(maxBitrate, Self.farStartRate) : maxBitrate) }
        }
        if running { encoder.requestKeyframe(); onStarted?(self) } else { start() } // the new viewer needs a keyframe
    }

    /// Returns true when nobody is watching any more.
    @discardableResult
    func remove(_ id: ObjectIdentifier) -> Bool {
        sessions[id]?.leavePipeline()
        sessions[id] = nil
        if sessions.isEmpty { stop(); return true }
        updateGate()
        return false
    }

    private func start() {
        guard !starting, !abandoned else { return }
        starting = true
        startedAt = Date()
        let gen = generation
        let far = self.far
        let maxWidth = min(cfg.capWidth ?? .max, virtual == nil ? cfg.maxWidth : VirtualDisplay.maxPixels.w)
        let fps = virtual.map { max(30, min(cfg.fps, $0.request.fps)) } ?? cfg.fps
        Task {
            do {
                if let v = virtual, await !v.prepare() {
                    throw NSError(domain: "Beam", code: 3, userInfo: [NSLocalizedDescriptionKey: "The extra display did not come up."])
                }
                var got = (w: 0, h: 0, rate: 0, first: 0)
                try await capturer.start(display: virtual?.displayID, maxWidth: maxWidth, fps: fps) { w, h in
                    // ~0.08 bits per pixel per frame: 1080p60 ≈ 10 Mbps, 1440p60 ≈ 18, 2940×1912 ≈ 27.
                    let rate = cfg.bitrate ?? max(8_000_000, Int(Double(w * h * fps) * 0.08))
                    let first = far ? min(rate, Self.farStartRate) : rate
                    try media.sync { try encoder.setup(width: w, height: h, fps: fps, bitrate: first) }
                    got = (w, h, rate, first)
                }
                let r = got
                net.async { self.started(gen, w: r.w, h: r.h, fps: fps, rate: r.rate, first: r.first) }
            } catch {
                log("stream \(label): start failed: \(error.localizedDescription)")
                net.async { self.startFailed(gen, error) }
            }
        }
    }

    private func started(_ gen: Int, w: Int, h: Int, fps: Int, rate: Int, first: Int) {
        starting = false
        guard gen == generation else { restartIfWanted(); return }
        size = (w, h)
        fullBitrate = rate; bitrate = first
        applyShare()
        running = true
        log("stream \(label): \(w)x\(h)@\(fps), \(rate / 1_000_000) Mbps")
        if sessions.isEmpty { stop() } else { onStarted?(self) }
    }

    private func startFailed(_ gen: Int, _ error: Error) {
        starting = false
        guard gen == generation else { restartIfWanted(); return }
        stop()
        onFailed?(self, error)
    }

    /// stop() came while we were starting. Undo that start; begin again if someone came back since.
    private func restartIfWanted() {
        capturer.stop()
        media.async { self.encoder.invalidate() }
        if !sessions.isEmpty { start() }
    }

    func stop() {
        generation += 1
        gated = false
        running = false
        capturer.stop()
        media.async { self.encoder.invalidate() }
    }

    /// Never use this pipeline again (macOS didn't answer, or its display is going away).
    func abandon() {
        for s in sessions.values { s.leavePipeline() }
        sessions.removeAll()
        stop()
        abandoned = true
    }

    func requestKeyframe() { encoder.requestKeyframe() }

    private func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private func send(isKey: Bool, format: Data, frame: Data, captureNs: UInt64) {
        for s in sessions.values {
            if !isKey && !s.gotKey { continue }
            if isKey { s.gotKey = true; s.conn.send(.format, format) }
            s.seq &+= 1
            s.sentAt[s.seq] = (nowNs(), frame.count)
            var payload = ByteWriter()
            payload.u8(isKey ? 1 : 0)
            payload.u32(s.seq)
            payload.u64(captureNs)
            payload.bytes(frame)
            s.conn.send(.frame, payload.data)
        }
        meterUse(frame.count)
        updateGate()
    }

    private func congested(_ s: Session) -> Bool {
        let unacked = s.unacked
        if unacked == 0 { return false }
        if unacked > (s.far ? Self.maxUnackedFar : Self.maxUnacked) { return true }
        guard let t = s.sentAt[s.acked &+ 1]?.at else { return false }
        return Double(nowNs() &- t) / 1e6 > Self.maxQueueAgeMs + (s.far ? s.bestRtt ?? 0 : 0)
    }

    func updateGate() {
        if !gated, sessions.values.contains(where: congested) {
            gated = true
            drops += 1
            backOff()
            closedAt = nowNs()
            waiting = sessions.values.filter(\.far).map { ($0, $0.sentAt.values.reduce(0) { $0 + $1.bytes }) }.max { $0.1 < $1.1 }
            media.async { self.encoder.paused = true }
        } else if gated, sessions.values.allSatisfy({ $0.unacked <= 1 }) {
            gated = false
            if let (s, bytes) = waiting {
                // What was under way took this long: that is what the internet link can do.
                let secs = max(0.05, Double(nowNs() &- closedAt) / 1e9 - (s.bestRtt ?? 0) / 1e3)
                let can = Int(Double(bytes * 8) / secs * 0.8)
                if can < bitrate { setRate(max(Self.farMinRate, can)) }
                lastBackoff = nowNs()
                waiting = nil
            }
            media.async { self.encoder.paused = false }
        }
    }
    private var closedAt: UInt64 = 0
    private var waiting: (Session, Int)? // internet viewer with the most bytes under way when the gate closed

    /// Bytes per second really sent. A link is only known to carry what went over it.
    private func meterUse(_ bytes: Int) {
        let now = nowNs()
        if now &- secondStart >= 1_000_000_000 {
            usedRate = now &- secondStart < 2_000_000_000 ? secondBytes * 8 : 0
            secondStart = now; secondBytes = 0
        }
        secondBytes += bytes
    }
    private var secondStart: UInt64 = 0, secondBytes = 0, usedRate = 0

    func ack(_ session: Session, _ seq: UInt32) {
        guard seq &- session.acked < (1 << 31), seq != session.acked else { return }
        if let t = session.sentAt[seq]?.at {
            let ms = Double(nowNs() &- t) / 1e6
            ackRttSum += ms; ackRttN += 1
            // Rises slowly, in case Tailscale has to switch to a longer way round.
            session.bestRtt = min((session.bestRtt ?? ms) * 1.001, ms)
        }
        var k = session.acked &+ 1
        while k != seq &+ 1 { session.sentAt[k] = nil; k &+= 1 }
        session.acked = seq
        updateGate()
        // Clean for 2 s → creep the bitrate back up.
        let now = nowNs()
        if !gated, bitrate < maxBitrate, !far || usedRate > bitrate / 2, now &- lastBackoff > 2_000_000_000, now &- lastRaise > 1_000_000_000 {
            lastRaise = now
            setRate(min(maxBitrate, bitrate * 115 / 100))
        }
    }

    /// The viewer moved over from Tailscale: no reason to keep the quality of that link.
    func leftFar() { if running, !far, maxBitrate > 0 { setRate(maxBitrate) } }

    private func backOff() {
        let now = nowNs()
        guard now &- lastBackoff > 500_000_000 else { return }
        lastBackoff = now
        setRate(max(far ? Self.farMinRate : 4_000_000, bitrate * 75 / 100))
    }

    /// Part of the link this stream may use (others are streaming too).
    var share = 1.0 { didSet { if share != oldValue, fullBitrate > 0 { applyShare() } } }
    private var fullBitrate = 0
    private func applyShare() {
        maxBitrate = Int(Double(fullBitrate) * share)
        if bitrate > maxBitrate { setRate(maxBitrate) } // going up again happens by itself, see ack()
    }

    private func setRate(_ r: Int) {
        guard r != bitrate || r == maxBitrate else { return }
        bitrate = r
        media.async { self.encoder.setBitrate(r) }
    }

    /// Viewers that haven't acked anything for too long.
    func stalled() -> [Session] {
        let now = nowNs()
        return sessions.values.filter { s in
            guard s.unacked > 0, let t = s.sentAt[s.acked &+ 1]?.at else { return false }
            return Double(now &- t) / 1e6 > (s.far ? Server.farDeadAfterMs : Server.deadAfterMs)
        }
    }

    /// Stats line for the log (call on `net`; reads encoder stats on `media`).
    func logStats() {
        media.async {
            let s = self.encoder.stats()
            let held = self.encoder.takeHeld()
            self.net.async {
                let rtt = self.ackRttN > 0 ? String(format: "%.0f ms", self.ackRttSum / Double(self.ackRttN)) : "-"
                self.ackRttSum = 0; self.ackRttN = 0
                let unacked = self.sessions.values.map(\.unacked).max() ?? 0
                log("stats \(self.label) \(self.size.w)x\(self.size.h): \(self.sessions.count) viewer(s), \(s), held \(held), frame send→ack \(rtt), \(self.bitrate / 1_000_000) Mbps, gate closes \(self.drops), unacked \(unacked)")
            }
        }
    }
}

// MARK: - Server

final class Server {
    let cfg: Config
    let code: String
    let net = DispatchQueue(label: "beam.net", qos: .userInteractive)
    let injector = Injector()
    let clipboard = ClipboardSync()
    var listener: NWListener?
    /// Every connected viewer, whichever display it watches. All of them can use keyboard + mouse.
    var sessions: [ObjectIdentifier: Session] = [:]
    static let maxSessions = 4
    /// Shared stream of the main display (viewers that mirror).
    var mirror: Pipeline?
    /// The same for viewers on Tailscale: a slow internet link must not slow down the Macs nearby.
    var farMirror: Pipeline?
    /// One virtual display + stream per viewer Mac that asked for its own screen, by `displayKey`.
    var extended: [String: Pipeline] = [:]
    /// Key (in `extended`) of the display that is this Mac's main one right now.
    private var mainKey: String? { didSet { if mainKey != oldValue { mainPendingSince = mainKey == nil ? nil : Date() } } }
    /// Set from choosing an owner until its display really is the main one.
    private var mainPendingSince: Date?
    /// How long the menu bar waits for a viewer that dropped off before it returns to the monitor.
    /// Longer when the connection broke: finding the other way in (Tailscale) takes a while, and
    /// everything would move to the monitor and back.
    static let mainGrace = 10.0, mainGraceLost = 45.0
    var sleepAssertion: IOPMAssertionID = 0
    var onStatus: ((String) -> Void)?
    var onTransfer: ((TransferStatus) -> Void)?

    /// How long a viewer's extra display survives after it disconnects, so a quick reconnect
    /// (sleep, Wi-Fi hiccup) finds its windows where it left them and no new display is needed.
    static let parkSeconds = 120.0
    /// A stream that hasn't started by now never will (macOS isn't answering).
    static let startTimeout = 20.0
    static let deadAfterMs = 3000.0, farDeadAfterMs = 15_000.0
    static let silentAfter = 6.0, farSilentAfter = 20.0
    /// A viewer that doesn't say which display it wants within this time mirrors (older viewers).
    static let requestWaitSeconds = 1.0

    init(cfg: Config, code: String) {
        self.cfg = cfg
        self.code = code
        clipboard.onLog = { log($0) }
        clipboard.send = { [weak self] d in self?.net.async { self?.shareClipboard(d, except: nil) } }
    }

    func start() throws {
        let l = try NWListener(using: Beam.parameters(code: code), on: NWEndpoint.Port(rawValue: cfg.port)!)
        l.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: Beam.serviceType)
        l.stateUpdateHandler = { st in log("listener: \(st)") }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: net)
        listener = l
        status("Waiting for a viewer")
    }

    private func status(_ s: String) {
        log("status: \(s)")
        DispatchQueue.main.async { self.onStatus?(s) }
    }

    /// Menu wording, e.g. "● Connected to 2 Macs · direct link".
    private func connectedStatus() {
        let n = sessions.count
        guard PermissionsWindow.screenOK else { status("Needs Screen Recording permission"); return }
        let how = [(Beam.Link.direct, "direct link"), (.lan, "Wi-Fi"), (.tailscale, "Tailscale")]
            .filter { l in sessions.values.contains { $0.link == l.0 } }.map(\.1).joined(separator: " + ")
        status("● Connected to \(n == 1 ? "your Mac" : "\(n) Macs") · \(how)")
    }

    /// Mac mini → every connected Mac (drop on the menu-bar icon or "Send Files…").
    func sendFiles(_ urls: [URL]) {
        net.async {
            guard !self.sessions.isEmpty else { log("files: no Mac connected"); return }
            for s in self.sessions.values { s.files.sendFiles(urls) }
        }
    }

    var hasViewers: Bool { net.sync { !sessions.isEmpty } }

    func cancelTransfers() {
        net.async { for s in self.sessions.values { s.files.cancelAll() } }
    }

    private func shareClipboard(_ data: Data, except: Session?) {
        for s in sessions.values where s !== except {
            guard data.count <= s.link.maxClipboardBytes else { log("clipboard: \(data.count >> 20) MB is too much for Tailscale, not sent"); continue }
            s.conn.send(.clipboard, data)
        }
    }

    private static func link(of c: NWConnection) -> Beam.Link {
        "\(c.endpoint)".contains("awdl") ? .direct : Tailscale.isPeer(c.endpoint) ? .tailscale : .lan
    }

    private func accept(_ c: NWConnection) {
        let fc = FramedConnection(c, queue: net)
        let id = ObjectIdentifier(fc)
        fc.onState = { [weak self, weak fc] st in
            guard let self, let fc else { return }
            switch st {
            case .ready:
                guard self.sessions.count <= Self.maxSessions else { // one more: it may take over from another, see admit()
                    log("refused \(c.endpoint): \(Self.maxSessions) viewers already"); fc.cancel(); return }
                let session = Session(fc, link: Self.link(of: c), queue: self.net)
                session.files.onStatus = { [weak self] st in self?.onTransfer?(st) }
                self.sessions[id] = session
                log("viewer joined: \(c.endpoint) over \(session.link) (\(self.sessions.count) connected)")
                // So it can come back over Tailscale when it isn't nearby. Older viewers skip this.
                self.address = Tailscale.localAddresses()
                fc.send(.hostAddress, HostAddress(name: Self.macName, port: self.cfg.port, tailscale: self.address).data)
                self.connectedStatus()
                if self.sessions.count == 1 {
                    self.holdAwake(true)
                    self.startTimers()
                    DispatchQueue.main.async { self.clipboard.start() }
                }
                // Older viewers never send a display request: give them the main display.
                self.net.asyncAfter(deadline: .now() + Self.requestWaitSeconds) { [weak self, weak session] in
                    guard let self, let session, self.sessions[id] === session, session.pipeline == nil, session.request == nil, session.retryAt == nil else { return }
                    if self.admit(session) { self.assign(session) }
                }
            case .failed(let e):
                log("conn \(c.endpoint) failed: \(e)")
                self.remove(id, lost: true)
            case .cancelled:
                self.remove(id)
            default: break
            }
        }
        fc.onMessage = { [weak self] type, data in
            guard let self, let session = self.sessions[id] else { return }
            session.lastHeard = Date()
            switch type {
            case .input:
                // No picture → no clicks: they would land somewhere the person can't see.
                guard let p = session.pipeline, p.running else { break }
                self.injector.displayID = p.displayID
                self.injector.handle(data)
            case .keyframeRequest: session.pipeline?.requestKeyframe()
            case .ping: session.conn.send(.pong, data)
            case .displayRequest:
                guard let req = DisplayRequest(data) else { return }
                self.handle(req, from: session)
            case .clipboard:
                self.clipboard.apply(data)
                self.shareClipboard(data, except: session) // and on to the other Macs
            case .frameAck:
                var r = ByteReader(data)
                if let s = try? r.u32() { session.pipeline?.ack(session, s) }
            case .fileOffer, .fileChunk, .fileAck, .fileDone, .fileCancel:
                session.files.handle(type, data)
            default: break
            }
        }
        fc.start()
    }

    // MARK: Which display each viewer sees

    private func handle(_ req: DisplayRequest, from session: Session) {
        log("viewer \(req.viewerName) wants \(req.extend ? "its own display" : "to mirror"): \(req.pixelWidth)x\(req.pixelHeight) px (\(req.pointWidth)x\(req.pointHeight) pt)")
        session.request = req
        session.failures = 0
        detach(session)
        // It wants something else now: drop the display it had, so no window is left on it unseen.
        let key = displayKey(session, req)
        for (k, p) in extended where p.sessions.isEmpty && p.virtual?.request.viewerID == req.viewerID && (!req.extend || k != key) {
            if k == mainKey { mainKey = nil }
            extended[k] = nil
            retire(p)
        }
        if !req.main, mainKey == key { releaseMain() }
        assign(session)
        // The same Mac came back another way (Tailscale ↔ direct link) while its old connection is
        // still here, maybe dead: it would hold up the picture of the new one.
        for old in Array(sessions.values) where old !== session {
            guard let r = old.request, !r.viewerID.isEmpty, r.viewerName == req.viewerName, displayKey(old, r) == key else { continue }
            log("viewer \(req.viewerName) moved from \(old.link) to \(session.link)")
            session.files.sendFiles(old.files.takeUnsent())
            old.conn.cancel()
            remove(old.id)
            if old.far, !session.far { session.pipeline?.leftFar() }
        }
        _ = admit(session)
    }

    /// False = one too many; it is gone.
    private func admit(_ s: Session) -> Bool {
        guard sessions.count > Self.maxSessions else { return true }
        log("refused \(s.conn.connection.endpoint): \(Self.maxSessions) viewers already")
        s.conn.cancel()
        remove(s.id)
        return false
    }

    /// Tailscale may be switched on while viewers are connected: tell them then.
    private var address: [String] = []
    private var addressChecked = Date.distantPast
    private func checkAddress() {
        guard Date().timeIntervalSince(addressChecked) > 10 else { return }
        addressChecked = Date()
        let now = Tailscale.localAddresses()
        guard now != address else { return }
        address = now
        guard !now.isEmpty else { return }
        let d = HostAddress(name: Self.macName, port: cfg.port, tailscale: now).data
        for s in sessions.values { s.conn.send(.hostAddress, d) }
    }

    // MARK: Main display
    //
    // One viewer's display can be this Mac's main one: the first that asks, or whoever picks it in
    // the menu. Other viewers that asked for the main display watch the same picture.

    private func ownsMain(_ s: Session) -> Bool {
        guard let r = s.request, r.main, let k = mainKey else { return false }
        return displayKey(s, r) == k
    }

    /// The owner's stream is up: move the menu bar, Dock and windows there.
    private func claimMain(_ p: Pipeline) {
        guard let key = mainKey, extended[key] === p, let id = p.virtual?.displayID else { return }
        MainDisplay.queue.async {
            MainDisplay.give(to: id) { self.net.async { self.mainPendingSince = nil; self.mainDisplayChanged() } }
        }
    }

    /// The owner is gone or wants something else: back to this Mac's own monitor.
    private func releaseMain() {
        guard let key = mainKey else { return }
        mainKey = nil
        if let id = extended[key]?.virtual?.displayID {
            MainDisplay.queue.async {
                MainDisplay.giveBack(from: id)
                self.net.async { self.mainDisplayChanged() }
            }
        }
    }

    /// Viewers of "the main display" must follow it to wherever it is now.
    private func mainDisplayChanged() {
        for s in sessions.values where s.pipeline == nil && s.retryAt != nil && s.failures == 0 && !ownsMain(s) { assign(s) }
        for m in [mirror, farMirror].compactMap({ $0 }) where m.running && m.displayID != CGMainDisplayID() {
            for s in Array(m.sessions.values) { detach(s); assign(s) }
        }
    }

    /// Nobody has the main display but someone wants it (the owner left): theirs now.
    private func promoteNext() {
        guard mainKey == nil, let s = sessions.values.first(where: { $0.request?.main == true && $0.pipeline != nil }) else { return }
        detach(s)
        assign(s)
    }

    /// True if `s` should get its own display as the main one; false = watch the owner's.
    private func reserveMain(_ s: Session, _ req: DisplayRequest) -> Bool {
        let key = displayKey(s, req)
        if mainKey == key || mainKey == nil { mainKey = key; return true }
        guard req.takeMain else { return false }
        s.request?.takeMain = false // once; not again on every retry
        let before = sessions.values.filter { $0 !== s && ownsMain($0) }
        if let old = mainKey, let p = extended.removeValue(forKey: old) {
            for o in before { detach(o) }
            retire(p)
        }
        mainKey = key
        for o in before { assign(o) } // now they watch ours
        return true
    }

    /// Give a viewer its picture, or tell it why there isn't one.
    private func assign(_ s: Session) {
        guard sessions[s.id] === s, s.pipeline == nil else { return }
        s.retryAt = nil
        s.attempt += 1
        // Without permission a virtual display is worse than useless: it only reshuffles this
        // Mac's desktop. Wait for the permission instead (checked every second).
        guard PermissionsWindow.screenOK else {
            hold(s, for: 1, "\(Self.macName) needs your permission\nOn \(Self.macName), open System Settings → Privacy & Security → Screen & System Audio Recording and turn on Mac Duo Host. The picture appears here by itself.")
            return
        }
        s.attachedAt = Date()
        if let r = s.request, r.extend, !r.main || reserveMain(s, r) { attachExtended(s, r); return }
        // Two Macs connecting together: the main display is about to change size for the first one.
        // Wait for that, or this one would start on the old picture and be switched right after.
        if let t = mainPendingSince, Date().timeIntervalSince(t) < 12 {
            hold(s, for: 0.5, "Connecting to \(Self.macName)…\nGetting its screen ready.")
            return
        }
        attachMirror(s)
    }

    private static let macName = Host.current().localizedName ?? "The other Mac"

    /// Keep a viewer connected without a picture, show it why, and try again in `seconds`.
    private func hold(_ s: Session, for seconds: Double, _ text: String) {
        s.retryAt = Date().addingTimeInterval(seconds)
        guard s.notice != text else { return }
        s.notice = text
        s.conn.send(.hostNotice, Data(text.utf8))
    }

    private func attachMirror(_ s: Session) {
        let p = (s.far ? farMirror : mirror) ?? makePipeline(label: s.far ? "main (Tailscale)" : "main", virtual: nil)
        if s.far { farMirror = p } else { mirror = p }
        p.add(s)
    }

    /// Same Mac, same size → same display. Size is part of it so two Macs that share an id
    /// (one was migrated from the other) don't keep throwing each other's display away.
    private func displayKey(_ s: Session, _ r: DisplayRequest) -> String {
        "\(r.viewerID.isEmpty ? "\(s.id)" : r.viewerID)|\(r.pixelWidth)x\(r.pixelHeight)"
    }

    private func attachExtended(_ s: Session, _ req: DisplayRequest) {
        let key = displayKey(s, req)
        if let p = extended[key] {
            if let v = p.virtual, v.alive {
                log("viewer \(req.viewerName): back on its display \(v.displayID)")
                p.add(s)
                return
            }
            if key == mainKey { mainKey = nil }
            extended[key] = nil
            retire(p)
        }
        let attempt = s.attempt
        let current = { [weak self, weak s] in
            guard let self, let s else { return false }
            return self.sessions[s.id] === s && s.pipeline == nil && s.attempt == attempt
        }
        // If macOS never answers, tick() tries again and this attempt is void.
        s.retryAt = Date().addingTimeInterval(Self.startTimeout)
        Task {
            // Can we capture at all? Find out before making a display.
            do { try await Capturer.checkAccess() } catch {
                net.async { if current() { self.failed([s], error) } }
                return
            }
            net.async {
                guard current() else { return }
                guard DisplayBudget.take() else {
                    log("viewer \(req.viewerName): too many new displays, mirroring instead")
                    self.gaveUpOwnDisplay(s)
                    self.attachMirror(s)
                    return
                }
                // Display reconfiguration belongs on the main thread. The new display may push windows
                // around right away, so note where they are first.
                MainDisplay.queue.async { if req.main { MainDisplay.remember() }; DispatchQueue.main.async {
                    let vd = VirtualDisplay(for: req, serial: VirtualDisplay.serial(for: req))
                    self.net.async {
                        // The viewer may have left, or asked for something else, in the meantime.
                        guard current(), self.extended[key] == nil else {
                            if let vd { DispatchQueue.main.async { vd.close() } }
                            return
                        }
                        guard let vd else {
                            log("viewer \(req.viewerName): could not create a display, mirroring instead")
                            self.gaveUpOwnDisplay(s)
                            self.attachMirror(s)
                            return
                        }
                        let p = self.makePipeline(label: req.viewerName, virtual: vd)
                        self.extended[key] = p
                        p.add(s)
                    }
                } }
            }
        }
    }

    /// It will watch the main display like a plain mirror; don't keep the main role reserved.
    private func gaveUpOwnDisplay(_ s: Session) {
        if ownsMain(s) { mainKey = nil }
        s.request?.extend = false
        s.request?.main = false
    }

    private func makePipeline(label: String, virtual: VirtualDisplay?) -> Pipeline {
        let p = Pipeline(label: label, cfg: cfg, net: net, virtual: virtual)
        p.onStarted = { [weak self] p in
            PermissionsWindow.captureWorked()
            self?.shareLink()
            self?.connectedStatus()
            self?.claimMain(p)
        }
        p.onFailed = { [weak self] p, err in
            guard let self else { return }
            log("stream \(p.label) failed: \(err?.localizedDescription ?? "unknown error")")
            let watching = Array(p.sessions.values)
            for s in watching { self.detach(s) }
            self.failed(watching, err)
        }
        return p
    }

    /// These viewers have no picture: say why, and try again a bit later each time.
    private func failed(_ viewers: [Session], _ err: Error?) {
        let why = err?.localizedDescription ?? "Unknown error."
        for s in viewers {
            if Date().timeIntervalSince(s.attachedAt) > 60 { s.failures = 0 }
            s.failures += 1
            // 2, 4, 8, 15 s… Short enough that a parked extra display is reused, not remade.
            hold(s, for: min(15, pow(2, Double(s.failures))), "\(Self.macName) can't show its screen right now\n\(why) Trying again…")
        }
        status("Error: \(why)")
        // macOS says yes but capture is still refused: the grant only counts after a relaunch.
        if (err as? SCStreamError)?.code == .userDeclined, PermissionsWindow.screenOK {
            DispatchQueue.main.async { PermissionsWindow.relaunchForGrant() }
        }
    }

    /// macOS never answered the capture request. Give up on that stream, keep its display.
    private func giveUp(on p: Pipeline) {
        log("stream \(p.label): no answer from macOS after \(Int(Self.startTimeout)) s")
        let watching = Array(p.sessions.values)
        p.abandon()
        if p === mirror { mirror = nil }
        if p === farMirror { farMirror = nil }
        if let key = extended.first(where: { $0.value === p })?.key, let v = p.virtual {
            let fresh = makePipeline(label: p.label, virtual: v)
            fresh.parkedUntil = Date().addingTimeInterval(Self.parkSeconds)
            extended[key] = fresh
        }
        failed(watching, NSError(domain: "Beam", code: 4, userInfo: [NSLocalizedDescriptionKey: "macOS is not answering."]))
    }

    /// Every viewer gets its own copy over the same radio. At full quality each, two of them
    /// overrun it the moment the picture moves, and both stutter.
    private func shareLink() {
        // (Viewers on Tailscale are held back by the internet long before that.)
        let live = livePipelines.filter { !$0.sessions.isEmpty }
        let copies = live.reduce(0) { $0 + $1.sessions.values.filter { !$0.far }.count }
        for p in live { p.share = copies < 2 ? 1 : copies == 2 ? 0.65 : 0.45 }
    }

    /// Take a viewer off whatever it was watching.
    private func detach(_ s: Session) {
        guard let p = s.pipeline else { return }
        defer { shareLink() }
        injector.releaseAll() // nothing stays held down on a screen it can't see any more
        let empty = p.remove(s.id)
        guard empty else { return }
        if p === mirror { mirror = nil; return }
        if p === farMirror { farMirror = nil; return }
        // Keep an emptied extra display around for a bit, in case the same Mac comes back.
        p.parkedUntil = Date().addingTimeInterval(Self.parkSeconds)
        log("display \(p.displayID) for \(p.label) parked for \(Int(Self.parkSeconds)) s")
    }

    private func retire(_ p: Pipeline) {
        for s in p.sessions.values { s.retryAt = Date() } // (normally none) tick() finds them a new picture
        p.abandon()
        guard let v = p.virtual else { return }
        // Windows and menu bar go home first, then the display goes away.
        let id = v.displayID
        MainDisplay.queue.async {
            MainDisplay.giveBack(from: id)
            DispatchQueue.main.async { v.close() }
        }
    }

    // MARK: Timers

    private var statsTimer: DispatchSourceTimer?
    private var watchdog: DispatchSourceTimer?

    private func startTimers() {
        if watchdog == nil {
            let w = DispatchSource.makeTimerSource(queue: net)
            w.schedule(deadline: .now() + 1, repeating: 1)
            w.setEventHandler { [weak self] in self?.tick() }
            w.resume()
            watchdog = w
        }
        if statsTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: net)
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { [weak self] in
                guard let self else { return }
                for p in self.livePipelines where !p.sessions.isEmpty { p.logStats() }
            }
            t.resume()
            statsTimer = t
        }
    }

    private var livePipelines: [Pipeline] { [mirror, farMirror].compactMap { $0 } + Array(extended.values) }

    /// Once a second: a viewer that hasn't acked anything for 3 s is gone (quit, asleep, out of
    /// range). Drop it so it can't hold the pacing gate closed for others. A live viewer that got
    /// dropped reconnects on its own. Also expires parked extra displays.
    private func tick() {
        // On a still screen there are no acks to miss, so also go by the pings.
        for s in Array(sessions.values) where Date().timeIntervalSince(s.lastHeard) > (s.far ? Self.farSilentAfter : Self.silentAfter) {
            log("viewer \(s.conn.connection.endpoint) went silent — dropping it")
            s.conn.cancel()
            remove(s.id, lost: true)
        }
        for p in livePipelines {
            if p.starting, Date().timeIntervalSince(p.startedAt) > Self.startTimeout { giveUp(on: p); continue }
            for s in p.stalled() {
                log("viewer \(s.conn.connection.endpoint) not responding — dropping it")
                s.conn.cancel()
                remove(s.id, lost: true)
            }
            p.updateGate()
        }
        let now = Date()
        for s in sessions.values where s.pipeline == nil { if let t = s.retryAt, t <= now { assign(s) } }
        for (key, p) in extended where p.sessions.isEmpty {
            if key == mainKey, let until = p.parkedUntil, until.timeIntervalSince(now) < Self.parkSeconds - p.grace { releaseMain() }
            if let until = p.parkedUntil, until < now {
                log("display \(p.displayID) for \(p.label) removed")
                if key == mainKey { mainKey = nil }
                extended[key] = nil
                retire(p)
            }
        }
        // The owner left before its display even existed.
        if let k = mainKey, extended[k] == nil, !sessions.values.contains(where: ownsMain) { mainKey = nil }
        promoteNext()
        checkAddress()
        if sessions.isEmpty && extended.isEmpty { stopTimers() }
    }

    private func stopTimers() {
        statsTimer?.cancel(); statsTimer = nil
        watchdog?.cancel(); watchdog = nil
    }

    /// Called on `net` when one viewer goes away.
    private func remove(_ id: ObjectIdentifier, lost: Bool = false) {
        guard let gone = sessions.removeValue(forKey: id) else { return }
        gone.files.reset()
        gone.pipeline?.grace = lost ? Self.mainGraceLost : Self.mainGrace
        detach(gone)
        injector.releaseAll() // nothing stays held down from the Mac that left
        log("viewer left (\(sessions.count) connected)")
        if sessions.isEmpty {
            DispatchQueue.main.async { self.clipboard.stop() }
            holdAwake(false)
            status("Waiting for a viewer")
        } else {
            connectedStatus()
        }
    }

    private func holdAwake(_ on: Bool) {
        if on, sleepAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Mac Duo viewer connected" as CFString, &sleepAssertion)
        } else if !on, sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }
}
