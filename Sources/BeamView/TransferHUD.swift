import AppKit
import UniformTypeIdentifiers
import BeamCore

/// Floating card at the bottom of the stream window that shows a file transfer:
/// file icon, name, a real progress bar, "1.2 GB of 4.1 GB · 38 MB/s · about 2 min left", and a cancel button.
final class TransferHUD: NSVisualEffectView {
    var onCancel: (() -> Void)?

    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let cancel = NSButton()
    private let badge = NSImageView()
    private var hideWork: DispatchWorkItem?
    private var shownName = ""

    static let size = NSSize(width: 400, height: 72)

    override init(frame: NSRect) {
        super.init(frame: NSRect(origin: frame.origin, size: Self.size))
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .vibrantDark)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        alphaValue = 0
        isHidden = true

        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.frame = NSRect(x: 14, y: 14, width: 44, height: 44)
        addSubview(icon)

        badge.frame = NSRect(x: 40, y: 10, width: 20, height: 20)
        badge.contentTintColor = .white
        addSubview(badge)

        let textX: CGFloat = 70, textW = Self.size.width - textX - 44
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .white
        title.lineBreakMode = .byTruncatingMiddle
        title.frame = NSRect(x: textX, y: 46, width: textW, height: 17)
        addSubview(title)

        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0; bar.maxValue = 1
        bar.controlSize = .small
        bar.frame = NSRect(x: textX, y: 30, width: textW, height: 12)
        addSubview(bar)

        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = NSColor.white.withAlphaComponent(0.7)
        detail.lineBreakMode = .byTruncatingTail
        detail.frame = NSRect(x: textX, y: 11, width: textW, height: 15)
        addSubview(detail)

        cancel.isBordered = false
        cancel.bezelStyle = .regularSquare
        cancel.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Cancel transfer")?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
        cancel.contentTintColor = NSColor.white.withAlphaComponent(0.6)
        cancel.toolTip = "Cancel transfer"
        cancel.target = self
        cancel.action = #selector(cancelTapped)
        cancel.frame = NSRect(x: Self.size.width - 36, y: (Self.size.height - 24) / 2, width: 24, height: 24)
        addSubview(cancel)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func cancelTapped() { onCancel?() }

    func update(_ s: TransferStatus) {
        hideWork?.cancel()
        if s.name != shownName {
            shownName = s.name
            icon.image = Self.icon(for: s)
        }
        title.stringValue = s.title
        detail.stringValue = s.detail
        title.toolTip = s.name

        switch s.state {
        case .preparing, .finishing:
            bar.isIndeterminate = true
            bar.startAnimation(nil)
        default:
            if bar.isIndeterminate { bar.stopAnimation(nil); bar.isIndeterminate = false }
            // Short ease so the bar glides between the ~10 updates a second.
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = s.isActive ? 0.12 : 0
                bar.animator().doubleValue = s.fraction
            }
        }
        cancel.isHidden = !s.isActive

        let symbol: String?
        let tint: NSColor
        switch s.state {
        case .done: symbol = "checkmark.circle.fill"; tint = .systemGreen
        case .failed: symbol = "exclamationmark.circle.fill"; tint = .systemOrange
        case .cancelled: symbol = "xmark.circle.fill"; tint = .systemGray
        default: symbol = s.incoming ? "arrow.down.circle.fill" : "arrow.up.circle.fill"; tint = .controlAccentColor
        }
        badge.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        badge.contentTintColor = tint

        show()
        if !s.isActive { hide(after: s.state == .done ? 4 : 3) }
    }

    private func show() {
        guard isHidden || alphaValue < 1 else { return }
        isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            animator().alphaValue = 1
        }
    }

    private func hide(after seconds: Double) {
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                self.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                if self?.alphaValue == 0 { self?.isHidden = true; self?.shownName = "" }
            })
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    private static func icon(for s: TransferStatus) -> NSImage {
        if s.isFolder { return NSWorkspace.shared.icon(for: .folder) }
        let ext = (s.name as NSString).pathExtension
        let type = ext.isEmpty ? UTType.data : (UTType(filenameExtension: ext) ?? .data)
        return NSWorkspace.shared.icon(for: type)
    }
}
