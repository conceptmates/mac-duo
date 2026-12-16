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
    var capWidth: Int? // also for viewers' own displays (testing)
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
            case "--cap-width": capWidth = Int(it.next() ?? "")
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

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    var item: NSStatusItem!
    var server: Server!
    let permissions = PermissionsWindow()
    let statusLine = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    let transferLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let transferDetail = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let cancelTransferItem = NSMenuItem(title: "Cancel Transfer", action: #selector(cancelTransfer), keyEquivalent: "")
    let tailscaleItem = NSMenuItem(title: "", action: #selector(copyCode), keyEquivalent: "")
    var connectedDot = ""
    var transferHide: DispatchWorkItem?
    var transferActive = false

    func applicationDidFinishLaunching(_ n: Notification) {
        let cfg = Config(CommandLine.arguments)
        let code = loadCode()

        log("permissions: screen=\(PermissionsWindow.screenOK) accessibility=\(PermissionsWindow.inputOK)")
        permissions.showIfNeeded()

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Menu-bar logo: the app icon's MacBook (template image follows light/dark menu bar).
        let logo = NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: "Mac Duo")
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
        // For a Mac that was never nearby; the others learn it by themselves when they connect.
        tailscaleItem.target = self
        menu.addItem(tailscaleItem)
        menu.delegate = self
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
            if s.hasPrefix("●") || s.hasPrefix("Needs") || s.hasPrefix("Error"), !PermissionsWindow.allOK { self?.permissions.show() }
        }
        server.onTransfer = { [weak self] st in DispatchQueue.main.async { self?.showTransfer(st) } }
        do { try server.start() } catch {
            log("listener failed: \(error)")
            statusLine.title = "Error: \(error.localizedDescription)"
        }
        log("host up on port \(cfg.port), codec \(cfg.codec)")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let address = Tailscale.localAddresses().first
        tailscaleItem.title = address.map { "Copy Tailscale Address (\($0))" } ?? "Tailscale Is Off"
        tailscaleItem.representedObject = address
        tailscaleItem.action = address == nil ? nil : #selector(copyCode) // nil = greyed out
    }

    @objc func showPermissions() { permissions.show(asked: true) }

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

PermissionsWindow.checkScreenAndExitIfAsked()
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
