import AppKit
import Network
import ApplicationServices
import IOKit.pwr_mgt
import BeamCore

// MARK: - Logging (~/Library/Logs/Beam/host.log + stdout)

let logURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Beam")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("host.log")
}()
let logQueue = DispatchQueue(label: "beam.log")
func log(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
    print(line, terminator: "")
    logQueue.async {
        if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: logURL) }
    }
}

// MARK: - Config

struct Config {
    var codec: Codec = .hevc
    var maxWidth = 2560
    var fps = 60
    var bitrate: Int?
    var port = Beam.defaultPort
    var remoteCursor = false

    init(_ args: [String]) {
        var it = args.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--hevc": codec = .hevc
            case "--h264": codec = .h264
            case "--remote-cursor": remoteCursor = true
            case "--max-width": maxWidth = Int(it.next() ?? "") ?? maxWidth
            case "--fps": fps = Int(it.next() ?? "") ?? fps
            case "--mbps": bitrate = (Int(it.next() ?? "") ?? 20) * 1_000_000
            case "--port": port = UInt16(it.next() ?? "") ?? port
            default: break
            }
        }
    }
}

/// Pairing code lives in ~/Library/Application Support/Beam/code (0600), created once.
func loadCode() -> String {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Beam")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("code")
    if let c = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
        return c
    }
    let c = Beam.newCode()
    try? c.write(to: file, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    return c
}

// MARK: - Server

/// One connected viewer Mac, with its own flow-control state.
final class Session {
    let conn: FramedConnection
    let direct: Bool
    var seq: UInt32 = 0
    var acked: UInt32 = 0
    var sentAt: [UInt32: UInt64] = [:]
    var gotKey = false // P-frames are useless before this viewer's first keyframe
    let files: FileTransfer
    init(_ conn: FramedConnection, direct: Bool, queue: DispatchQueue) {
        self.conn = conn; self.direct = direct
        files = FileTransfer(queue: queue)
        files.send = { [weak conn] t, d in conn?.send(t, d) }
        files.onLog = { log($0) }
    }
    var unacked: UInt32 { seq &- acked }
}

final class Server {
    let cfg: Config
    let code: String
    let net = DispatchQueue(label: "beam.net", qos: .userInteractive)
    let media = DispatchQueue(label: "beam.media", qos: .userInteractive)
    let capturer: Capturer
    let encoder: Encoder
    let injector = Injector()
    let clipboard = ClipboardSync()
    var listener: NWListener?
    /// Every connected viewer gets the same stream; all of them can use keyboard + mouse.
    var sessions: [ObjectIdentifier: Session] = [:]
    static let maxSessions = 4
    var gated = false          // encoder paused because some viewer's link is backed up
    var drops = 0              // times the gate closed
    var bitrate = 0, maxBitrate = 0
    var lastBackoff: UInt64 = 0, lastRaise: UInt64 = 0
    var ackRttSum = 0.0, ackRttN = 0
    static let maxQueueAgeMs = 300.0
    static let maxUnacked: UInt32 = 24
    var starting = false
    var sleepAssertion: IOPMAssertionID = 0
    var onStatus: ((String) -> Void)?
    var onTransfer: ((TransferStatus) -> Void)?

