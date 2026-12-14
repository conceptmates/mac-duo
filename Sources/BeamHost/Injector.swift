import Foundation
import CoreGraphics
import BeamCore

/// Replays keyboard/mouse events from the viewer as real HID events (needs Accessibility).
final class Injector {
    private let src = CGEventSource(stateID: .hidSystemState)
    private var pressed = Set<UInt8>()
    private var flags = CGEventFlags()
    private var scrollRemainder = (x: 0.0, y: 0.0)
    var displayID: CGDirectDisplayID = CGMainDisplayID()

    private func point(_ x: Float, _ y: Float) -> CGPoint {
        let b = CGDisplayBounds(displayID)
        let cx = min(max(CGFloat(x), 0), 1), cy = min(max(CGFloat(y), 0), 1)
        return CGPoint(x: b.minX + cx * (b.width - 1), y: b.minY + cy * (b.height - 1))
    }

    private func types(_ button: UInt8) -> (down: CGEventType, up: CGEventType, drag: CGEventType, cg: CGMouseButton) {
        switch button {
        case 0: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged, .left)
        case 1: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged, .right)
        default: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged, CGMouseButton(rawValue: UInt32(button)) ?? .center)
        }
    }

    private func post(_ e: CGEvent?) {
        guard let e else { return }
        e.post(tap: .cghidEventTap)
    }

    /// Release anything still held (viewer disconnected mid-drag or mid-shortcut).
    func releaseAll() {
        for b in pressed {
            let t = types(b)
            post(CGEvent(mouseEventSource: src, mouseType: t.up, mouseCursorPosition: CGEvent(source: nil)?.location ?? .zero, mouseButton: t.cg))
        }
        pressed.removeAll()
        for code: CGKeyCode in [55, 54, 56, 60, 58, 61, 59, 62, 63] where flags.rawValue != 0 {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
            e?.flags = []
            post(e)
        }
        flags = []
    }

    func handle(_ data: Data) {
        var r = ByteReader(data)
        guard let raw = try? r.u8(), let kind = InputKind(rawValue: raw) else { return }
        do {
            switch kind {
            case .move:
                let p = point(try r.f32(), try r.f32())
                let held = pressed.sorted().first
                let type: CGEventType = held.map { types($0).drag } ?? .mouseMoved
                let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p,
                                mouseButton: held.map { types($0).cg } ?? .left)
                e?.flags = flags
                post(e)

            case .down, .up:
                let button = try r.u8()
                let p = point(try r.f32(), try r.f32())
                let clicks = Int64(try r.u8())
                let t = types(button)
                if kind == .down { pressed.insert(button) } else { pressed.remove(button) }
                let e = CGEvent(mouseEventSource: src, mouseType: kind == .down ? t.down : t.up,
                                mouseCursorPosition: p, mouseButton: t.cg)
                e?.setIntegerValueField(.mouseEventClickState, value: max(clicks, 1))
                if button > 1 { e?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button)) }
                e?.flags = flags
                post(e)

            case .scroll:
                let dx = Double(try r.f32()), dy = Double(try r.f32())
                let precise = try r.u8() == 1
                // CGEvent wants integers; carry the fraction so slow trackpad scrolls still move.
                scrollRemainder.x += dx; scrollRemainder.y += dy
                let ix = Int32(scrollRemainder.x.rounded(.towardZero)), iy = Int32(scrollRemainder.y.rounded(.towardZero))
                scrollRemainder.x -= Double(ix); scrollRemainder.y -= Double(iy)
                guard ix != 0 || iy != 0 else { return }
                let e = CGEvent(scrollWheelEvent2Source: src, units: precise ? .pixel : .line,
                                wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0)
                e?.flags = flags
                post(e)

            case .key:
                let code = CGKeyCode(try r.u16())
                let down = try r.u8() == 1
                let isRepeat = try r.u8() == 1
                let f = CGEventFlags(rawValue: try r.u64())
                let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
                e?.flags = f
                if isRepeat { e?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
                flags = f
                post(e)
            }
        } catch {
            log("input: malformed event")
        }
    }
}
