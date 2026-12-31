import CryptoKit
import Darwin
import Foundation
@_implementationOnly import idevice

public enum StikJIT {
    public struct Configuration {
        var deviceAddress = "127.0.0.1"
        var rsdPort: UInt16 = 49152
        public static var `default`: Self { .init() }
    }
}
@_silgen_name("binding_test_reset") private func reset()
@_silgen_name("binding_test_count") private func count(_ event: Int32) -> Int32
@_silgen_name("binding_test_tunnel_mode") private func tunnelMode(_ mode: Int32)
@_silgen_name("binding_test_fail_stage") private func failStage(_ stage: Int32)
@_silgen_name("binding_test_socket_errors") private func socketErrors(_ message: UnsafePointer<CChar>, _ failedHandshakes: Int32)
@_silgen_name("binding_test_identity_mode") private func identityMode(_ mode: Int32)
@_silgen_name("binding_test_udid") private func actualUDID(_ value: UnsafePointer<CChar>)
@_silgen_name("binding_test_adapter") private func adapterID() -> UInt
@_silgen_name("binding_test_handshake") private func handshakeID() -> UInt

@main enum DeviceTunnelBindingTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pairing = directory.appendingPathComponent("pairing.plist")
        // Deliberately contains a different purported ID: identity must come from
        // the connected lockdown service, never this local connection credential.
        try Data("claimedUDID=ffffffffffffffffffffffffffffffffffffffff".utf8).write(to: pairing)
        let key = P256.Signing.PrivateKey()
        let payload = Data(#"{"schema":1,"purpose":"wow.offline-device-binding","product":"jit-launcher","udid":"00008110-000a010203040506"}"#.utf8)
        let signature = try key.signature(for: payload).derRepresentation
        let envelope = try PropertyListSerialization.data(fromPropertyList: ["payload": payload.base64EncodedString(), "sig": signature.base64EncodedString()], format: .xml, options: 0)
        func verifiedCredential() throws -> OfflineDeviceCredential {
            try OfflineDeviceBinding._verify(envelope, expectedProduct: "jit-launcher", trustedPublicKey: key.publicKey.x963Representation)
        }
        let approved = DeviceTunnelFactory(pairingFilePath: pairing.path, configuration: .default, credential: verifiedCredential)
        let production = DeviceTunnelFactory(pairingFilePath: pairing.path, configuration: .default)
        let localVPN = StikJIT.Configuration(deviceAddress: "10.7.0.1", rsdPort: 49152)
        let resetError = #"Socket(Os { code: 54, kind: ConnectionReset, message: "Connection reset by peer" })"#
        let refusedError = #"Socket(Os { code: 61, kind: ConnectionRefused, message: "Connection refused" })"#
        let socketIOError = "connect: device socket io failed"
        var waits: [TimeInterval] = []
        var credentialLoads = 0
        var serviceChecks = 0
        func recoveringFactory(_ configuration: StikJIT.Configuration, reachable: Bool = false) -> DeviceTunnelFactory {
            var factory = DeviceTunnelFactory(pairingFilePath: pairing.path, configuration: configuration, credential: {
                credentialLoads += 1
                return try verifiedCredential()
            })
            factory.resolvePort = { _, port in port } // Never contact a real device.
            factory.serviceReachable = { address, port in
                precondition(address == localVPN.deviceAddress && port == localVPN.rsdPort)
                serviceChecks += 1
                return reachable
            }
            factory.retrySleep = { delay, _ in
                // Each failed attempt must relinquish both handles before backoff.
                precondition(count(1) == count(0) && count(2) == count(0))
                waits.append(delay)
            }
            return factory
        }
        func expectSocketError(_ message: String, from factory: DeviceTunnelFactory) {
            do { _ = try factory.makeTunnel(); preconditionFailure("Expected transport failure") }
            catch StikJITError.device(let code, let subCode, let detail) {
                precondition(code == 1 && subCode == 0 && detail.contains(message))
            } catch { preconditionFailure("Unexpected error: \(error)") }
        }
        var checks = 0
        func run(_ name: String, _ body: () throws -> Void) rethrows {
            reset(); "00008110-000A010203040506".withCString(actualUDID)
            waits = []; credentialLoads = 0; serviceChecks = 0
            try body(); checks += 1; print("PASS \(name)")
        }
        func rejects(_ reason: OfflineDeviceBindingFailure, _ body: () throws -> Void) {
            do { try body(); preconditionFailure("Expected \(reason)") }
            catch StikJITError.offlineDeviceBinding(let actual) { precondition(actual == reason, "\(actual) != \(reason)") }
            catch { preconditionFailure("Unexpected error: \(error)") }
        }
        try run("Verified credential binds the same actual paired tunnel before use") {
            let tunnel = try approved.makeTunnel()
            precondition(count(0) == 1 && count(3) == 1 && count(4) == 1 && count(12) == 1)
            precondition(UInt(bitPattern: tunnel.adapter!) == adapterID())
            precondition(UInt(bitPattern: tunnel.handshake!) == handshakeID())
            precondition(count(5) == 1 && count(11) == 1)
            tunnel.free(); precondition(count(1) == 1 && count(2) == 1)
        }
        run("Missing credential denies production tunnel and frees paired handles") {
            rejects(.missingCredential) { _ = try production.makeTunnel() }
            precondition(count(0) == 1 && count(1) == 1 && count(2) == 1 && count(3) == 0)
        }
        run("Connected device mismatch fails even when the pairing file exists") {
            "00008110-000a010203040507".withCString(actualUDID)
            rejects(.deviceMismatch) { _ = try approved.makeTunnel() }
            precondition(count(4) == 1 && count(1) == 1 && count(2) == 1)
        }
        try run("Each new tunnel re-verifies credentials and connected identity") {
            var loads = 0
            let factory = DeviceTunnelFactory(pairingFilePath: pairing.path, configuration: .default, credential: { loads += 1; return try verifiedCredential() })
            try factory.makeTunnel().free()
            "00008110-000a010203040507".withCString(actualUDID)
            rejects(.deviceMismatch) { _ = try factory.makeTunnel() }
            precondition(loads == 2 && count(0) == 2 && count(4) == 2 && count(1) == 2)
        }
        for (error, reason) in [(OfflineDeviceBindingError.missingCredential, OfflineDeviceBindingFailure.missingCredential), (.invalidCredential, .invalidCredential), (.invalidSignature, .invalidSignature), (.unsupportedCredential, .unsupportedCredential), (.wrongProduct, .wrongProduct), (.invalidDeviceIdentifier, .invalidDeviceIdentifier), (.deviceMismatch, .deviceMismatch)] {
            run("Credential failure \(reason) denies before any device action") {
                let factory = DeviceTunnelFactory(pairingFilePath: pairing.path, configuration: .default, credential: { throw error })
                rejects(reason) { _ = try factory.makeTunnel() }
                precondition(count(1) == 1 && count(2) == 1 && count(3) == 0 && count(6) == 0)
            }
        }
        for mode: Int32 in 1...5 {
            run("Unavailable or malformed lockdown identity \(mode) fails closed") {
                identityMode(mode)
                rejects(mode < 4 ? .identityUnavailable : .invalidDeviceIdentifier) { _ = try approved.makeTunnel() }
                precondition(count(1) == 1 && count(2) == 1)
            }
        }
        for text in ["", " 00008110-000a010203040506", "000081100000a010203040506", "00008110-000a01020304050z"] {
            run("Invalid actual identifier is rejected: \(text)") {
                text.withCString(actualUDID)
                rejects(.invalidDeviceIdentifier) { _ = try approved.makeTunnel() }
            }
        }
        for checkpoint in 1...5 {
            run("Cancellation at authorization boundary \(checkpoint) never returns a tunnel") {
                var calls = 0
                do {
                    _ = try approved.makeTunnel(cancellationCheck: { calls += 1; if calls == checkpoint { throw CancellationError() } })
                    preconditionFailure("Cancellation ignored")
                } catch is CancellationError {} catch { preconditionFailure("Unexpected \(error)") }
                precondition(calls == checkpoint)
                let opened: Int32 = checkpoint == 1 ? 0 : 1
                precondition(count(0) == opened && count(1) == opened && count(2) == opened)
            }
        }
        for mode: Int32 in 1...3 {
            run("Incomplete paired handshake \(mode) never reaches identity or protected service") {
                tunnelMode(mode)
                do { _ = try approved.makeTunnel(); preconditionFailure("Handshake accepted") }
                catch StikJITError.device {} catch { preconditionFailure("Unexpected \(error)") }
                precondition(count(3) == 0 && count(6) == 0 && count(1) == (mode == 1 ? 0 : 1))
            }
        }
        for message in [resetError, refusedError] {
            try run("Transient \(message) verifies identity on the replacement tunnel") {
                message.withCString { socketErrors($0, 1) }
                let tunnel = try recoveringFactory(localVPN).makeTunnel()
                precondition(waits == [0.6] && count(0) == 2 && count(15) == 1 && serviceChecks == 0)
                precondition(credentialLoads == 1 && count(12) == 1 && count(4) == 1)
                precondition(UInt(bitPattern: tunnel.adapter!) == adapterID())
                precondition(UInt(bitPattern: tunnel.handshake!) == handshakeID())
                tunnel.free()
                precondition(count(1) == 2 && count(2) == 2)
            }
        }
        for (message, delays) in [(resetError, [0.6]), (refusedError, [0.6]), (socketIOError, [0.6, 1.5, 3.0])] {
            run("Persistent \(message) exhausts only its allowed retries and preserves the error") {
                message.withCString { socketErrors($0, 10) }
                expectSocketError(message, from: recoveringFactory(localVPN))
                let attempts = Int32(delays.count + 1)
                precondition(waits == delays && count(0) == attempts && count(15) == attempts)
                precondition(count(1) == attempts && count(2) == attempts && count(3) == 0 && credentialLoads == 0)
                precondition(serviceChecks == (message == socketIOError ? 1 : 0))
            }
        }
        try run("Device socket I/O can recover on the last allowed handshake") {
            socketIOError.withCString { socketErrors($0, 3) }
            try recoveringFactory(localVPN).makeTunnel().free()
            precondition(waits == [0.6, 1.5, 3.0] && count(0) == 4 && count(1) == 4 && count(2) == 4)
            precondition(credentialLoads == 1 && count(4) == 1 && count(15) == 3 && serviceChecks == 0)
        }
        run("Reachable service after repeated socket I/O failures permits only one additional attempt") {
            socketIOError.withCString { socketErrors($0, 10) }
            expectSocketError(socketIOError, from: recoveringFactory(localVPN, reachable: true))
            precondition(waits == [0.6, 1.5, 3.0, 3.0] && serviceChecks == 1)
            precondition(count(0) == 5 && count(1) == 5 && count(2) == 5 && count(15) == 5 && credentialLoads == 0)
        }
        run("Unrelated idevice 1/0 errors are never retried") {
            let message = "pairing authentication failed"
            message.withCString { socketErrors($0, 1) }
            expectSocketError(message, from: recoveringFactory(localVPN))
            precondition(waits.isEmpty && serviceChecks == 0 && count(0) == 1 && count(1) == 1 && count(2) == 1)
        }
        run("Custom device address retains single-attempt behavior") {
            resetError.withCString { socketErrors($0, 1) }
            expectSocketError(resetError, from: recoveringFactory(.default))
            precondition(waits.isEmpty && count(0) == 1 && count(1) == 1 && count(2) == 1)
        }
        run("A reset reported by pairing-file read does not retry the handshake") {
            resetError.withCString { socketErrors($0, 0) }
            tunnelMode(4)
            expectSocketError(resetError, from: recoveringFactory(localVPN))
            precondition(waits.isEmpty && count(0) == 0 && count(11) == 1 && count(15) == 1)
        }
        run("A reset during identity verification fails closed without reconnecting") {
            resetError.withCString { socketErrors($0, 0) }
            identityMode(6)
            rejects(.identityUnavailable) { _ = try recoveringFactory(localVPN).makeTunnel() }
            precondition(waits.isEmpty && count(0) == 1 && count(1) == 1 && count(2) == 1 && count(3) == 1)
        }
        run("Cancellation during backoff prevents another handshake") {
            resetError.withCString { socketErrors($0, 1) }
            do {
                _ = try recoveringFactory(localVPN).makeTunnel {
                    if !waits.isEmpty { throw CancellationError() }
                }
                preconditionFailure("Cancellation ignored")
            } catch is CancellationError {} catch { preconditionFailure("Unexpected \(error)") }
            precondition(waits == [0.6] && count(0) == 1 && count(1) == 1 && count(2) == 1 && credentialLoads == 0)
        }
        try run("Nested service calls respect cancellation without blocking independent cleanup") {
            try StikJIT.withConnectionCancellation({ throw CancellationError() }) {
                do {
                    _ = try approved.makeTunnel()
                    preconditionFailure("Nested service ignored cancellation")
                } catch is CancellationError {}
                precondition(count(0) == 0)
                try StikJIT.resumeProcess(pid: 4242, pairingFile: pairing)
                precondition(count(7) == 1 && count(8) == SIGCONT)
            }
            try approved.makeTunnel().free()
            precondition(count(4) == 1)
        }
        run("Invalid Remote Pairing data is not logged or retried") {
            "Plist(missing field public_key, private-value)".withCString { socketErrors($0, 0) }
            tunnelMode(4)
            do {
                _ = try recoveringFactory(localVPN).makeTunnel()
                preconditionFailure("Bad record accepted")
            } catch StikJITError.device(_, _, let detail) {
                precondition(detail.contains("[RPPairing file]") && !detail.contains("private-value"))
            } catch { preconditionFailure("Unexpected error: \(error)") }
            precondition(waits.isEmpty && count(0) == 0)
        }
        run("Reset diagnostics report the latest port and attempt without exposing identifiers") {
            resetError.withCString { socketErrors($0, 2) }
            var factory = recoveringFactory(localVPN)
            var ports: [UInt16] = [49152, 51002]
            var events: [String] = []
            factory.report = { events.append($0) }
            factory.resolvePort = { _, _ in ports.removeFirst() }
            do {
                _ = try factory.makeTunnel()
                preconditionFailure("Reset not propagated")
            } catch StikJITError.device(_, _, let detail) {
                precondition(detail.contains("[RPPairing port=51002 #2]") && detail.contains(resetError))
                precondition(!detail.contains(pairing.path))
            } catch { preconditionFailure("Unexpected error: \(error)") }
            let retries = events.filter { $0.contains("600 ms") }
            precondition(retries.count == 1 && retries[0].contains("49152"))
            precondition(events.contains { $0.contains("[RPPairing port=51002 #2] rp.verify failed 1/0 reset (54)") })
            precondition(!events.contains { $0.contains("private-value") || $0.contains(pairing.path) || $0.contains("00008110") })
        }
        let labels = ["rp.tcp", "rp.verify", "rp.listener", "tls.tcp", "tls.handshake",
                      "cdtunnel.handshake", "rsd.connect", "rsd.handshake"]
        for (index, label) in labels.enumerated() {
            run("Socket 54 identifies \(label) on both attempts without changing retry policy") {
                resetError.withCString { socketErrors($0, 2) }
                failStage(Int32(index))
                var factory = recoveringFactory(localVPN)
                var events: [String] = []
                factory.report = { events.append($0) }
                do {
                    _ = try factory.makeTunnel()
                    preconditionFailure("Failed handshake accepted")
                } catch StikJITError.device(let code, let subCode, let detail) {
                    precondition(code == 1 && subCode == 0 && detail.contains("[\(label)]") && detail.contains(resetError))
                } catch { preconditionFailure("Unexpected error: \(error)") }
                precondition(waits == [0.6] && credentialLoads == 0 && count(0) == 2)
                for attempt in 1...2 {
                    let lines = events.filter { $0.contains("#\(attempt)]") && $0.contains("ms") && !$0.contains("→") }
                    precondition(lines.count == index + 2)
                    precondition(lines.last!.contains("\(label) failed 1/0 reset (54)"))
                    for i in 0...index { precondition(lines[i].contains("] \(labels[i]) +")) }
                }
            }
        }
        try run("Successful retry has a fresh trace and verifies the new connection") {
            resetError.withCString { socketErrors($0, 1) }
            failStage(4)
            var events: [String] = []
            var factory = recoveringFactory(localVPN)
            factory.report = { events.append($0) }
            try factory.makeTunnel().free()
            precondition(events.contains { $0.contains("#1] tls.handshake failed") })
            precondition(events.contains { $0.contains("#2] rp.tcp") })
            precondition(events.contains { $0.contains("#2] rsd.connected") })
            precondition(events.contains("[Binding] lockdown.read") && count(4) == 1)
            precondition(!events.contains { $0.contains("private-value") || $0.contains(pairing.path) || $0.contains("00008110") })
        }
        run("Lockdown resets retain the binding failure without replaying a handshake") {
            identityMode(6)
            resetError.withCString { socketErrors($0, 0) }
            var factory = recoveringFactory(localVPN)
            var events: [String] = []
            factory.report = { events.append($0) }
            rejects(.identityUnavailable) { _ = try factory.makeTunnel() }
            precondition(events.contains("[Binding] lockdown.connect failed 1/0 reset (54)"))
            precondition(waits.isEmpty && count(0) == 1)
        }
        run("Recovered tunnel still rejects a mismatched device") {
            resetError.withCString { socketErrors($0, 1) }
            "00008110-000a010203040507".withCString(actualUDID)
            rejects(.deviceMismatch) { _ = try recoveringFactory(localVPN).makeTunnel() }
            precondition(waits == [0.6] && credentialLoads == 1 && count(4) == 1)
            precondition(count(0) == 2 && count(1) == 2 && count(2) == 2)
        }
        run("Recovered tunnel still requires a valid offline credential") {
            resetError.withCString { socketErrors($0, 1) }
            var factory = recoveringFactory(localVPN)
            factory.credential = { throw OfflineDeviceBindingError.invalidSignature }
            rejects(.invalidSignature) { _ = try factory.makeTunnel() }
            precondition(waits == [0.6] && count(0) == 2 && count(1) == 2 && count(2) == 2 && count(3) == 0)
        }
        try run("Pairing-file setup remains accessible without an offline credential") {
            try production.validatePairingFile()
            precondition(count(0) == 0 && count(3) == 0 && count(11) == 1)
        }
        try run("Public resume API remains available without a credential and only sends SIGCONT") {
            try StikJIT.resumeProcess(pid: 4242, pairingFile: pairing)
            precondition(count(7) == 1 && count(8) == SIGCONT && count(13) == 4242)
            precondition(count(3) == 0 && count(1) == 1 && count(2) == 1)
        }
        try run("Public clear-location API works without a credential and closes recovery connection") {
            try StikJIT.clearSimulatedLocation(pairingFile: pairing)
            precondition(count(9) == 1 && count(10) == 0 && count(3) == 0 && count(1) == 1 && count(2) == 1)
        }
        run("Location setting cannot reuse a cleared recovery connection to bypass binding") {
            do { try StikJIT.clearSimulatedLocation(pairingFile: pairing) } catch { preconditionFailure("\(error)") }
            rejects(.missingCredential) { try StikJIT.setSimulatedLocation(latitude: 35, longitude: 139, pairingFile: pairing) }
            precondition(count(9) == 1 && count(10) == 0 && count(0) == 2 && count(1) == 2)
        }
        try run("Replacing same-size pairing bytes with unchanged mtime rechecks the actual device") {
            let controller = DeviceLocationController(makeProtectedTunnel: { file, config in
                try DeviceTunnelFactory(pairingFilePath: file.path, configuration: config, credential: verifiedCredential).makeTunnel()
            })
            try controller.set(latitude: 35, longitude: 139, pairingFile: pairing, configuration: .default)
            let modified = try pairing.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
            let original = try Data(contentsOf: pairing)
            try Data(repeating: 65, count: original.count).write(to: pairing)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: pairing.path)
            "00008110-000a010203040507".withCString(actualUDID)
            rejects(.deviceMismatch) { try controller.set(latitude: 36, longitude: 140, pairingFile: pairing, configuration: .default) }
            precondition(count(0) == 2 && count(4) == 2 && count(10) == 1 && count(1) == 2)
        }
        try run("Existing simulated location clears after pairing deletion and endpoint change") {
            let controller = DeviceLocationController(makeProtectedTunnel: { file, config in
                try DeviceTunnelFactory(pairingFilePath: file.path, configuration: config, credential: verifiedCredential).makeTunnel()
            })
            try controller.set(latitude: 35, longitude: 139, pairingFile: pairing, configuration: .default)
            try FileManager.default.removeItem(at: pairing)
            var changed = StikJIT.Configuration.default
            changed.deviceAddress = "127.0.0.2"
            try controller.clear(pairingFile: pairing, configuration: changed)
            precondition(count(0) == 1 && count(9) == 1 && count(10) == 1 && count(1) == 1 && count(2) == 1)
        }
        run("Invalid recovery PID never reaches the tunnel") {
            do { try StikJIT.resumeProcess(pid: 0, pairingFile: pairing); preconditionFailure("Invalid PID") }
            catch StikJITError.device {} catch { preconditionFailure("Unexpected \(error)") }
            precondition(count(0) == 0 && count(7) == 0)
        }
        print("\(checks) device tunnel binding and recovery tests passed")
    }
}
