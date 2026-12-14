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

    func show() {
        if window == nil { build() }
        refresh()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 250),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Mac Duo Host needs permission"
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.delegate = self

        let intro = NSTextField(wrappingLabelWithString:
            "To share this Mac's screen and take keyboard and mouse input from your other Mac, turn Mac Duo Host on in both lists below.")

        let screenBtn = NSButton(title: "Allow Screen Recording…", target: self, action: #selector(askScreen))
        let inputBtn = NSButton(title: "Allow Keyboard & Mouse…", target: self, action: #selector(askInput))
        let relaunch = NSButton(title: "Relaunch Mac Duo Host", target: self, action: #selector(relaunchApp))
        let note = NSTextField(wrappingLabelWithString: "After switching Screen Recording on, macOS needs Mac Duo Host to relaunch.")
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
        if Self.allOK { done() }
    }

    private func done() {
        timer?.invalidate()
        timer = nil
        window?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        log("permissions: all granted")
    }

    func windowWillClose(_ n: Notification) {
        timer?.invalidate()
        timer = nil
        NSApp.setActivationPolicy(.accessory)
    }

    @objc private func askScreen() {
        // First time: system prompt. After that macOS stays silent, so go straight to Settings.
        if !UserDefaults.standard.bool(forKey: screenAskedKey) {
            UserDefaults.standard.set(true, forKey: screenAskedKey)
            if CGRequestScreenCaptureAccess() { refresh(); return }
        }
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    @objc private func askInput() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
    }

    @objc private func relaunchApp() {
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
