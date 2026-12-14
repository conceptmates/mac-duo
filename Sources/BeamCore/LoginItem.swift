import Foundation
import ServiceManagement

/// "Open at Login" via SMAppService (shows up in System Settings → General → Login Items).
public enum LoginItem {
    public static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    @discardableResult
    public static func set(_ on: Bool) -> Bool {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return true
        } catch {
            BeamLog.info("login item: \(on ? "register" : "unregister") failed: \(error.localizedDescription)")
            return false
        }
    }
}
