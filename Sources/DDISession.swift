import Foundation
@_implementationOnly import idevice

private func ddiMountProgressCallback(progress: size_t, total: size_t, context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let progressHandler = Unmanaged<DDIProgressBox>.fromOpaque(context).takeUnretainedValue()
    let fraction = total > 0 ? Double(progress) / Double(total) : 0
    progressHandler.handler(fraction)
}

private final class DDIProgressBox {
    let handler: (Double) -> Void
    init(_ handler: @escaping (Double) -> Void) { self.handler = handler }
}

final class DDISession {

    private typealias Tunnel = DeviceTunnel

    private let pairingFilePath: String
    private let configuration: StikJIT.Configuration
    private let cancellationCheck: () throws -> Void
    private let report: (String) -> Void

    init(pairingFilePath: String, configuration: StikJIT.Configuration,
         cancellationCheck: @escaping () throws -> Void = {},
         report: @escaping (String) -> Void = { _ in }) {
        self.pairingFilePath = pairingFilePath
        self.configuration = configuration
        self.cancellationCheck = cancellationCheck
        self.report = report
    }

    // Only fixed event names and numeric FFI codes belong in diagnostics.
    // Error descriptions may contain pairing data or local asset paths.
    private func diagnostic(_ stage: StaticString, _ outcome: StaticString, error: StikJITError? = nil) {
        var line = "[DDI] \(stage) \(outcome)"
        if case let .device(code, subCode, detail) = error {
            line += " \(code)/\(subCode)"
            if ConnectionRecovery.Problem(detail: detail) == .reset { line += " reset" }
        }
        report(line)
    }

    private func diagnosing<T>(_ stage: StaticString, _ operation: () throws -> T) rethrows -> T {
        do { return try operation() }
        catch let error as StikJITError {
            diagnostic(stage, "failed", error: error)
            throw error
        }
    }

    func isMounted() throws -> Bool {
        let tunnel = try diagnosing("query.connect") { try makeTunnel() }
        defer { tunnel.free() }

        try cancellationCheck()
        if DDIMountMethod.current == .personalized {
            return try isLegacyDDIMounted(over: tunnel)
        }

        var installed: UnsafeMutablePointer<InstalledCryptexC>?
        let cryptexError = cryptexd_installed_ddi(tunnel.adapter, tunnel.handshake, &installed)
        defer { cryptexd_free_installed_cryptex(installed) }
        let queryError = cryptexError.map {
            IdeviceFFI.consume($0, fallback: "failed to query installed DDI cryptex")
        }
        try cancellationCheck()
        if let queryError {
            diagnostic("cryptex.query", "failed", error: queryError)
            if queryError.isDDIAccessFailure { throw queryError }
        } else {
            diagnostic("cryptex.query", installed != nil ? "mounted" : "empty")
            if installed != nil { return true }
        }

        // Either service can establish the mount state. A successful empty
        // result is meaningful even if the other service was unavailable.
        report("[DDI] legacy.fallback")
        try cancellationCheck()
        do {
            return try isLegacyDDIMounted(over: tunnel)
        } catch let error as StikJITError {
            try cancellationCheck()
            if error.isDDIAccessFailure { throw error }
            if let queryError { throw queryError }
            return false
        }
    }

    private func isLegacyDDIMounted(over tunnel: Tunnel) throws -> Bool {
        var client: OpaquePointer?
        defer { if let client { image_mounter_free(client) } }
        try connectImageMounter(over: tunnel, client: &client, stage: "legacy.connect")

        var devices: UnsafeMutablePointer<plist_t?>?
        var deviceCount = 0
        defer {
            if let devices {
                for index in 0..<deviceCount { plist_free(devices[index]) }
                idevice_data_free(
                    UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                    UInt(deviceCount * MemoryLayout<plist_t?>.stride))
            }
        }
        try cancellationCheck()
        let failure = image_mounter_copy_devices(client, &devices, &deviceCount).map {
            IdeviceFFI.consume($0, fallback: "failed to fetch mounted devices")
        }
        try cancellationCheck()
        if let error = failure {
            // GetProhibited and ImageNotMounted mean an empty list only for
            // this operation. Never reinterpret errors while opening a service.
            if case .device(let code, _, _) = error, code == 14 || code == 29 {
                diagnostic("legacy.query", "empty", error: error)
                return false
            }
            diagnostic("legacy.query", "failed", error: error)
            throw error
        }
        diagnostic("legacy.query", deviceCount > 0 ? "mounted" : "empty")
        return deviceCount > 0
    }

