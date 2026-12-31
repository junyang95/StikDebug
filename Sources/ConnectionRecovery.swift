import Foundation

extension StikJIT {
    /// Applies the caller's cancellation token to nested synchronous device
    /// helpers, including those that do not take their own cancellation closure.
    /// Cleanup operations such as resuming a suspended process stay independent.
    public static func withConnectionCancellation<T>(_ check: @escaping @Sendable () throws -> Void,
                                                      operation: () throws -> T) rethrows -> T {
        try ConnectionRecovery.$currentCheck.withValue(check, operation: operation)
    }
}

/// Only tunnel_create_rppairing may use the retry schedule. A transport
/// interruption during a DDI mount permits a read-only check, never a replay.
enum ConnectionRecovery {
    static let loopbackAddress = "10.7.0.1"
    @TaskLocal static var currentCheck: (@Sendable () throws -> Void)?

    /// All transport work runs on blocking worker queues. Release the worker
    /// promptly if the user cancels or the active route changes during backoff.
    static func wait(_ delay: TimeInterval, cancellationCheck: () throws -> Void) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        while true {
            try cancellationCheck()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return }
            Thread.sleep(forTimeInterval: min(remaining, 0.1))
        }
    }

    enum Problem: String {
        case reset, refused, deviceSocket, interrupted, rejected, locked, developerMode, other

        init(detail: String) {
            let text = detail.lowercased()
            if (text.contains("missing field") && text.contains("public_key")) ||
                text.contains("invalidhostid") || text.contains("invalid host id") ||
                text.contains("pairverifyfailed") || text.contains("pair verify failed") {
                self = .rejected
            } else if text.contains("devicelocked") || text.contains("device locked") || text.contains("passwordprotected") {
                self = .locked
            } else if text.contains("developermodenotenabled") || text.contains("developer mode is not enabled") {
                self = .developerMode
            } else if text.contains("socket(os") && text.contains("code: 54,") && text.contains("connection reset by peer") {
                self = .reset
            } else if text.contains("connect: device socket io failed") {
                self = .deviceSocket
            } else if text.contains("connection refused") && (text.contains("code: 61,") || text.contains("os error 61")) {
                self = .refused
            } else if text.contains("connection reset by peer") || text.contains("socket(os") {
                self = .interrupted
            } else {
                self = .other
            }
        }

        /// Emit known socket numbers without copying a native error or device fields.
        var diagnostic: String {
            switch self {
            case .reset: return "reset (54)"
            case .refused: return "refused (61)"
            default: return rawValue
            }
        }

        /// StikDebug 3.4.0 (b4688c2). Only the device socket I/O error is
        /// eligible for longer waits. Explicit pairing and setup failures stop.
        func retryDelay(after retries: Int) -> TimeInterval? {
            switch (self, retries) {
            case (.reset, 0), (.refused, 0), (.interrupted, 0), (.deviceSocket, 0): return 0.6
            case (.deviceSocket, 1): return 1.5
            case (.deviceSocket, 2): return 3
            default: return nil
            }
        }

        var guidance: String {
            let fallback: String
            switch self {
            case .reset:
                fallback = "The device closed the pairing connection. Reconnect Wi-Fi and the local VPN. If this continues, generate and import a new Remote Pairing file."
            case .rejected:
                fallback = "Pairing was rejected. Generate and import a new Remote Pairing file for this device."
            case .locked:
                fallback = "Unlock the device and try again."
            case .developerMode:
                fallback = "Enable Developer Mode in Settings → Privacy & Security and follow the restart instructions."
            case .refused:
                fallback = "The device refused the pairing connection. Restart it, reconnect the local VPN and try again."
            case .deviceSocket, .interrupted:
                return ConnectionRecovery.networkGuidance
            case .other:
                return ""
            }
            return NSLocalizedString("connection.recovery." + rawValue, bundle: .main, value: fallback, comment: "Pairing connection failure")
        }
    }

    static var networkGuidance: String {
        NSLocalizedString("connection.recovery.network", bundle: .main,
                          value: "Check Wi-Fi, reconnect the local VPN and try again.", comment: "Local connection interrupted")
    }
}
