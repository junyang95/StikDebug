import Foundation
@_implementationOnly import idevice

/// Owns one actual paired connection. Authorization is scoped to this connection;
/// a previous successful check never authorizes a newly opened tunnel.
struct DeviceTunnel {
    var adapter: OpaquePointer?
    var handshake: OpaquePointer?
    func free() {
        if let handshake { rsd_handshake_free(handshake) }
        if let adapter { adapter_free(adapter) }
    }
}

struct DeviceTunnelFactory {
    let pairingFilePath: String
    let configuration: StikJIT.Configuration
    // Internal injection keeps host tests on the real connection/gate path.
    // The production entry points always use the fixed-key bundle loader.
    var credential: () throws -> OfflineDeviceCredential = {
        try OfflineDeviceBinding.credential(expectedProduct: "jit-launcher")
    }
    var resolvePort: (String, UInt16) -> UInt16 = RemotePairingPortResolver.resolve
    var retrySleep: (TimeInterval, () throws -> Void) throws -> Void = ConnectionRecovery.wait
    var serviceReachable: (String, UInt16) -> Bool = {
        EndpointProbe.probe(address: $0, port: $1, timeout: 1) == nil
    }
    var report: (String) -> Void = { _ in }

    func validatePairingFile() throws {
        let pairing = try openPairingFile()
        rp_pairing_file_free(pairing)
    }

    func makeTunnel(cancellationCheck callerCheck: () throws -> Void = {}) throws -> DeviceTunnel {
        func cancellationCheck() throws {
            try ConnectionRecovery.currentCheck?()
            try callerCheck()
        }
        try cancellationCheck()
        let tunnel = try openPairedTunnel(cancellationCheck: cancellationCheck)
        var authorized = false
        defer { if !authorized { tunnel.free() } }
        try cancellationCheck()
        do {
            let credential = try credential()
            try cancellationCheck()
            let actualUDID = try DeviceIdentityReader.udid(over: tunnel)
            try cancellationCheck()
            try credential.validate(actualUDID: actualUDID)
        } catch let error as OfflineDeviceBindingError {
            throw StikJITError.offlineDeviceBinding(.init(error))
        }
        try cancellationCheck()
        authorized = true
        report("[RPPairing] " + NSLocalizedString("connection.recovery.verified", bundle: .main,
                value: "Paired connection and device identity verified.", comment: "Verified tunnel"))
        return tunnel
    }

    /// Internal recovery capability only. Callers may clear location or resume
    /// a suspended process; they must not expose the tunnel to ordinary actions.
    func makeRecoveryTunnel() throws -> DeviceTunnel { try openPairedTunnel() }

    private func openPairingFile() throws -> OpaquePointer {
        guard !pairingFilePath.isEmpty, FileManager.default.fileExists(atPath: pairingFilePath) else {
            throw StikJITError.pairingFile("file not found")
        }
        var handle: OpaquePointer?
        var succeeded = false
        defer { if !succeeded, let handle { rp_pairing_file_free(handle) } }
        do {
            try IdeviceFFI.check("failed to read pairing file") {
                pairingFilePath.withCString { rp_pairing_file_read($0, &handle) }
            }
        } catch StikJITError.device(let code, let subCode, let detail) {
            // A Lockdown plist is not a Remote Pairing record. Never put its
            // parser output (potentially including record fields) in the log.
            let reason = detail.contains("Socket(Os") ? detail : ConnectionRecovery.Problem.rejected.guidance
            throw StikJITError.device(code: code, subCode: subCode, message: "[RPPairing file] \(reason)")
        }
        guard let handle else { throw StikJITError.pairingFile("unreadable file") }
        succeeded = true
        return handle
    }

    // Retry only the handshake. No service calls, authorization verdicts or
    // caller actions (mounts, launches, debugger commands) are replayed here.
    private func openPairedTunnel(cancellationCheck: () throws -> Void = {}) throws -> DeviceTunnel {
        let host = configuration.deviceAddress
        let local = host == ConnectionRecovery.loopbackAddress
        var retries = 0
        while true {
            let port = resolvePort(host, configuration.rsdPort)
            if local { try cancellationCheck() }
            let pairing = try openPairingFile()
            let stage = "[RPPairing port=\(port) #\(retries + 1)]"
            do {
                defer { rp_pairing_file_free(pairing) }
                return try createTunnel(pairing: pairing, port: port)
            } catch StikJITError.device(let code, let subCode, let detail) {
                try cancellationCheck()
                let problem = ConnectionRecovery.Problem(detail: detail)
                var delay = local ? problem.retryDelay(after: retries) : nil
                // A reachable endpoint with repeated device socket I/O failures
                // gets one final delayed reconnect, never a new retry budget.
                if local, problem == .deviceSocket, retries == 3, serviceReachable(host, port) {
                    delay = 3
                }
                try cancellationCheck()
                guard let delay else {
                    let message = [stage, problem.guidance, detail].filter { !$0.isEmpty }.joined(separator: " ")
                    throw StikJITError.device(code: code, subCode: subCode, message: message)
                }
                retries += 1
                report("\(stage) \(problem.rawValue) → \(Int(delay * 1000)) ms")
                RemotePairingPortResolver.invalidate()
                try retrySleep(delay, cancellationCheck)
                try cancellationCheck()
            }
        }
    }

    private func createTunnel(pairing: OpaquePointer, port: UInt16) throws -> DeviceTunnel {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard configuration.deviceAddress.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
            throw StikJITError.device(code: -1, subCode: 0, message: "Invalid device IPv4 address")
        }
        var tunnel = DeviceTunnel()
        var succeeded = false
        defer { if !succeeded { tunnel.free() } }
        try IdeviceFFI.check("failed to create RSD tunnel") {
            "StikJIT".withCString { hostname in
                withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        tunnel_create_rppairing(sa, socklen_t(MemoryLayout<sockaddr_in>.stride),
                                               hostname, pairing, nil, nil,
                                               &tunnel.adapter, &tunnel.handshake)
                    }
                }
            }
        }
        guard tunnel.adapter != nil, tunnel.handshake != nil else {
            throw StikJITError.device(code: -1, subCode: 0, message: "RSD tunnel was not returned")
        }
        succeeded = true
        return tunnel
    }
}

private extension OfflineDeviceBindingFailure {
    init(_ error: OfflineDeviceBindingError) {
        switch error {
        case .missingCredential: self = .missingCredential
        case .invalidCredential: self = .invalidCredential
        case .invalidSignature: self = .invalidSignature
        case .unsupportedCredential: self = .unsupportedCredential
        case .wrongProduct: self = .wrongProduct
        case .invalidDeviceIdentifier: self = .invalidDeviceIdentifier
        case .deviceMismatch: self = .deviceMismatch
        }
    }
}
