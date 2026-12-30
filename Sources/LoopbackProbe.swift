import Foundation
import Network

/// Diagnostic only. Following StikDebug 3.4.0, send a disposable challenge
/// through the VPN to a temporary TCP listener on this device. Never send a
/// pairing record, device identity or application data on this connection.
final class LoopbackProbe: @unchecked Sendable {
    enum Outcome: String {
        case verified, unavailable, inconclusive

        var guidance: String {
            switch self {
            case .verified:
                return NSLocalizedString("connection.recovery.serviceUnavailable", bundle: .main,
                    value: "The VPN loopback works, but the Remote Pairing service is unreachable. Unlock the device and retry. If this continues, restart the device and reconnect the local VPN.",
                    comment: "Only the loopback test succeeded")
            case .unavailable:
                return NSLocalizedString("connection.recovery.loopbackUnavailable", bundle: .main,
                    value: "The local VPN loopback check failed. Check Wi-Fi, reconnect the local VPN and try again.",
                    comment: "No response from local loopback")
            case .inconclusive:
                return ConnectionRecovery.networkGuidance
            }
        }
    }

    private let queue = DispatchQueue(label: "com.stik.StikJIT.loopback-probe")
    private let completed = DispatchSemaphore(value: 0)
    private let challenge = Data(UUID().uuidString.utf8)
    // Only the serial queue touches mutable state, including during cleanup.
    private var result: Outcome?
    private var outgoing: NWConnection?
    private var incoming: NWConnection?

    private init() {}

    static func check(address: String, cancellationCheck: () throws -> Void) throws -> Outcome {
        try cancellationCheck()
        guard !Thread.isMainThread else { return .inconclusive }
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.wifi, .wiredEthernet, .cellular]
        guard let listener = try? NWListener(using: parameters) else { return .inconclusive }
        return try LoopbackProbe().run(listener, address: address, cancellationCheck: cancellationCheck)
    }

    private func run(_ listener: NWListener, address: String,
                     cancellationCheck: () throws -> Void) throws -> Outcome {
        let deadline = DispatchTime.now() + 1
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.result == nil, self.incoming == nil else { connection.cancel(); return }
            self.incoming = connection
            connection.start(queue: self.queue)
            let size = self.challenge.count
            connection.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self] data, _, _, _ in
                guard let self else { return }
                self.finish(data == self.challenge ? .verified : .unavailable)
            }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, self.result == nil else { return }
            switch state {
            case .ready:
                guard let port = listener?.port else { self.finish(.inconclusive); return }
                if self.outgoing == nil { self.connect(address: address, port: port) }
            case .failed: self.finish(.inconclusive)
            default: break
            }
        }
        listener.start(queue: queue)
        defer {
            queue.sync {
                result = result ?? .inconclusive
                listener.newConnectionHandler = nil
                listener.stateUpdateHandler = nil
                listener.cancel()
                outgoing?.stateUpdateHandler = nil
                outgoing?.cancel()
                incoming?.cancel()
            }
        }
        // Keep the original cancellation token on its caller's worker thread.
        while completed.wait(timeout: min(deadline, .now() + 0.05)) == .timedOut {
            try cancellationCheck()
            if DispatchTime.now() >= deadline {
                return queue.sync { outgoing == nil ? .inconclusive : .unavailable }
            }
        }
        try cancellationCheck()
        return queue.sync { result ?? .inconclusive }
    }

    private func connect(address: String, port: NWEndpoint.Port) {
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.wifi, .wiredEthernet, .cellular]
        let connection = NWConnection(host: NWEndpoint.Host(address), port: port, using: parameters)
        outgoing = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.result == nil else { return }
            switch state {
            case .ready:
                self.outgoing?.send(content: self.challenge, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.finish(.unavailable) }
                })
            case .failed: self.finish(.unavailable)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func finish(_ outcome: Outcome) {
        guard result == nil else { return }
        result = outcome
        completed.signal()
    }
}
