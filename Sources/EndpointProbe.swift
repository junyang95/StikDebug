import Foundation
import Network

enum EndpointProbe {
    private static let queue = DispatchQueue(label: "com.stik.StikJIT.endpoint-probe")

    static func failureReason(address: String, port: UInt16, timeout: TimeInterval,
                              cancellationCheck: () throws -> Void = {},
                              report: (String) -> Void = { _ in },
                              resolvePort: (String, UInt16) -> UInt16 = RemotePairingPortResolver.resolve,
                              connect: (String, UInt16, TimeInterval) -> String? = probe,
                              loopback: @escaping (String, () throws -> Void) throws -> LoopbackProbe.Outcome = LoopbackProbe.check) throws -> String? {
        let local = address == ConnectionRecovery.loopbackAddress
        var selected = resolvePort(address, port)
        if local { try cancellationCheck() }
        report("[TCP port=\(selected)]")
        guard let reason = connect(address, selected, timeout) else { return nil }
        guard local else { return reason }
        // A VPN may still be coming up, or the device may have re-advertised
        // its service on a different port. Don't fail on a stale cached port.
        try cancellationCheck()
        RemotePairingPortResolver.invalidate()
        report("[TCP port=\(selected)] → 600 ms")
        try ConnectionRecovery.wait(0.6, cancellationCheck: cancellationCheck)
        try cancellationCheck()
        selected = resolvePort(address, port)
        try cancellationCheck()
        report("[TCP port=\(selected) #2]")
        guard let failure = connect(address, selected, min(1, timeout)) else { return nil }
        // A working loopback narrows the failure to the service. It cannot
        // establish readiness or replace the authenticated device connection.
        try cancellationCheck()
        let outcome = try loopback(address, cancellationCheck)
        try cancellationCheck()
        let diagnostic = "[VPN loopback=\(outcome.rawValue)]"
        report(diagnostic)
        return "[TCP port=\(selected)] \(diagnostic) \(outcome.guidance) \(failure)"
    }

    static func probe(address: String, port: UInt16, timeout: TimeInterval) -> String? {
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let endpointPort = NWEndpoint.Port(rawValue: port) else {
            return "The configured device endpoint is invalid."
        }

        let state = ProbeState()
        let semaphore = DispatchSemaphore(value: 0)
        let connection = NWConnection(host: NWEndpoint.Host(address), port: endpointPort, using: .tcp)
        connection.stateUpdateHandler = { connectionState in
            switch connectionState {
            case .ready:
                if state.finish(reason: nil) { semaphore.signal() }
            case .failed(let error):
                if state.finish(reason: error.localizedDescription) { semaphore.signal() }
            default:
                break
            }
        }
        connection.start(queue: queue)

        if semaphore.wait(timeout: .now() + max(timeout, 0.1)) == .timedOut {
            _ = state.finish(reason: "Timed out connecting to \(address):\(port).")
        }
        connection.stateUpdateHandler = nil
        connection.cancel()
        return state.reason
    }
}

private final class ProbeState: @unchecked Sendable {
    private let lock = NSLock()
    private var isFinished = false
    private var storedReason: String?

    var reason: String? {
        lock.lock()
        defer { lock.unlock() }
        return storedReason
    }

    func finish(reason: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished else { return false }
        isFinished = true
        storedReason = reason
        return true
    }
}
