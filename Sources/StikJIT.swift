import Foundation

public enum StikJIT {

    /// A process currently running on the paired device. A process may exit or
    /// restart after discovery, so refresh the list before selecting a target.
    public struct RunningProcess: Sendable {
        public let pid: Int32
        public let name: String

        public init(pid: Int32, name: String) {
            self.pid = pid
            self.name = name
        }
    }

    public enum Script: Sendable {

        case universal

        case legacy

        case custom(URL)

        case customBase64(String)

        var name: String {
            switch self {
            case .universal: return "universal"
            case .legacy: return "legacy"
            case .custom(let url): return url.lastPathComponent
            case .customBase64: return "custom"
            }
        }
    }

    public struct DeviceSecurityState: Sendable {

        public let isTXMPresent: Bool?

        public init(isTXMPresent: Bool?) {
            self.isTXMPresent = isTXMPresent
        }
    }

    public enum PreparationStage: Sendable {

        case checkingReachability

        /// A connection checkpoint. Contains no pairing material or device identifiers.
        case connectionDiagnostic(String)

        case checkingDDI

        case installingDDI(fraction: Double, status: String)

        case mountingDDI(fraction: Double)

        case verifyingDDI

        case ready
    }

    public enum JITReadiness: Sendable {

        case unreachable(reason: String)

        case preparationFailed(reason: String)

        case ready(DeviceSecurityState)

        public var isReady: Bool {
            if case .ready = self { return true }
            return false
        }
    }

    public struct Configuration: Sendable {

        public var deviceAddress: String

        public var rsdPort: UInt16

        public var connectionTimeout: TimeInterval

        public init(deviceAddress: String = "10.7.0.1",
                    rsdPort: UInt16 = 49152,
                    connectionTimeout: TimeInterval = 5) {
            self.deviceAddress = deviceAddress
            self.rsdPort = rsdPort
            self.connectionTimeout = connectionTimeout
        }

        public static var `default`: Configuration { Configuration() }
    }

    @available(*, deprecated, message: "Use enableJIT with ddiPaths to prepare the device before enabling JIT.")
    public static func enableJIT(targetPID: Int32,
                                 pairingFile: URL,
                                 configuration: Configuration = .default,
                                 script: Script = .universal,
                                 forceScript: Bool = false,
                                 progress: @escaping (String) -> Void = { _ in }) throws {
        let txmPresence = ProcessInfo.processInfo.txmPresence
        let session = JITSession(pairingFilePath: pairingFile.path, configuration: configuration)
        try session.enableJIT(targetPID: targetPID,
                              script: script,
                              forceScript: forceScript,
                              txmPresence: txmPresence,
                              progress: progress)
    }

    public static func enableJIT(targetPID: Int32,
                                 pairingFile: URL,
                                 ddiPaths: DDIPaths,
                                 configuration: Configuration = .default,
                                 script: Script = .universal,
                                 forceScript: Bool = false,
                                 preparationProgress: @escaping (PreparationStage) -> Void = { _ in },
                                 progress: @escaping (String) -> Void = { _ in },
                                 cancellationCheck: @escaping () throws -> Void = {}) throws {
        let prepared = try prepareJIT(pairingFile: pairingFile, ddiPaths: ddiPaths, configuration: configuration,
                                      progress: preparationProgress, cancellationCheck: cancellationCheck)
        try prepared.enable(targetPID: targetPID, script: script, forceScript: forceScript,
                            progress: progress, cancellationCheck: cancellationCheck)
    }

    /// Prepare before suspending an app. Use the result immediately on the
    /// same operation and discard it if the connection or pairing file changes.
    public static func prepareJIT(pairingFile: URL,
                                  ddiPaths: DDIPaths,
                                  configuration: Configuration = .default,
                                  progress: @escaping (PreparationStage) -> Void = { _ in },
                                  cancellationCheck: @escaping () throws -> Void = {}) throws -> PreparedJIT {
        let readiness = prepareDevice(pairingFile: pairingFile,
                                      paths: ddiPaths,
                                      configuration: configuration,
                                      progress: progress,
                                      cancellationCheck: cancellationCheck)
        try cancellationCheck()
        switch readiness {
        case .ready(let state):
            return PreparedJIT(pairingFile: pairingFile, configuration: configuration, securityState: state)
        case .unreachable(let reason), .preparationFailed(let reason):
            throw StikJITError.deviceNotReady(reason)
        }
    }

    /// Carries the preparation result only. Each attach opens a fresh tunnel
    /// and independently verifies the signed binding and connected device.
    public struct PreparedJIT {
        fileprivate let pairingFile: URL
        fileprivate let configuration: Configuration
        fileprivate let securityState: DeviceSecurityState

        public func enable(targetPID: Int32, script: Script = .universal, forceScript: Bool = false,
                           progress: @escaping (String) -> Void = { _ in },
                           cancellationCheck: @escaping () throws -> Void = {}) throws {
            let session = JITSession(pairingFilePath: pairingFile.path, configuration: configuration)
            try session.enableJIT(targetPID: targetPID, script: script, forceScript: forceScript,
                                  txmPresence: TXMPresence(isPresent: securityState.isTXMPresent),
                                  progress: progress, cancellationCheck: cancellationCheck)
        }
    }

