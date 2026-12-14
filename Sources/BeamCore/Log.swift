import os

/// Unified-log output that stays readable on macOS 27 (NSLog text is redacted there).
/// Read with: /usr/bin/log show --last 5m --predicate 'subsystem == "dev.beam"'
public enum BeamLog {
    private static let logger = Logger(subsystem: "dev.beam", category: "app")
    public static func info(_ s: String) { logger.log("\(s, privacy: .public)") }
}