    private func connectImageMounter(over tunnel: Tunnel, client: inout OpaquePointer?, stage: StaticString) throws {
        try diagnosing(stage) {
            try IdeviceFFI.check("failed to connect to image mounter") {
                image_mounter_connect_rsd(tunnel.adapter, tunnel.handshake, &client)
            }
            guard client != nil else { throw StikJITError.debugProxyUnavailable }
        }
    }

    // Only an issued mount may have succeeded despite a failure response.
    // Never recheck after an earlier pairing, file or service setup failure.
    private struct MountRequestFailure: Error { let cause: StikJITError }

    private func sendMount(_ stage: StaticString, _ fallback: String,
                           _ request: () -> UnsafeMutablePointer<IdeviceFfiError>?) throws {
        try cancellationCheck()
        guard let pointer = request() else {
            diagnostic(stage, "ack")
            return
        }
        let error = IdeviceFFI.consume(pointer, fallback: fallback)
        try cancellationCheck()
        diagnostic(stage, "failed", error: error)
        if error.isDDIAccessFailure { throw error }
        throw MountRequestFailure(cause: error)
    }

    /// Preparation always requests verification. Direct SDK mounts only need
    /// it when a mount was issued but success was never confirmed.
    func mountDDI(paths: DDIPaths, verify: (() -> Void)? = nil,
                  progress: @escaping (Double) -> Void) throws {
        var mountError: StikJITError?
        do {
            switch DDIMountMethod.current {
            case .cryptex:
                try installCryptexDDI(from: URL(fileURLWithPath: paths.manifestPath).deletingLastPathComponent().path, progress: progress)
            case .personalized:
                try mountPersonalizedDDI(paths: paths, progress: progress)
            }
        } catch let failure as MountRequestFailure {
            mountError = failure.cause
            StikJIT.invalidateConnectionCache()
            report("[DDI] " + NSLocalizedString("connection.recovery.ddi_verify", bundle: .main,
                   value: "Mount did not confirm success. Checking the developer image on a new connection.",
                   comment: "Verifying a failed mount request"))
        }
        try cancellationCheck()
        guard verify != nil || mountError != nil else { return }
        verify?()
        let mounted: Bool
        do {
            // isMounted opens and authorizes a fresh tunnel. Never replay a mount.
            mounted = try isMounted()
        } catch let error as StikJITError {
            try cancellationCheck()
            diagnostic("verify", "failed", error: error)
            if error.isDDIAccessFailure { throw error }
            throw mountError ?? error
        }
        try cancellationCheck()
        diagnostic("verify", mounted ? "mounted" : "empty")
        guard mounted else { throw mountError ?? StikJITError.ddiNotMounted }
    }

    private func installCryptexDDI(from directoryPath: String, progress: @escaping (Double) -> Void) throws {
        progress(0)
        var assets: OpaquePointer?
        defer { if let assets { cryptex1_assets_free(assets) } }
        try IdeviceFFI.check("failed to load DDI cryptex assets") {
            directoryPath.withCString { cryptex1_assets_load($0, &assets) }
        }
        guard let assets else {
            throw StikJITError.ddiFilesMissing("DDI cryptex assets could not be loaded from \(directoryPath)")
        }

        let tunnel = try diagnosing("mount.connect") { try makeTunnel() }
        defer { tunnel.free() }

        try sendMount("cryptex.mount", "failed to install DDI cryptex") {
            cryptexd_install_ddi(tunnel.adapter, tunnel.handshake, assets, nil)
        }
        progress(1)
    }