    public static var isTXMPresent: Bool? {
        ProcessInfo.processInfo.txmPresence.isPresent
    }

    /// Validates a Remote Pairing file with the same parser used for connections.
    /// This reads only the local file and does not contact the device.
    public static func validatePairingFile(at url: URL) throws {
        try JITSession(pairingFilePath: url.path, configuration: .default).validatePairingFile()
    }

    /// Lists processes using the paired device's developer service.
    /// Prepare the device first and call this blocking operation off the main thread.
    public static func runningProcesses(pairingFile: URL,
                                        configuration: Configuration = .default) throws -> [RunningProcess] {
        try JITSession(pairingFilePath: pairingFile.path, configuration: configuration).runningProcesses()
    }

    public static func prepareDevice(pairingFile: URL,
                                     paths: DDIPaths,
                                     configuration: Configuration = .default,
                                     progress: @escaping (PreparationStage) -> Void = { _ in },
                                     cancellationCheck: @escaping () throws -> Void = {}) -> JITReadiness {
        do {
            try cancellationCheck()
            progress(.checkingReachability)
            let log: (String) -> Void = { progress(.connectionDiagnostic($0)) }
            if let reason = try EndpointProbe.failureReason(address: configuration.deviceAddress,
                                                            port: configuration.rsdPort,
                                                            timeout: configuration.connectionTimeout,
                                                            cancellationCheck: cancellationCheck, report: log) {
                try cancellationCheck()
                return .unreachable(reason: reason)
            }
            try cancellationCheck()
            progress(.checkingDDI)
            let session = DDISession(pairingFilePath: pairingFile.path, configuration: configuration,
                                     cancellationCheck: cancellationCheck, report: log)
            if try !session.isMounted() {
                try DDIAssetInstaller.install(to: paths, onlyIfNeeded: true,
                                              cancellationCheck: cancellationCheck) { fraction, status in
                    progress(.installingDDI(fraction: fraction, status: status))
                }
                try cancellationCheck()
                progress(.mountingDDI(fraction: 0))
                try session.mountDDI(paths: paths, verify: { progress(.verifyingDDI) }) { fraction in
                    progress(.mountingDDI(fraction: fraction))
                }
            }

            try cancellationCheck()
            let securityState = DeviceSecurityState(isTXMPresent: isTXMPresent)
            progress(.ready)
            return .ready(securityState)
        } catch {
            return .preparationFailed(reason: error.localizedDescription)
        }
    }

    /// Restores a complete validated asset set from the app bundle, including
    /// when the device already has a mounted DDI. It preserves pairing credentials.
    public static func restoreBundledDDI(to paths: DDIPaths,
                                     progress: @escaping (PreparationStage) -> Void = { _ in },
                                     cancellationCheck: @escaping () throws -> Void = {}) throws {
        try DDIAssetInstaller.install(to: paths, cancellationCheck: cancellationCheck) { fraction, status in
            progress(.installingDDI(fraction: fraction, status: status))
        }
    }

    public static func resetCachedDDI(at paths: DDIPaths) throws {
        try paths.removeCachedFiles()
    }

    public static func isDDIMounted(pairingFile: URL,
                                    configuration: Configuration = .default) throws -> Bool {
        try isDDIMounted(pairingFile: pairingFile, configuration: configuration, cancellationCheck: {})
    }

    /// Check readiness without downloading, installing or mounting anything.
    public static func isDDIMounted(pairingFile: URL,
                                    configuration: Configuration = .default,
                                    cancellationCheck: @escaping () throws -> Void) throws -> Bool {
        try isDDIMounted(pairingFile: pairingFile, configuration: configuration,
                         report: { _ in }, cancellationCheck: cancellationCheck)
    }

    /// Recheck the mount through a fresh paired tunnel, forwarding its diagnostics.
    public static func isDDIMounted(pairingFile: URL,
                                    configuration: Configuration = .default,
                                    report: @escaping (String) -> Void,
                                    cancellationCheck: @escaping () throws -> Void = {}) throws -> Bool {
        let mounted = try DDISession(pairingFilePath: pairingFile.path, configuration: configuration,
                                     cancellationCheck: cancellationCheck, report: report).isMounted()
        try cancellationCheck()
        return mounted
    }

    @available(iOS 17.4, *)
    public static func prepareDDIIfNeeded(to paths: DDIPaths,
                                           progress: @escaping (Double, String) -> Void = { _, _ in }) async throws {
        try await DeveloperDiskImageService.shared.prepareIfNeeded(to: paths, progress: progress)
    }

    public static func mountDDI(pairingFile: URL,
                                configuration: Configuration = .default,
                                paths: DDIPaths,
                                progress: @escaping (Double) -> Void = { _ in }) throws {
        let session = DDISession(pairingFilePath: pairingFile.path, configuration: configuration)
        try session.mountDDI(paths: paths, progress: progress)
    }
}
