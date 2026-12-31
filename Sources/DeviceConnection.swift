import Foundation

extension StikJIT {
    /// Drop only cached Bonjour endpoints when the VPN or network changes.
    public static func invalidateConnectionCache() {
        RemotePairingPortResolver.invalidate()
    }

    /// Checks the local endpoint and the signed binding against the actual
    /// paired connection target. No website authorization request is made.
    /// This operation blocks and must run off the main thread.
    public static func checkDeviceConnection(pairingFile: URL, configuration: Configuration = .default,
                                             cancellationCheck: () throws -> Void = {}) throws {
        try checkDeviceConnection(pairingFile: pairingFile, configuration: configuration,
                                  report: { _ in }, cancellationCheck: cancellationCheck)
    }

    /// Reports reachability, tunnel negotiation and binding checkpoints on the
    /// calling worker. A progress message alone never grants device access.
    public static func checkDeviceConnection(pairingFile: URL, configuration: Configuration = .default,
                                             report: @escaping (String) -> Void,
                                             cancellationCheck: () throws -> Void = {}) throws {
        try cancellationCheck()
        if let reason = try EndpointProbe.failureReason(address: configuration.deviceAddress,
                                                        port: configuration.rsdPort,
                                                        timeout: configuration.connectionTimeout,
                                                        cancellationCheck: cancellationCheck, report: report) {
            try cancellationCheck()
            throw StikJITError.deviceNotReady(reason)
        }
        try cancellationCheck()
        try DeviceTools.withTunnel(pairingFile, configuration, cancellationCheck: cancellationCheck, report: report) { _ in
            try cancellationCheck()
        }
    }
}
