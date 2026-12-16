import AppKit
import ApplicationServices

/// On-screen checklist for the two permissions Beam Host needs. macOS only shows its own
/// prompt once per app, so this window stays up (and keeps checking) until both are on.
final class PermissionsWindow: NSObject, NSWindowDelegate {
    static var screenOK: Bool { CGPreflightScreenCaptureAccess() }
    static var inputOK: Bool { AXIsProcessTrusted() }
    static var allOK: Bool { screenOK && inputOK }

    private var window: NSWindow?
    private var timer: Timer?
    private let screenLabel = NSTextField(labelWithString: "")
    private let inputLabel = NSTextField(labelWithString: "")
    private let screenAskedKey = "askedScreen"

    func showIfNeeded() { if !Self.allOK { show() } }

    // MARK: Noticing the grant

    /// A running app can keep seeing "no" after Screen Recording is switched on. A fresh copy of
    /// ourselves gets the current answer, so ask one and relaunch when it says yes.
    static func checkScreenAndExitIfAsked() {
        if CommandLine.arguments.contains("--check-screen") { exit(CGPreflightScreenCaptureAccess() ? 0 : 1) }
    }

    private var checking = false
    private func checkInFreshProcess() {
        guard !checking, !Self.screenOK, let exe = Bundle.main.executableURL else { return }
        checking = true
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--check-screen"]
        p.standardOutput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] p in
            let granted = p.terminationReason == .exit && p.terminationStatus == 0
            DispatchQueue.main.async {
                if granted { Self.relaunchForGrant() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.checking = false }
            }
        }
        do { try p.run() } catch { checking = false }
    }

    /// At most twice until capture works, 2 minutes apart, so a confused macOS can't make us
    /// restart in a loop.
    static func relaunchForGrant() {
        let key = "relaunchedForGrant", now = Date().timeIntervalSince1970
        let tries = UserDefaults.standard.integer(forKey: triesKey)
        guard now - UserDefaults.standard.double(forKey: key) > 120, tries < 2 else { return }
        UserDefaults.standard.set(tries + 1, forKey: triesKey)
        UserDefaults.standard.set(now, forKey: key)
        log("permissions: Screen Recording was granted, relaunching")
        relaunch()
    }

    private static let triesKey = "relaunchTries"
    static func captureWorked() { UserDefaults.standard.removeObject(forKey: triesKey) }

    /// `asked`: the person chose it in the menu, so always bring it to the front.
    func show(asked: Bool = false) {
        if window == nil { build() }
        // Already up: don't move it or steal focus again.
        if window?.isVisible == true, !asked { return }
        refresh()
        if !Self.allOK { startWatching() }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Always on the screen with the menu bar, never on a viewer's virtual display.
        if let w = window, let vis = NSScreen.screens.first?.visibleFrame {
            w.setFrameOrigin(NSPoint(x: vis.midX - w.frame.width / 2, y: vis.midY - w.frame.height / 2))
        }
        window?.makeKeyAndOrderFront(nil)
    }

    /// Keeps going after the window is closed, until both permissions are on.
    private func startWatching() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 250),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Mac Duo Host needs permission"
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.collectionBehavior = [.moveToActiveSpace]
        w.delegate = self

        let intro = NSTextField(wrappingLabelWithString:
            "To share this Mac's screen and take keyboard and mouse input from your other Mac, turn Mac Duo Host on in both lists below.")

        let screenBtn = NSButton(title: "Allow Screen Recording…", target: self, action: #selector(askScreen))
        let inputBtn = NSButton(title: "Allow Keyboard & Mouse…", target: self, action: #selector(askInput))
        let relaunch = NSButton(title: "Relaunch Mac Duo Host", target: self, action: #selector(relaunchApp))
        let note = NSTextField(wrappingLabelWithString: "Mac Duo Host restarts by itself once Screen Recording is on.")
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let row1 = NSStackView(views: [screenLabel, NSView(), screenBtn])
        let row2 = NSStackView(views: [inputLabel, NSView(), inputBtn])
        let stack = NSStackView(views: [intro, row1, row2, note, relaunch])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for r in [row1, row2] { r.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true }
        intro.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        note.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        w.contentView = stack
        window = w
    }

    private func refresh() {
        screenLabel.stringValue = (Self.screenOK ? "✅" : "⚠️") + "  Screen Recording"
        inputLabel.stringValue = (Self.inputOK ? "✅" : "⚠️") + "  Accessibility (keyboard & mouse)"
        if Self.allOK { if timer != nil { done() } } else { checkInFreshProcess() }
    }

    private func done() {
        timer?.invalidate()
        timer = nil
        window?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        log("permissions: all granted")
    }

    func windowWillClose(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    @objc private func askScreen() {
        // Always ask: that is what puts the app in the Settings list. macOS shows its own prompt
        // only the first time, so after that go straight to Settings.
        if CGRequestScreenCaptureAccess() { refresh(); return }
        if !UserDefaults.standard.bool(forKey: screenAskedKey) {
            UserDefaults.standard.set(true, forKey: screenAskedKey)
            // macOS normally shows its prompt now. If it didn't, we are still in front: open Settings.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                if NSApp.isActive, !Self.screenOK { self?.open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") }
            }
            return
        }
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    @objc private func askInput() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
    }

    @objc private func relaunchApp() { Self.relaunch() }

    private static func relaunch() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? p.run()
        NSApp.terminate(nil)
    }

    private func open(_ s: String) {
        if let u = URL(string: s) { NSWorkspace.shared.open(u) }
    }
}
