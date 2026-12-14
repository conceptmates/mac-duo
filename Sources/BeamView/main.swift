import AppKit
import Network
import BeamCore

/// Beam viewer: finds the host over Bonjour (or --host IP), shows its screen, sends keyboard + mouse.
///   Beam.app/Contents/MacOS/BeamView [--host 10.0.0.2] [--port 7420] [--code XXXX-XXXX-XXXX] [--reset-code]
final class Viewer: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let net = DispatchQueue(label: "beam.view.net", qos: .userInteractive)
    var window: NSWindow!
    var view: StreamView!
    var conn: FramedConnection?
    var browser: NWBrowser?
    var code = ""
    var host: String?
    /// Prefer Apple's peer-to-peer Wi-Fi (AWDL, what AirPlay/AirDrop use); fall back to the LAN.
    var preferDirect = true
    var directFailures = 0
    var latestResult: NWBrowser.Result?
    var fallbackArmed = false
    /// Direct (AirPlay-style) link only — never route through the Wi-Fi router.
    var directOnly = true
    var baseTitle = "Mac Duo"
    var rtt: (last: Double, min: Double, max: Double, n: Int) = (0, .infinity, 0, 0)
    var pingTimer: DispatchSourceTimer?
    var port = Beam.defaultPort
    var keyMonitor: Any?
    let clipboard = ClipboardSync()
    var files: FileTransfer?
    var remoteCursorArg = false
    var sizedOnce = false
    var connected = false
    let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ n: Notification) {
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--host": host = it.next()
            case "--port": port = UInt16(it.next() ?? "") ?? port
            case "--code": if let c = it.next() { defaults.set(c, forKey: "code") }
            case "--reset-code": defaults.removeObject(forKey: "code")
            case "--link": if let l = it.next() { defaults.set(l, forKey: "link") }
            case "--remote-cursor": remoteCursorArg = true
            default: break
            }
        }
        if host == nil { host = defaults.string(forKey: "host") }
        let linkPref = defaults.string(forKey: "link") ?? "direct"
        preferDirect = linkPref != "lan"
        directOnly = linkPref == "direct"


        buildMenu()
        view = StreamView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        view.remoteCursor = remoteCursorArg
        view.canDrop = { [weak self] in self?.connected == true }
        view.onDropFiles = { [weak self] urls in self?.files?.sendFiles(urls) }
        clipboard.enabled = defaults.object(forKey: "clipboardSync") as? Bool ?? true
        clipboard.onLog = { BeamLog.info("beam-\($0)") }
        clipboard.send = { [weak self] d in self?.net.async { if self?.connected == true { self?.conn?.send(.clipboard, d) } } }
        let savedBuffer = defaults.object(forKey: "bufferMs") as? Double ?? 120
        view.bufferMs = [0, 60, 120].contains(savedBuffer) ? savedBuffer : 120
        updateSmoothnessMenu()
        view.sendInput = { [weak self] d in self?.net.async { if self?.connected == true { self?.conn?.send(.input, d) } } }
        view.onNeedKeyframe = { [weak self] in self?.conn?.send(.keyframeRequest, Data()) }
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.contentView = view
        window.title = "Mac Duo"
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)

        guard let c = defaults.string(forKey: "code") ?? askCode() else { NSApp.terminate(nil); return }
        code = c
        installKeyMonitor()
        connect()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    // Minimal menu so Quit exists; while connected, keys go to the Mac mini, so quit by closing the window.
    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()

        // Status (read-only): who we're connected to, and how.
        statusItem.isEnabled = false
        detailItem.isEnabled = false
        appMenu.addItem(statusItem)
        appMenu.addItem(detailItem)
        appMenu.addItem(.separator())

        // Smoothness = how long we hold frames before showing them. The link is the same in all three.
        let smooth = NSMenuItem(title: "Smoothness", action: nil, keyEquivalent: "")
        let smoothMenu = NSMenu()
        for (title, ms, hint) in [
            ("Fastest", 0.0, "Shows each frame the moment it arrives. Least delay, may stutter."),
            ("Balanced", 60, "Waits 0.06 s to even out small hiccups."),
            ("Smoothest (like AirPlay)", 120, "Waits 0.12 s. Smoothest motion, slight typing delay."),
        ] {
            let item = NSMenuItem(title: title, action: #selector(setSmoothness(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ms
            if #available(macOS 14.4, *) { item.subtitle = hint } else { item.toolTip = hint }
            smoothMenu.addItem(item)
            smoothnessItems.append(item)
        }
        smooth.submenu = smoothMenu
        appMenu.addItem(smooth)

        let clipItem = NSMenuItem(title: "Share Clipboard", action: #selector(toggleClipboard(_:)), keyEquivalent: "")
        clipItem.target = self
        clipItem.state = (defaults.object(forKey: "clipboardSync") as? Bool ?? true) ? .on : .off
        appMenu.addItem(clipItem)
        let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = LoginItem.isEnabled ? .on : .off
        appMenu.addItem(loginItem)
        appMenu.addItem(.separator())

        let codeItem = NSMenuItem(title: "Change Pairing Code…", action: #selector(changeCode), keyEquivalent: "")
        codeItem.target = self
        appMenu.addItem(codeItem)
        appMenu.addItem(NSMenuItem(title: "Quit Mac Duo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    var smoothnessItems: [NSMenuItem] = []

    @objc func setSmoothness(_ sender: NSMenuItem) {
        let ms = sender.representedObject as? Double ?? 120
        defaults.set(ms, forKey: "bufferMs")
        view.bufferMs = ms
        view.resetPacing()
        updateSmoothnessMenu()
    }

    private func updateSmoothnessMenu() {
        for i in smoothnessItems { i.state = (i.representedObject as? Double) == view?.bufferMs ? .on : .off }
    }

    @objc func toggleLogin(_ sender: NSMenuItem) {
        LoginItem.set(sender.state != .on)
        sender.state = LoginItem.isEnabled ? .on : .off
    }

    @objc func toggleClipboard(_ sender: NSMenuItem) {
        let on = sender.state != .on
        sender.state = on ? .on : .off
        defaults.set(on, forKey: "clipboardSync")
        clipboard.enabled = on
    }
    let statusItem = NSMenuItem(title: "Looking for your Mac…", action: nil, keyEquivalent: "")
    let detailItem = NSMenuItem(title: "Make sure Wi-Fi is on", action: nil, keyEquivalent: "")
    var linkLabel = ""

    /// Status lines in the menu, from the connection's real network path.
    private func updateLinkStatus(_ c: FramedConnection, name: String) {
        let iface = c.connection.currentPath?.availableInterfaces.first?.name ?? ""
        linkLabel = iface.hasPrefix("awdl") ? "Direct link"
                  : iface.hasPrefix("bridge") ? "Thunderbolt cable"
                  : "Through your Wi-Fi router"
        let label = linkLabel
        DispatchQueue.main.async {
            self.statusItem.title = "● Connected to \(name)"
            self.detailItem.title = label
        }
    }

    private func showDisconnected(_ text: String, _ detail: String = "Trying again…") {
        DispatchQueue.main.async { self.statusItem.title = text; self.detailItem.title = detail }
    }

    @objc func changeCode() {
        guard let c = askCode() else { return }
        code = c
        net.async { self.retry() }
    }


    private func askCode() -> String? {
        let alert = NSAlert()
        alert.messageText = "Pair with your Mac"
        alert.informativeText = "Enter the code shown under the Mac Duo menu-bar icon on the host Mac."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "XXXX-XXXX-XXXX"
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let c = Beam.normalize(code: field.stringValue)
        guard !c.isEmpty else { return nil }
        defaults.set(c, forKey: "code")
        return c
    }

    private func setTitle(_ s: String) { DispatchQueue.main.async { self.window.title = s } }

    // MARK: Connection

    private func connect() {
        if let host {
            open(.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!), name: host, link: .lan)
            return
        }
        setTitle("Mac Duo — looking for a Mac on the network…")
        let bp = NWParameters.tcp
        bp.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Beam.serviceType, domain: nil), using: bp)
        fallbackArmed = false
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.conn == nil, let r = results.first else { return }
            self.latestResult = r
            let awdl = r.interfaces.first { $0.name.hasPrefix("awdl") }
            let tryDirect = self.preferDirect && (self.directOnly || self.directFailures < 2)
            if tryDirect, let awdl {
                self.openResult(r, link: .direct, interface: awdl)
            } else if self.directOnly {
                self.setTitle("Mac Duo — looking for your Mac…")
                self.showDisconnected("Looking for your Mac…", "Make sure Wi-Fi is on on both Macs")
            } else if tryDirect, !self.fallbackArmed {
                // Not seen on the direct link yet; give it 3 s, then use the LAN.
                self.fallbackArmed = true
                self.net.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.conn == nil, let r = self.latestResult else { return }
                    self.openResult(r, link: .lan, interface: nil)
                }
            } else if !tryDirect {
                self.openResult(r, link: .lan, interface: nil)
            }
        }
        b.stateUpdateHandler = { st in if case .failed(let e) = st { BeamLog.info("browse failed: \(e)") } }
        b.start(queue: net)
        browser = b
    }

    private func openResult(_ r: NWBrowser.Result, link: Beam.Link, interface: NWInterface?) {
        var name = "Mac"
        if case let .service(n, _, _, _) = r.endpoint { name = n }
        browser?.cancel()
        browser = nil
        open(r.endpoint, name: name, link: link, interface: interface)
    }

    private func open(_ endpoint: NWEndpoint, name: String, link: Beam.Link, interface: NWInterface? = nil) {
        let via = link == .direct ? "Direct link" : "Wi-Fi"
        setTitle("Mac Duo — connecting to \(name) via \(via)…")
        let c = FramedConnection(NWConnection(to: endpoint, using: Beam.parameters(code: code, link: link, interface: interface)), queue: net)
        conn = c
        files?.reset()
        let ft = FileTransfer(queue: net)
        ft.send = { [weak c] t, d in c?.send(t, d) }
        ft.onLog = { BeamLog.info($0) }
        ft.onProgress = { [weak self] name, frac, done, incoming in
            let text = done ? (incoming ? "Received \(name) — in Downloads" : "Sent \(name) ✓")
                            : String(format: "%@ %@… %.0f%%", incoming ? "Receiving" : "Sending", name, frac * 100)
            DispatchQueue.main.async { self?.view.showToast(text, autoHide: done) }
        }
        files = ft
        c.onState = { [weak self, weak c] st in
            guard let self, let c, self.conn === c else { return }
            switch st {
            case .ready:
                self.connected = true
                if link == .direct { self.directFailures = 0 }
                self.baseTitle = "Mac Duo — \(name) · \(via)"
                self.setTitle(self.baseTitle)
                self.startPings(c)
                self.updateLinkStatus(c, name: name)
                DispatchQueue.main.async { self.clipboard.start() }
                c.send(.keyframeRequest, Data())
            case .waiting(let e), .failed(let e):
                self.connected = false
                let tls = "\(e)".contains("-98") || "\(e)".lowercased().contains("tls") || "\(e)".lowercased().contains("handshake")
                self.setTitle(tls ? "Mac Duo — wrong pairing code" : "Mac Duo — can't reach \(name), trying again…")
                self.showDisconnected(tls ? "Wrong pairing code" : "Can't reach \(name)", tls ? "Use Change Pairing Code…" : "Trying again…")
                if link == .direct && !tls { self.directFailures += 1 }
                self.retry()
            case .cancelled:
                // We only get here for our *current* connection, so the host (or the link)
                // closed it, not us — reconnect.
                self.connected = false
                self.showDisconnected("Connection lost", "Reconnecting…")
                self.retry()
            default: break
            }
        }
        c.onMessage = { [weak self] type, data in
            guard let self else { return }
            switch type {
            case .format:
                if let size = self.view.applyFormat(data) {
                    DispatchQueue.main.async { self.videoSizeChanged(size) }
                }
            case .frame:
                if data.count > 5 {
                    var ack = ByteWriter(); ack.bytes(data.subdata(in: data.startIndex + 1 ..< data.startIndex + 5))
                    c.send(.frameAck, ack.data)
                }
                self.view.receive(data)
            case .clipboard:
                self.clipboard.apply(data)
            case .fileOffer, .fileChunk, .fileAck, .fileDone:
                self.files?.handle(type, data)
            case .pong:
                var rd = ByteReader(data)
                if let sent = try? rd.u64() {
                    let ms = Double(DispatchTime.now().uptimeNanoseconds &- sent) / 1e6
                    self.rtt = (ms, min(self.rtt.min, ms), max(self.rtt.max, ms), self.rtt.n + 1)
                    let label = self.linkLabel
                    DispatchQueue.main.async { self.detailItem.title = String(format: "%@ · %.0f ms", label, ms) }
                }
            default: break
            }
        }
        c.start()
        // A connection can sit in "preparing" forever (e.g. a dead route); give up and retry.
        net.asyncAfter(deadline: .now() + 5) { [weak self, weak c] in
            guard let self, let c, self.conn === c, !self.connected else { return }
            self.setTitle("Mac Duo — \(name) not answering, retrying…")
            if link == .direct { self.directFailures += 1 }
            self.retry()
        }
    }

    /// Round-trip time to the host, once a second, shown in the title bar.
    private func startPings(_ c: FramedConnection) {
        pingTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: net)
        t.schedule(deadline: .now() + 0.5, repeating: 1)
        t.setEventHandler { [weak self, weak c] in
            guard let self, let c, self.conn === c, self.connected else { self?.pingTimer?.cancel(); return }
            var w = ByteWriter(); w.u64(DispatchTime.now().uptimeNanoseconds)
            c.send(.ping, w.data)
        }
        t.resume()
        pingTimer = t
    }

    private func retry() {
        conn?.cancel()
        conn = nil
        net.asyncAfter(deadline: .now() + 2) { [weak self] in
            DispatchQueue.main.async { self?.connect() }
        }
    }

    private func videoSizeChanged(_ size: CGSize) {
        view.videoSize = size
        window.contentAspectRatio = size
        guard !sizedOnce, let screen = window.screen ?? NSScreen.main else { return }
        sizedOnce = true
        let scale = screen.backingScaleFactor
        var s = CGSize(width: size.width / scale, height: size.height / scale)
        // Low-res hosts (1080p) on a Retina laptop: show at 1:1 points, capped to the screen.
        if s.width < 900 { s = size }
        let vis = screen.visibleFrame.size
        let fit = min(1, vis.width * 0.95 / s.width, vis.height * 0.95 / s.height)
        window.setContentSize(CGSize(width: s.width * fit, height: s.height * fit))
        window.center()
    }

    // MARK: Keyboard — a local monitor sees ⌘-shortcuts and key-ups before AppKit eats them.

    private static let modifierFlag: [UInt16: NSEvent.ModifierFlags] = [
        54: .command, 55: .command, 56: .shift, 60: .shift, 58: .option, 61: .option,
        59: .control, 62: .control, 57: .capsLock, 63: .function,
    ]

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
            guard let self, self.connected, e.window === self.window, self.window.isKeyWindow else { return e }
            let down: Bool
            switch e.type {
            case .keyDown: down = true
            case .keyUp: down = false
            default: down = Self.modifierFlag[e.keyCode].map { e.modifierFlags.contains($0) } ?? false
            }
            var w = ByteWriter()
            w.u8(InputKind.key.rawValue)
            w.u16(e.keyCode)
            w.u8(down ? 1 : 0)
            w.u8(e.type == .keyDown && e.isARepeat ? 1 : 0)
            w.u64(UInt64(e.modifierFlags.rawValue))
            let d = w.data
            self.net.async { self.conn?.send(.input, d) }
            return nil
        }
    }

    // Leaving the window (⌘Tab etc.) — make sure no modifier stays stuck on the host.
    func windowDidResignKey(_ n: Notification) {
        for code: UInt16 in [55, 54, 56, 60, 58, 61, 59, 62] {
            var w = ByteWriter()
            w.u8(InputKind.key.rawValue); w.u16(code); w.u8(0); w.u8(0); w.u64(0)
            let d = w.data
            net.async { if self.connected { self.conn?.send(.input, d) } }
        }
    }
}

let app = NSApplication.shared
let viewer = Viewer()
app.delegate = viewer
app.setActivationPolicy(.regular)
app.run()