    private func mountPersonalizedDDI(paths: DDIPaths, progress: @escaping (Double) -> Void) throws {
        let imageData = try mappedFileData(atPath: paths.imagePath, description: "developer disk image")
        let trustcacheData = try mappedFileData(atPath: paths.trustcachePath, description: "developer disk image trust cache")
        let manifestData = try mappedFileData(atPath: paths.manifestPath, description: "developer disk image manifest")

        let tunnel = try diagnosing("mount.connect") { try makeTunnel() }
        defer { tunnel.free() }

        let uniqueChipID = try diagnosing("mount.lockdown") { try fetchUniqueChipID(over: tunnel) }

        var client: OpaquePointer?
        defer { if let client { image_mounter_free(client) } }
        try cancellationCheck()
        try connectImageMounter(over: tunnel, client: &client, stage: "personalized.connect")

        let progressBox = DDIProgressBox(progress)
        let context = Unmanaged.passUnretained(progressBox).toOpaque()
        defer { withExtendedLifetime(progressBox) {} }

        try sendMount("personalized.mount", "failed to mount personalized developer disk image") {
            imageData.withUnsafeBytes { imageBuffer in
                trustcacheData.withUnsafeBytes { trustcacheBuffer in
                    manifestData.withUnsafeBytes { manifestBuffer in
                        image_mounter_mount_personalized_with_callback_rsd(
                            client,
                            tunnel.adapter,
                            tunnel.handshake,
                            imageBuffer.bindMemory(to: UInt8.self).baseAddress,
                            imageData.count,
                            trustcacheBuffer.bindMemory(to: UInt8.self).baseAddress,
                            trustcacheData.count,
                            manifestBuffer.bindMemory(to: UInt8.self).baseAddress,
                            manifestData.count,
                            nil,
                            uniqueChipID,
                            ddiMountProgressCallback,
                            context)
                    }
                }
            }
        }
    }

    private func mappedFileData(atPath path: String, description: String) throws -> Data {
        guard FileManager.default.fileExists(atPath: path) else {
            throw StikJITError.ddiFilesMissing("\(description) not found at \(path)")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        guard !data.isEmpty else {
            throw StikJITError.ddiFilesMissing("\(description) is empty at \(path)")
        }
        return data
    }

    private func fetchUniqueChipID(over tunnel: Tunnel) throws -> UInt64 {
        var client: OpaquePointer?
        defer { if let client { lockdownd_client_free(client) } }
        try IdeviceFFI.check("failed to connect to lockdownd") {
            lockdownd_connect_rsd(tunnel.adapter, tunnel.handshake, &client)
        }
        guard let client else { throw StikJITError.debugProxyUnavailable }

        var uniqueChipIDPlist: plist_t?
        defer { if let uniqueChipIDPlist { plist_free(uniqueChipIDPlist) } }
        try cancellationCheck()
        try IdeviceFFI.check("failed to query UniqueChipID") {
            "UniqueChipID".withCString { lockdownd_get_value(client, $0, nil, &uniqueChipIDPlist) }
        }
        guard let uniqueChipIDPlist else {
            throw StikJITError.device(code: -1, subCode: 0, message: "UniqueChipID was not returned by lockdownd")
        }

        var value: UInt64 = 0
        plist_get_uint_val(uniqueChipIDPlist, &value)
        guard value != 0 else {
            throw StikJITError.device(code: -1, subCode: 0, message: "Failed to decode UniqueChipID")
        }
        return value
    }

    private func makeTunnel() throws -> Tunnel {
        try DeviceTunnelFactory(pairingFilePath: pairingFilePath, configuration: configuration, report: report)
            .makeTunnel(cancellationCheck: cancellationCheck)
    }
}

private extension StikJITError {
    var isDDIAccessFailure: Bool {
        switch self {
        case .offlineDeviceBinding, .pairingFile: return true
        case .device(_, _, let detail):
            let message = detail.lowercased()
            if detail.hasPrefix("[RPPairing file]") ||
                ["access denied", "not authorized", "permission denied"].contains(where: message.contains) {
                return true
            }
            switch ConnectionRecovery.Problem(detail: detail) {
            case .rejected, .locked, .developerMode: return true
            default: return false
            }
        default: return false
        }
    }
}
