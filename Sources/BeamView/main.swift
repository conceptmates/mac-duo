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
    /// How to reach the host. `any` (Automatic) = Apple's peer-to-peer Wi-Fi (AWDL, what AirPlay and
    /// AirDrop use) when it is nearby, else Tailscale. The plain LAN only when asked for (`--link lan`).
    var linkMode: Beam.Link { Beam.Link(rawValue: defaults.string(forKey: "connection") ?? "") ?? .any }
    var linkItems: [NSMenuItem] = []
    static let nearbyWait = 5.0
    // Below: only used on `net`.
    var connLink = Beam.Link.direct   // of `conn`
    var upgrade: FramedConnection?    // direct link being set up while `conn` still runs over Tailscale
    var upgradeAnswers = 0            // pings it answered so far
    var directFailures = 0            // in a row, counting links that died within seconds
    var rejected: Set<String> = []    // hosts nearby that refused our code: someone else's Mac
    var otherAddress = false          // the typed address didn't answer: try the one the host told us
    var lastNetwork = ""
    var generation = 0                // bumped by retry(): what an earlier round scheduled is void
    var connectedAt = Date.distantPast, lastHeard = Date.distantPast
    var nearbyTimer: DispatchSourceTimer?
    var nearbyWaitNext = 15.0
    let pathMonitor = NWPathMonitor()
    var awayUntil = Date.distantPast  // --pretend-away: act as if the host weren't nearby (testing)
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
    var hostName = "Mac"
    /// "main" = the host makes a display sized to this screen and uses it as its main one.
    /// "extend" = same, but as an extra display next to its own (like Sidecar).
    /// "mirror" = show the host's own main screen.
    var screenMode: String { defaults.string(forKey: "screenMode") ?? "main" }
    var screenItems: [NSMenuItem] = []
    var wantFullScreen = false
    var keepWindowed = false      // the person left full screen: don't force it on the next reconnect
    var changingFullScreen = false // the animation is running; resizing now would break it
    var lastVideoSize: CGSize?
    var lastRequest: DisplayRequest?
    let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ n: Notification) {
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--host": host = it.next()
            case "--port": port = UInt16(it.next() ?? "") ?? port
            case "--code": if let c = it.next() { defaults.set(c, forKey: "code") }
            case "--reset-code": defaults.removeObject(forKey: "code")
            case "--link": if let l = it.next() { defaults.set(l == "auto" ? "any" : l, forKey: "connection") }
            case "--pretend-away": awayUntil = Date().addingTimeInterval(Double(it.next() ?? "") ?? 0)
            case "--remote-cursor": remoteCursorArg = true
            default: break
            }
        }
        if host == nil { host = defaults.string(forKey: "host") }
        buildMenu()
        view = StreamView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        view.remoteCursor = remoteCursorArg
        view.canDrop = { [weak self] in self?.connected == true }
        view.onDropFiles = { [weak self] urls in self?.net.async { self?.files?.sendFiles(urls) } }
        view.hud.onCancel = { [weak self] in self?.net.async { self?.files?.cancelAll() } }
        clipboard.enabled = defaults.object(forKey: "clipboardSync") as? Bool ?? true
        clipboard.onLog = { BeamLog.info("beam-\($0)") }
        clipboard.send = { [weak self] d in
            self?.net.async {
                guard let self, self.connected else { return }
                guard d.count <= self.connLink.maxClipboardBytes else {
                    DispatchQueue.main.async { self.view.showToast("Too big to copy over Tailscale. Drop it here as a file instead.", autoHide: true) }
                    return
                }
                self.conn?.send(.clipboard, d)
            }
        }
        let savedBuffer = defaults.object(forKey: "bufferMs") as? Double ?? StreamView.autoBuffer
        view.bufferMs = [0, 60, 120].contains(savedBuffer) ? savedBuffer : StreamView.autoBuffer
        updateSmoothnessMenu()
        view.sendInput = { [weak self] d in self?.net.async { if self?.connected == true { self?.conn?.send(.input, d) } } }
        view.onNeedKeyframe = { [weak self] in self?.net.async { self?.conn?.send(.keyframeRequest, Data()) } }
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
        view.showMessage("Looking for your Mac…", "Make sure Wi-Fi is on on both Macs")
        watchNetwork()
        net.async { self.connect() }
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

        // Screen: a display of its own (fits this Mac) or the host's main screen.
        let screen = NSMenuItem(title: "Screen", action: nil, keyEquivalent: "")
        let screenMenu = NSMenu()
        for (title, mode, hint) in [
            ("Main Display (fits this Mac)", "main", "The Mac mini works at this screen's size. Its own monitor and other MacBooks show the same picture."),
            ("Second Display (fits this Mac)", "extend", "An empty extra display next to its own monitor, like Sidecar."),
            ("Mirror Its Main Screen", "mirror", "Show the screen the Mac mini's own monitor shows."),
        ] {
            let item = NSMenuItem(title: title, action: #selector(setScreenMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode
            if #available(macOS 14.4, *) { item.subtitle = hint } else { item.toolTip = hint }
            screenMenu.addItem(item)
            screenItems.append(item)
        }
        screen.submenu = screenMenu
        appMenu.addItem(screen)
        updateScreenMenu()

        // Connection: which way to the host.
        let link = NSMenuItem(title: "Connection", action: nil, keyEquivalent: "")
        let linkMenu = NSMenu()
        for (title, mode, hint) in [
            ("Automatic", Beam.Link.any, "Direct link when the Macs are near each other, Tailscale from anywhere else."),
            ("Direct Link Only", .direct, "Apple's Mac-to-Mac Wi-Fi, like AirPlay. Fastest."),
            ("Tailscale Only", .tailscale, "Over the internet or your network. Tailscale must be on on both Macs."),
        ] {
            let item = NSMenuItem(title: title, action: #selector(setLinkMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            if #available(macOS 14.4, *) { item.subtitle = hint } else { item.toolTip = hint }
            linkMenu.addItem(item)
            linkItems.append(item)
        }
        linkMenu.addItem(.separator())
        let addressItem = NSMenuItem(title: "Tailscale Address…", action: #selector(changeTailscaleAddress), keyEquivalent: "")
        addressItem.target = self
        linkMenu.addItem(addressItem)
        link.submenu = linkMenu
        appMenu.addItem(link)
        updateLinkMenu()

        // Smoothness = how long we hold frames before showing them. The link is the same in all three.
        let smooth = NSMenuItem(title: "Smoothness", action: nil, keyEquivalent: "")
        let smoothMenu = NSMenu()
        for (title, ms, hint) in [
            ("Automatic", StreamView.autoBuffer, "Shortest delay the link allows right now, longer only while it is shaky."),
            ("Fastest", 0.0, "Shows each frame the moment it arrives. Least delay, may stutter."),
            ("Balanced", 60.0, "Waits 0.06 s to even out small hiccups."),
            ("Smoothest (like AirPlay)", 120.0, "Waits 0.12 s. Smoothest motion, slight typing delay."),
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

    @objc func setScreenMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String, mode != screenMode else { return }
        defaults.set(mode, forKey: "screenMode")
        updateScreenMenu()
        sizedOnce = false
        wantFullScreen = mode != "mirror"
        keepWindowed = false
        if mode == "mirror", window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        sendDisplayRequest(picked: true)
    }

    @objc func setLinkMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, raw != linkMode.rawValue else { return }
        defaults.set(raw, forKey: "connection")
        updateLinkMenu()
        reconnectNow()
    }

    private func updateLinkMenu() {
        for i in linkItems { i.state = (i.representedObject as? String) == linkMode.rawValue ? .on : .off }
    }

    private func reconnectNow() {
        showDisconnected("Connecting…", "")
        net.async {
            self.directFailures = 0
            self.rejected.removeAll()
            self.otherAddress = false
            self.nearbyWaitNext = 15
            self.retry(after: 0)
        }
    }

    @objc func changeTailscaleAddress() {
        let learned = defaults.string(forKey: "tailscaleHost")
        let alert = NSAlert()
        alert.messageText = "Tailscale address of your other Mac"
        alert.informativeText = learned == nil
            ? "Copy it from the Mac Duo icon in that Mac's menu bar. If the two Macs connect near each other once, this is filled in by itself."
            : "Your other Mac told this one its address: \(learned!). Leave this empty to use that."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = learned ?? "100.x.y.z"
        field.stringValue = defaults.string(forKey: "tailscaleManual") ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let typed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed != defaults.string(forKey: "tailscaleManual") ?? "" else { return }
        if typed.isEmpty { defaults.removeObject(forKey: "tailscaleManual") } else { defaults.set(typed, forKey: "tailscaleManual") }
        net.async { if !self.connected || self.connLink == .tailscale { DispatchQueue.main.async { self.reconnectNow() } } }
    }

    private func updateScreenMenu() {
        for i in screenItems { i.state = (i.representedObject as? String) == screenMode ? .on : .off }
    }

    /// What this Mac's screen looks like, for the host to build a matching display.
    /// Uses the full-screen area (below the notch, if any). Call on main.
    private func makeDisplayRequest(picked: Bool = false) -> DisplayRequest {
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let scale = screen.backingScaleFactor
        let pt = CGSize(width: screen.frame.width, height: screen.frame.height - screen.safeAreaInsets.top)
        var mm = CGSize.zero
        if let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let full = CGDisplayScreenSize(CGDirectDisplayID(n.uint32Value))
            mm = CGSize(width: full.width, height: full.height * pt.height / max(1, screen.frame.height))
        }
        var id = defaults.string(forKey: "viewerID") ?? ""
        if id.isEmpty { id = UUID().uuidString; defaults.set(id, forKey: "viewerID") }
        let fps = screen.maximumFramesPerSecond
        return DisplayRequest(extend: screenMode != "mirror", main: screenMode == "main", takeMain: picked,
                              pixelWidth: Int(pt.width * scale), pixelHeight: Int(pt.height * scale),
                              pointWidth: Int(pt.width), pointHeight: Int(pt.height),
                              mmWidth: Int(mm.width), mmHeight: Int(mm.height), fps: min(60, max(30, fps)),
                              viewerID: id, viewerName: Host.current().localizedName ?? "Mac")
    }

    /// Tell the host which screen to stream (on connect, on a menu change, on moving screens).
    private func sendDisplayRequest(picked: Bool = false) {
        let req = makeDisplayRequest(picked: picked)
        lastRequest = req
        if req.extend {
            let scale = req.pixelWidth == req.pointWidth ? "" : " (\(req.pointWidth)×\(req.pointHeight) at 2×)"
            BeamLog.info("beam-display: asking for \(req.main ? "the main" : "a second") display \(req.pixelWidth)×\(req.pixelHeight) px\(scale)")
        }
        net.async { [weak self] in
            guard let self, self.connected, let c = self.conn else { return }
            c.send(.displayRequest, req.data)
        }
    }

    // The window moved to a different screen (e.g. the laptop's own vs an external monitor):
    // ask for a display that fits the new one.
    func windowDidChangeScreen(_ n: Notification) {
        guard connected, screenMode != "mirror", let old = lastRequest else { return }
        let req = makeDisplayRequest()
        guard req.pixelWidth != old.pixelWidth || req.pixelHeight != old.pixelHeight else { return }
        sizedOnce = false
        sendDisplayRequest()
    }

    @objc func setSmoothness(_ sender: NSMenuItem) {
        let ms = sender.representedObject as? Double ?? StreamView.autoBuffer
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
    private func updateLinkStatus(_ c: FramedConnection, name: String, link: Beam.Link) {
        let iface = c.connection.currentPath?.availableInterfaces.first?.name ?? ""
        linkLabel = link == .tailscale ? "Over Tailscale"
                  : iface.hasPrefix("awdl") ? "Direct link"
                  : iface.hasPrefix("bridge") ? "Thunderbolt cable"
                  : "Through your Wi-Fi router"
        let label = linkLabel
        DispatchQueue.main.async {
            self.statusItem.title = "● Connected to \(name)"
            self.detailItem.title = label
        }
    }

    private func showDisconnected(_ text: String, _ detail: String = "Trying again…") {
        DispatchQueue.main.async {
            self.statusItem.title = text; self.detailItem.title = detail
            self.view.showMessage(text, detail)
        }
    }

    @objc func changeCode() {
        let before = Beam.normalize(code: defaults.string(forKey: "code") ?? "")
        guard let c = askCode() else { return }
        // Another Mac: forget where the last one was.
        if c != before { for k in ["tailscaleManual", "tailscaleHost", "tailscaleName", "tailscalePort"] { defaults.removeObject(forKey: k) } }
        net.async { self.code = c; DispatchQueue.main.async { self.reconnectNow() } }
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
    //
    // All on `net`. Automatic: Apple's direct link when the host is nearby, Tailscale when it
    // isn't, and back to the direct link once it shows up again.

    private func connect() {
        browser?.cancel()
        browser = nil
        let gen = generation
        if let host {
            let far = Tailscale.isAddress(host) || host.lowercased().hasSuffix(".ts.net")
            if far { openTailscale(at: host, port: port, name: host) }
            else { open(.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!), name: host, link: .lan) }
            return
        }
        let mode = linkMode
        if mode == .tailscale { openTailscale(); return }
        // Seen nearby but it won't connect there: go the other way round once.
        if mode == .any, directFailures >= 2, canTailscale {
            directFailures = 0
            openTailscale()
            return
        }
        setTitle("Mac Duo — looking for your Mac…")
        browser = browse(direct: mode != .lan) { [weak self] r, awdl in
            guard let self else { return }
            // Still waiting for an answer over Tailscale: nearby is better.
            if let c = self.conn {
                guard self.connLink == .tailscale, !self.connected else { return }
                self.conn = nil
                c.cancel()
            }
            self.openResult(r, link: mode == .lan ? .lan : .direct, interface: awdl)
        }
        if mode == .any {
            net.asyncAfter(deadline: .now() + Self.nearbyWait) { [weak self] in
                guard let self, self.generation == gen, self.conn == nil else { return }
                self.openTailscale()
            }
        } else {
            // "Make sure Wi-Fi is on" is rarely the reason: usually the host app isn't running there.
            net.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.generation == gen, self.conn == nil else { return }
                self.showDisconnected("Can't find your other Mac", "Is it on, logged in, and running Mac Duo Host? This Mac connects by itself as soon as it is.")
            }
        }
    }

    /// Calls `found` (repeatedly) while the host is visible: with its AWDL interface, or just on the network.
    private func browse(direct: Bool, _ found: @escaping (NWBrowser.Result, NWInterface?) -> Void) -> NWBrowser {
        let bp = NWParameters.tcp
        bp.includePeerToPeer = direct
        let b = NWBrowser(for: .bonjour(type: Beam.serviceType, domain: nil), using: bp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard direct else { if let r = results.first { found(r, nil) }; return }
            guard let self, Date() >= self.awayUntil else { return }
            var near = results.compactMap { r in r.interfaces.first { $0.name.hasPrefix("awdl") }.map { (r, $0) } }
            // Other people run this too. Ours first; leave out the ones that refused our code,
            // unless there is nothing else to try (then the person gets to see that).
            let ours = self.defaults.string(forKey: "tailscaleName")
            let others = near.filter { !self.rejected.contains(Self.name(of: $0.0)) }
            if !others.isEmpty || (self.linkMode == .any && self.canTailscale) { near = others }
            if let (r, awdl) = near.first(where: { Self.name(of: $0.0) == ours }) ?? near.first { found(r, awdl) }
        }
        b.stateUpdateHandler = { [weak self, weak b] st in
            guard case .failed(let e) = st else { return }
            BeamLog.info("browse failed: \(e)")
            guard let self, let b, self.browser === b else { return }
            b.cancel()
            self.browser = nil
            if self.conn == nil { self.retry() } // it never recovers by itself
        }
        b.start(queue: net)
        return b
    }

    /// Typed in by the person, or else what the host told us last time.
    private var tailscaleHost: String? {
        let typed = defaults.string(forKey: "tailscaleManual"), told = defaults.string(forKey: "tailscaleHost")
        return otherAddress ? told ?? typed : typed ?? told
    }
    private var canTailscale: Bool { tailscaleHost != nil && !Tailscale.localAddresses().isEmpty }

    private static func name(of r: NWBrowser.Result) -> String {
        if case let .service(n, _, _, _) = r.endpoint { return n }
        return "Mac"
    }

    private func openTailscale() {
        let gen = generation
        let nearby = linkMode == .any ? "It isn't nearby. " : ""
        let problem: String? = tailscaleHost == nil
            ? "\(nearby)To reach it from anywhere, choose Mac Duo → Connection → Tailscale Address… Next to it, this Mac connects by itself."
            : Tailscale.localAddresses().isEmpty ? "\(nearby)Turn on Tailscale on this Mac to reach it from anywhere." : nil
        guard let address = tailscaleHost, problem == nil else {
            showDisconnected("Can't find your other Mac", problem ?? "")
            net.asyncAfter(deadline: .now() + 3) { [weak self] in // Tailscale may be switched on any moment
                guard let self, self.generation == gen, self.conn == nil else { return }
                self.openTailscale()
            }
            return
        }
        let saved = UInt16(clamping: defaults.integer(forKey: "tailscalePort"))
        let name = defaults.string(forKey: "tailscaleName") ?? address
        showDisconnected("Connecting to \(name)…", "Over Tailscale")
        openTailscale(at: address, port: saved > 0 ? saved : port, name: name)
    }

    private func openTailscale(at address: String, port: UInt16, name: String) {
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async {
            let ip = Tailscale.resolve(address)
            self.net.async {
                guard self.generation == gen, self.conn == nil else { return } // found nearby meanwhile, or asked for something else
                guard let ip else {
                    self.showDisconnected("Can't find \(address) on Tailscale", "Check Mac Duo → Connection → Tailscale Address…")
                    self.failedLink(.tailscale)
                    self.retry(after: 4)
                    return
                }
                self.open(.hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!), name: name, link: .tailscale)
            }
        }
    }

    private func learn(_ a: HostAddress) {
        guard let first = a.tailscale.first else { return } // off right now; keep what we know
        // Without Tailscale's own kind of IPv6 address it may be another VPN's. Better than nothing only.
        if !a.tailscale.contains(where: { $0.contains(":") }), defaults.string(forKey: "tailscaleHost") != nil { return }
        if defaults.string(forKey: "tailscaleHost") != first { BeamLog.info("beam-link: \(a.name) is also at \(first) on Tailscale") }
        defaults.set(first, forKey: "tailscaleHost")
        defaults.set(a.name, forKey: "tailscaleName")
        defaults.set(Int(a.port), forKey: "tailscalePort")
    }

    // MARK: Back to the direct link

    /// On Tailscale: look for the host nearby now and then, and soon after the network changed.
    /// Not all the time, because looking makes Wi-Fi stutter.
    private func lookNearby(in seconds: Double) {
        nearbyTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: net)
        t.schedule(deadline: .now() + seconds)
        t.setEventHandler { [weak self] in
            guard let self, self.connected, self.connLink == .tailscale, self.linkMode == .any, self.host == nil else { return }
            self.nearbyWaitNext = min(300, max(30, self.nearbyWaitNext * 2))
            self.lookNearby(in: self.nearbyWaitNext)
            guard self.files?.busy != true, self.upgrade == nil else { return } // don't break off a transfer
            self.browser?.cancel()
            let b = self.browse(direct: true) { [weak self] r, awdl in
                guard let self, self.connected, self.connLink == .tailscale, self.upgrade == nil else { return }
                self.openResult(r, link: .direct, interface: awdl)
            }
            self.browser = b
            self.net.asyncAfter(deadline: .now() + 6) { [weak self] in
                b.cancel()
                if let self, self.browser === b { self.browser = nil }
            }
        }
        t.resume()
        nearbyTimer = t
    }

    private func watchNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let network = "\(path.status) \(path.availableInterfaces.map(\.name)) \(path.gateways)"
            defer { self.lastNetwork = network }
            guard !self.lastNetwork.isEmpty, network != self.lastNetwork, self.connected, self.connLink == .tailscale else { return }
            self.nearbyWaitNext = 15
            self.lookNearby(in: 4)
        }
        pathMonitor.start(queue: net)
    }

    private func openResult(_ r: NWBrowser.Result, link: Beam.Link, interface: NWInterface?) {
        browser?.cancel()
        browser = nil
        open(r.endpoint, name: Self.name(of: r), link: link, interface: interface)
    }

    private func open(_ endpoint: NWEndpoint, name: String, link: Beam.Link, interface: NWInterface? = nil) {
        let via = link == .direct ? "Direct link" : link == .tailscale ? "Tailscale" : "Wi-Fi"
        let upgrading = connected && conn != nil // keep the picture we have until this one is ready
        if !upgrading { setTitle("Mac Duo — connecting to \(name) via \(via)…") }
        let c = FramedConnection(NWConnection(to: endpoint, using: Beam.parameters(code: code, link: link, interface: interface)), queue: net)
        if upgrading { upgrade = c; upgradeAnswers = 0 } else { conn = c; connLink = link; files?.reset() }
        let ft = FileTransfer(queue: net)
        ft.far = link.far
        ft.send = { [weak c] t, d in c?.send(t, d) }
        ft.onLog = { BeamLog.info($0) }
        ft.onStatus = { [weak self] st in
            DispatchQueue.main.async { self?.view.showTransfer(st) }
        }
        if !upgrading { files = ft }
        let ping = { [weak c] in
            var w = ByteWriter(); w.u64(DispatchTime.now().uptimeNanoseconds)
            c?.send(.ping, w.data)
        }
        let isTLS = { (e: NWError) in "\(e)".contains("-98") || "\(e)".lowercased().contains("tls") || "\(e)".lowercased().contains("handshake") }
        c.onState = { [weak self, weak c] st in
            guard let self, let c else { return }
            if self.upgrade === c {
                switch st {
                case .ready: ping() // it takes over once it has answered a few, see .pong
                case .waiting(let e), .failed(let e):
                    if isTLS(e) { self.rejected.insert(name) }
                    self.upgrade = nil
                    c.cancel()
                case .cancelled: self.upgrade = nil
                default: break
                }
                return
            }
            guard self.conn === c else { return }
            switch st {
            case .ready:
                self.connected = true
                self.connectedAt = Date()
                self.lastHeard = Date()
                self.rtt = (0, .infinity, 0, 0)
                self.view.resetPacing() // another link, another delay
                BeamLog.info("beam-link: connected to \(name) via \(via)\(upgrading ? " (was on Tailscale)" : "")")
                if link == .tailscale {
                    self.browser?.cancel()
                    self.browser = nil
                    self.lookNearby(in: self.nearbyWaitNext)
                }
                self.baseTitle = "Mac Duo — \(name) · \(via)"
                self.setTitle(self.baseTitle)
                self.startPings(c)
                self.updateLinkStatus(c, name: name, link: link)
                self.hostName = name
                DispatchQueue.main.async {
                    if !upgrading {
                        self.clipboard.start()
                        self.wantFullScreen = self.screenMode != "mirror" && !self.keepWindowed
                        self.view.showMessage("Connected to \(name)", "Waiting for its screen…")
                    }
                    self.sendDisplayRequest()
                    // Older hosts ignore the request and just need a keyframe.
                    self.net.async { c.send(.keyframeRequest, Data()) }
                }
            case .waiting(let e), .failed(let e):
                let was = self.connected
                self.connected = false
                let tls = isTLS(e)
                self.setTitle(tls ? "Mac Duo — wrong pairing code" : "Mac Duo — can't reach \(name), trying again…")
                self.showDisconnected(tls ? "Wrong pairing code" : "Can't reach \(name)",
                                      tls ? "Use Change Pairing Code…" : link == .tailscale ? Self.farHint : "Trying again…")
                if tls, link == .direct { self.rejected.insert(name) }
                if was { self.lostLink() } else { self.failedLink(link) }
                self.retry()
            case .cancelled:
                // We only get here for our *current* connection, so the host (or the link)
                // closed it, not us — reconnect.
                if self.connected { self.lostLink() } else { self.failedLink(link) }
                self.connected = false
                self.showDisconnected("Connection lost", "Reconnecting…")
                self.retry()
            default: break
            }
        }
        c.onMessage = { [weak self, weak c] type, data in
            guard let self, let c else { return }
            if self.upgrade === c, type == .pong {
                self.upgradeAnswers += 1
                if self.upgradeAnswers < 3 { ping(); return }
                self.upgrade = nil
                guard self.files?.busy != true else { c.cancel(); return } // don't break off a transfer
                let old = self.conn
                self.conn = c
                self.connLink = link
                self.files?.reset()
                self.files = ft
                // The host ends the old one itself once this one has its picture; make sure later.
                self.net.asyncAfter(deadline: .now() + 2) { old?.cancel() }
                c.onState?(.ready)
                return
            }
            guard self.conn === c else { return }
            self.lastHeard = Date()
            switch type {
            case .format:
                // nil size = same format as before (every keyframe, or a reconnect): still a live picture.
                let size = self.view.applyFormat(data)
                DispatchQueue.main.async {
                    self.view.showMessage(nil)
                    if let size { self.videoSizeChanged(size) }
                }
            case .frame:
                if data.count > 5 {
                    var ack = ByteWriter(); ack.bytes(data.subdata(in: data.startIndex + 1 ..< data.startIndex + 5))
                    c.send(.frameAck, ack.data)
                }
                self.view.receive(data)
            case .hostNotice:
                let parts = String(decoding: data, as: UTF8.self).split(separator: "\n", maxSplits: 1).map(String.init)
                guard let title = parts.first else { break }
                BeamLog.info("beam-notice: \(parts.joined(separator: " — "))")
                DispatchQueue.main.async { self.view.showMessage(title, parts.count > 1 ? parts[1] : "") }
            case .hostAddress:
                if let a = HostAddress(data) { self.learn(a) }
            case .clipboard:
                self.clipboard.apply(data)
            case .fileOffer, .fileChunk, .fileAck, .fileDone, .fileCancel:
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
        // Tailscale may first have to find a way through both routers.
        net.asyncAfter(deadline: .now() + (link == .tailscale ? 12 : 5)) { [weak self, weak c] in
            guard let self, let c else { return }
            if self.upgrade === c { self.upgrade = nil; c.cancel(); return }
            guard self.conn === c, !self.connected else { return }
            self.setTitle("Mac Duo — \(name) not answering, retrying…")
            if link == .tailscale { self.showDisconnected("Can't reach \(name)", Self.farHint) }
            self.failedLink(link)
            self.retry()
        }
    }

    /// An attempt that never got through.
    private func failedLink(_ link: Beam.Link) {
        if link == .direct { directFailures += 1 }
        if link == .tailscale { rejected.removeAll(); otherAddress.toggle() } // look at everything afresh
    }

    /// `conn` was up and is gone. A direct link that died within seconds (edge of the range) counts
    /// as a failure, and Tailscale then waits longer before it lets the next one take over.
    private func lostLink() {
        guard connLink == .direct else { return }
        if lastHeard.timeIntervalSince(connectedAt) < 30 {
            directFailures += 1
            nearbyWaitNext = min(300, max(30, nearbyWaitNext * 2))
        } else {
            directFailures = 0
            nearbyWaitNext = 15
        }
    }

    private static let farHint = "Is it on, with Tailscale and Mac Duo Host running? Trying again…"

    /// Round-trip time to the host, once a second, shown in the menu.
    private func startPings(_ c: FramedConnection) {
        pingTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: net)
        t.schedule(deadline: .now() + 0.5, repeating: 1)
        t.setEventHandler { [weak self, weak c] in
            guard let self, let c, self.conn === c, self.connected else { return } // replaced by the next connection's
            // The host answers every ping. Silence = out of range, asleep or offline; TCP would
            // take minutes to notice, and until then nothing would try the other link.
            if Date().timeIntervalSince(self.lastHeard) > (self.connLink.far ? 20 : 6) {
                BeamLog.info("beam-link: no answer from \(self.hostName), reconnecting")
                self.lostLink()
                self.showDisconnected("Connection lost", "Reconnecting…")
                self.retry(after: 0)
                return
            }
            var w = ByteWriter(); w.u64(DispatchTime.now().uptimeNanoseconds)
            c.send(.ping, w.data)
        }
        t.resume()
        pingTimer = t
    }

    private func retry(after seconds: Double = 2) {
        generation += 1
        let gen = generation
        connected = false
        pingTimer?.cancel()
        nearbyTimer?.cancel()
        for c in [conn, upgrade] { c?.cancel() }
        conn = nil
        upgrade = nil
        browser?.cancel()
        browser = nil
        net.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.connect()
        }
    }

    private func videoSizeChanged(_ size: CGSize) {
        view.videoSize = size
        lastVideoSize = size
        window.contentAspectRatio = size
        fitWindow()
    }

    private func fitWindow() {
        guard let size = lastVideoSize, !changingFullScreen else { return } // done again once it ends
        if window.styleMask.contains(.fullScreen) { wantFullScreen = false; return }
        // Fill this screen, like a real display (black bars if the picture has another shape).
        if wantFullScreen {
            wantFullScreen = false
            window.toggleFullScreen(nil)
            return
        }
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

    func windowWillEnterFullScreen(_ n: Notification) { changingFullScreen = true }
    func windowWillExitFullScreen(_ n: Notification) { changingFullScreen = true }
    func windowDidEnterFullScreen(_ n: Notification) { changingFullScreen = false; keepWindowed = false; fitWindow() }
    func windowDidExitFullScreen(_ n: Notification) { changingFullScreen = false; keepWindowed = true; fitWindow() }
    func windowDidFailToEnterFullScreen(_ w: NSWindow) { changingFullScreen = false; fitWindow() }
    func windowDidFailToExitFullScreen(_ w: NSWindow) { changingFullScreen = false }

    // MARK: Keyboard — a local monitor sees ⌘-shortcuts and key-ups before AppKit eats them.

    private static let modifierFlag: [UInt16: NSEvent.ModifierFlags] = [
        54: .command, 55: .command, 56: .shift, 60: .shift, 58: .option, 61: .option,
        59: .control, 62: .control, 57: .capsLock, 63: .function,
    ]

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
            guard let self, e.window === self.window, self.window.isKeyWindow else { return e }
            // ⌃⌘F stays on this Mac: the way out of (and into) full screen, connected or not.
            if e.keyCode == 3, e.modifierFlags.contains([.control, .command]) {
                if e.type == .keyDown, !e.isARepeat { self.window.toggleFullScreen(nil) }
                return nil
            }
            guard self.connected else { return e }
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