    init(cfg: Config, code: String) {
        self.cfg = cfg
        self.code = code
        capturer = Capturer(queue: media)
        encoder = Encoder(codec: cfg.codec, queue: media)
        capturer.showsCursor = cfg.remoteCursor
        clipboard.onLog = { log($0) }
        clipboard.send = { [weak self] d in self?.net.async { self?.broadcast(.clipboard, d, except: nil) } }
        capturer.onFrame = { [weak self] pb, t in self?.encoder.encode(pb, captured: t) }
        capturer.onStop = { [weak self] _ in self?.net.async { self?.dropAll() } }
        encoder.onOutput = { [weak self] isKey, fmt, frame, ns in self?.net.async { self?.send(isKey: isKey, format: fmt, frame: frame, captureNs: ns) } }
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
        let allDirect = sessions.values.allSatisfy(\.direct)
        let anyDirect = sessions.values.contains(where: \.direct)
        let how = allDirect ? "direct link" : anyDirect ? "direct link + Wi-Fi" : "Wi-Fi"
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

    private func broadcast(_ type: MsgType, _ data: Data, except: Session?) {
        for s in sessions.values where s !== except { s.conn.send(type, data) }
    }

    private func accept(_ c: NWConnection) {
        let fc = FramedConnection(c, queue: net)
        let id = ObjectIdentifier(fc)
        fc.onState = { [weak self, weak fc] st in
            guard let self, let fc else { return }
            switch st {
            case .ready:
                guard self.sessions.count < Self.maxSessions else { log("refused \(c.endpoint): \(Self.maxSessions) viewers already"); fc.cancel(); return }
                let session = Session(fc, direct: "\(c.endpoint)".contains("awdl"), queue: self.net)
                session.files.onStatus = { [weak self] st in self?.onTransfer?(st) }
                self.sessions[id] = session
                log("viewer joined: \(c.endpoint) (\(self.sessions.count) connected)")
                self.connectedStatus()
                if self.sessions.count == 1 {
                    self.gated = false
                    self.media.async { self.encoder.paused = false }
                    self.drops = 0
                    if self.maxBitrate > 0 { self.setRate(self.maxBitrate) }
                    DispatchQueue.main.async { self.clipboard.start() }
                }
                self.beginStreaming()
            case .failed(let e):
                log("conn \(c.endpoint) failed: \(e)")
                self.remove(id)
            case .cancelled:
                self.remove(id)
            default: break
            }
        }
        fc.onMessage = { [weak self] type, data in
            guard let self, let session = self.sessions[id] else { return }
            switch type {
            case .input: self.injector.handle(data)
            case .keyframeRequest: self.encoder.requestKeyframe()
            case .ping: session.conn.send(.pong, data)
            case .clipboard:
                self.clipboard.apply(data)
                self.broadcast(.clipboard, data, except: session) // and on to the other Macs
            case .frameAck:
                var r = ByteReader(data)
                if let s = try? r.u32() { self.ack(session, s) }
            case .fileOffer, .fileChunk, .fileAck, .fileDone, .fileCancel:
                session.files.handle(type, data)
            default: break
            }
        }
        fc.start()
    }

    private var statsTimer: DispatchSourceTimer?
    private var watchdog: DispatchSourceTimer?
    static let deadAfterMs = 3000.0

    /// Once a second: a viewer that hasn't acked anything for 3 s is gone (quit, asleep, out of
    /// range). Drop it so it can't hold the pacing gate closed for everyone else. A live viewer
    /// that got dropped reconnects on its own.
    private func checkStalled() {
        let now = nowNs()
        for (id, s) in sessions where s.unacked > 0 {
            guard let t = s.sentAt[s.acked &+ 1], Double(now &- t) / 1e6 > Self.deadAfterMs else { continue }
            log("viewer \(s.conn.connection.endpoint) not responding for 3 s — dropping it")
            s.conn.cancel()
            remove(id)
        }
        updateGate()
    }

    private func beginStreaming() {
        holdAwake(true)
        if watchdog == nil {
            let w = DispatchSource.makeTimerSource(queue: net)
            w.schedule(deadline: .now() + 1, repeating: 1)
            w.setEventHandler { [weak self] in self?.checkStalled() }
            w.resume()
            watchdog = w
        }
        if statsTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: media)
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { [weak self] in
                guard let self else { return }
                let s = self.encoder.stats()
                let held = self.encoder.takeHeld()
                self.net.async {
                    let rtt = self.ackRttN > 0 ? String(format: "%.0f ms", self.ackRttSum / Double(self.ackRttN)) : "-"
                    self.ackRttSum = 0; self.ackRttN = 0
                    let unacked = self.sessions.values.map(\.unacked).max() ?? 0
                    log("stats: \(self.sessions.count) viewer(s), \(s), held \(held), frame send→ack \(rtt), \(self.bitrate / 1_000_000) Mbps, gate closes \(self.drops), unacked \(unacked)")
                }
            }
            t.resume()
            statsTimer = t
        }
        if capturer.isRunning { encoder.requestKeyframe(); return } // the new viewer needs a keyframe
        if starting { return }
        starting = true
        Task {
            defer { net.async { self.starting = false } }
            do {
                let (w, h) = try await capturer.start(maxWidth: cfg.maxWidth, fps: cfg.fps)
                injector.displayID = capturer.displayID
                let rate = cfg.bitrate ?? max(8_000_000, Int(Double(w * h * cfg.fps) * 0.08))
                try media.sync { try encoder.setup(width: w, height: h, fps: cfg.fps, bitrate: rate) }
                net.async { self.maxBitrate = rate; self.bitrate = rate }
                // Everyone left while we were starting up.
                net.async { if self.sessions.isEmpty { self.capturer.stop(); self.media.async { self.encoder.invalidate() } } }
            } catch {
                log("start failed: \(error.localizedDescription)")
                status("Error: \(error.localizedDescription) — check Screen Recording permission")
                net.async { self.dropAll() }
            }
        }
    }

    /// Called on `net` when one viewer goes away.
    private func remove(_ id: ObjectIdentifier) {
        guard let gone = sessions.removeValue(forKey: id) else { return }
        gone.files.reset()
        injector.releaseAll() // nothing stays held down from the Mac that left
        log("viewer left (\(sessions.count) connected)")
        if sessions.isEmpty { stopStreaming() } else { connectedStatus(); updateGate() }
    }

    /// Called on `net`.
    private func dropAll() {
        for s in sessions.values { s.conn.cancel() }
        sessions.removeAll()
        stopStreaming()
    }

    private func stopStreaming() {
        log("session: \(drops) congestion drops")
        statsTimer?.cancel()
        statsTimer = nil
        watchdog?.cancel()
        watchdog = nil
        gated = false
        DispatchQueue.main.async { self.clipboard.stop() }
        injector.releaseAll()
        capturer.stop()
        media.async { self.encoder.invalidate() }
        holdAwake(false)
        status("Waiting for a viewer")
    }

    private func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Called on `net`. One encode, sent to every viewer. Encoded frames are never dropped
    /// (that would break the reference chain); if any viewer's link backs up we close a gate in
    /// front of the encoder instead, so all viewers stay smooth and in step.
    private func send(isKey: Bool, format: Data, frame: Data, captureNs: UInt64) {
        for s in sessions.values {
            if !isKey && !s.gotKey { continue }
            if isKey { s.gotKey = true; s.conn.send(.format, format) }
            s.seq &+= 1
            s.sentAt[s.seq] = nowNs()
            var payload = ByteWriter()
            payload.u8(isKey ? 1 : 0)
            payload.u32(s.seq)
            payload.u64(captureNs)
            payload.bytes(frame)
            s.conn.send(.frame, payload.data)
        }
        updateGate()
    }

    private func congested(_ s: Session) -> Bool {
        let unacked = s.unacked
        if unacked == 0 { return false }
        if unacked > Self.maxUnacked { return true }
        guard let t = s.sentAt[s.acked &+ 1] else { return false }
        return Double(nowNs() &- t) / 1e6 > Self.maxQueueAgeMs
    }

    private func updateGate() {
        if !gated, sessions.values.contains(where: congested) {
            gated = true
            drops += 1
            backOff()
            media.async { self.encoder.paused = true }
        } else if gated, sessions.values.allSatisfy({ $0.unacked <= 1 }) {
            gated = false
            media.async { self.encoder.paused = false }
        }
    }

    private func ack(_ session: Session, _ seq: UInt32) {
        guard seq &- session.acked < (1 << 31), seq != session.acked else { return }
        if let t = session.sentAt[seq] { ackRttSum += Double(nowNs() &- t) / 1e6; ackRttN += 1 }
        var k = session.acked &+ 1
        while k != seq &+ 1 { session.sentAt[k] = nil; k &+= 1 }
        session.acked = seq
        updateGate()
        // Clean for 2 s → creep the bitrate back up.
        let now = nowNs()
        if !gated, bitrate < maxBitrate, now &- lastBackoff > 2_000_000_000, now &- lastRaise > 1_000_000_000 {
            lastRaise = now
            setRate(min(maxBitrate, bitrate * 115 / 100))
        }
    }

    private func backOff() {
        let now = nowNs()
        guard now &- lastBackoff > 500_000_000 else { return }
        lastBackoff = now
        setRate(max(4_000_000, bitrate * 75 / 100))
    }

    private func setRate(_ r: Int) {
        guard r != bitrate || r == maxBitrate else { return }
        bitrate = r
        media.async { self.encoder.setBitrate(r) }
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

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var item: NSStatusItem!
    var server: Server!
    let permissions = PermissionsWindow()
    let statusLine = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    let transferLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let transferDetail = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let cancelTransferItem = NSMenuItem(title: "Cancel Transfer", action: #selector(cancelTransfer), keyEquivalent: "")
    var connectedDot = ""
    var transferHide: DispatchWorkItem?
    var transferActive = false

    func applicationDidFinishLaunching(_ n: Notification) {
        let cfg = Config(CommandLine.arguments)
        let code = loadCode()

        log("permissions: screen=\(PermissionsWindow.screenOK) accessibility=\(PermissionsWindow.inputOK)")
        permissions.showIfNeeded()

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Menu-bar logo: two linked displays (template image follows light/dark menu bar).
        let logo = NSImage(systemSymbolName: "display.2", accessibilityDescription: "Mac Duo")
        logo?.isTemplate = true
        item.button?.image = logo
        item.button?.imagePosition = .imageLeading
        item.button?.toolTip = "Mac Duo Host"
        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        for t in [transferLine, transferDetail, cancelTransferItem] { t.isHidden = true; menu.addItem(t) }
        transferLine.isEnabled = false
        transferDetail.isEnabled = false
        cancelTransferItem.target = self
        menu.addItem(.separator())
        let codeItem = NSMenuItem(title: "Copy Pairing Code (\(code))", action: #selector(copyCode), keyEquivalent: "")
        codeItem.target = self
        codeItem.representedObject = code
        menu.addItem(codeItem)
        // Open at Login: on by default so the Mac mini is always reachable after a restart.
        if !UserDefaults.standard.bool(forKey: "loginItemConfigured") {
            UserDefaults.standard.set(true, forKey: "loginItemConfigured")
            if LoginItem.set(true) { log("login item: enabled") }
        }
        let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(loginItem)
        let sendItem = NSMenuItem(title: "Send Files to Connected Macs…", action: #selector(chooseFilesToSend), keyEquivalent: "")
        sendItem.target = self
        menu.addItem(sendItem)
        let permItem = NSMenuItem(title: "Check Permissions…", action: #selector(showPermissions), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Mac Duo Host", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        // Drag files onto the menu-bar icon to send them to the connected Mac(s).
        item.button?.window?.registerForDraggedTypes([.fileURL])
        item.button?.window?.delegate = self

        server = Server(cfg: cfg, code: code)
        server.onStatus = { [weak self] s in
            // Friendly wording for the menu; the log keeps the technical detail.
            self?.statusLine.title = s.hasPrefix("Waiting") ? "Ready — waiting for your Mac" : s
            self?.connectedDot = s.hasPrefix("●") ? " ●" : ""
            if self?.transferActive == false { self?.refreshButtonTitle(nil) } // don't wipe "↓ 34%"
            // A viewer tried to connect but we can't capture or inject yet: ask on this screen.
            if s.hasPrefix("●") || s.hasPrefix("Error"), !PermissionsWindow.allOK { self?.permissions.show() }
        }
        server.onTransfer = { [weak self] st in DispatchQueue.main.async { self?.showTransfer(st) } }
        do { try server.start() } catch {
            log("listener failed: \(error)")
            statusLine.title = "Error: \(error.localizedDescription)"
        }
        log("host up on port \(cfg.port), codec \(cfg.codec)")
    }

    @objc func showPermissions() { permissions.show() }

    @objc func cancelTransfer() { server.cancelTransfers() }

    /// Menu bar shows "↓ 34%" next to the icon; the menu shows name, size, speed and time left.
    func showTransfer(_ st: TransferStatus) {
        transferHide?.cancel()
        transferHide = nil
        transferActive = st.isActive
        transferLine.title = st.title
        transferDetail.title = st.detail
        transferLine.isHidden = false
        transferDetail.isHidden = false
        cancelTransferItem.isHidden = !st.isActive
        transferLine.image = NSImage(systemSymbolName: st.incoming ? "arrow.down.circle" : "arrow.up.circle", accessibilityDescription: nil)
        if st.isActive {
            refreshButtonTitle(st.short)
        } else {
            refreshButtonTitle(st.state == .done ? " ✓" : nil)
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                for t in [self.transferLine, self.transferDetail, self.cancelTransferItem] { t.isHidden = true }
                self.transferHide = nil
                self.refreshButtonTitle(nil)
            }
            transferHide = w
            DispatchQueue.main.asyncAfter(deadline: .now() + (st.state == .done ? 6 : 4), execute: w)
        }
    }

    func refreshButtonTitle(_ transfer: String?) {
        let t = transfer.map { " " + $0.trimmingCharacters(in: .whitespaces) } ?? connectedDot
        item.button?.title = t
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    }

    @objc func chooseFilesToSend() {
        let panel = NSOpenPanel()
        panel.title = "Send to connected Macs"
        panel.prompt = "Send"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { server.sendFiles(panel.urls) }
    }

    // Menu-bar icon as a drop target (NSWindow forwards these to its delegate).
    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !fileURLs(sender).isEmpty, server.hasViewers else { return [] }
        item.button?.highlight(true)
        return .copy
    }
    func draggingExited(_ sender: NSDraggingInfo?) { item.button?.highlight(false) }
    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        item.button?.highlight(false)
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return false }
        server.sendFiles(urls)
        return true
    }

    @objc func toggleLogin(_ sender: NSMenuItem) {
        LoginItem.set(sender.state != .on)
        sender.state = LoginItem.isEnabled ? .on : .off
        log("login item: \(LoginItem.isEnabled ? "enabled" : "disabled")")
    }

    @objc func copyCode(_ sender: NSMenuItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sender.representedObject as? String ?? "", forType: .string)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
