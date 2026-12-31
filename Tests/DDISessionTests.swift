import Foundation

// Exercise the real DDI session, FFI error ownership and mount callback. This
// factory is the test boundary for the separately tested signed tunnel gate.
public enum StikJIT {
    struct Configuration {}
    static func invalidateConnectionCache() { Fixture.invalidations += 1 }
}
enum DDIMountMethod {
    case personalized, cryptex
    static var current = Self.cryptex
}
struct DDIPaths {
    // The stub only needs readable, nonempty inputs for the mapped file path.
    let imagePath = #filePath, trustcachePath = #filePath, manifestPath = #filePath
}
struct DeviceTunnel {
    let adapter: OpaquePointer?
    let handshake: OpaquePointer?
    func free() { Fixture.closed += 1 }
}
struct DeviceTunnelFactory {
    let pairingFilePath: String
    let configuration: StikJIT.Configuration
    let report: (String) -> Void

    func makeTunnel(cancellationCheck: () throws -> Void) throws -> DeviceTunnel {
        try cancellationCheck()
        precondition(Fixture.authorized == Fixture.closed, "Do not reuse a previous tunnel for verification")
        Fixture.attempts += 1
        if let error = Fixture.denials[Fixture.attempts] { throw error }
        Fixture.authorized += 1
        return DeviceTunnel(adapter: OpaquePointer(bitPattern: Fixture.attempts * 2),
                            handshake: OpaquePointer(bitPattern: Fixture.attempts * 2 + 1))
    }
}

@_silgen_name("ddi_setup") private func setup(_ cryptex: Int32, _ copy: Int32, _ connection: Int32, _ mount: Int32)
@_silgen_name("ddi_cryptex_queries") private func cryptexQueries() -> Int32
@_silgen_name("ddi_device_queries") private func deviceQueries() -> Int32
@_silgen_name("ddi_mount_attempts") private func mountAttempts() -> Int32
@_silgen_name("ddi_outstanding") private func outstanding() -> Int32

private enum Fixture {
    static var attempts = 0, authorized = 0, closed = 0, invalidations = 0
    static var denials: [Int: Error] = [:]

    static func reset(_ method: DDIMountMethod, cryptex: Int32 = 0, copy: Int32 = 0,
                      connect: Int32 = 0, mount: Int32 = 0) {
        precondition(authorized == closed, "Unreleased tunnel")
        attempts = 0; authorized = 0; closed = 0; invalidations = 0
        denials.removeAll()
        DDIMountMethod.current = method
        setup(cryptex, copy, connect, mount)
    }
}

@main enum DDISessionTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: @autoclosure () throws -> Bool, _ name: String) rethrows {
            let ok = try condition()
            precondition(ok, name)
            checks += 1
        }
        func expectDeviceError(_ expected: Int32, _ body: () throws -> Void) {
            do { try body(); preconditionFailure("Expected device error \(expected)") }
            catch StikJITError.device(let code, _, _) { check(code == expected, "Expected \(expected), got \(code)") }
            catch { preconditionFailure("Unexpected error \(error)") }
        }
        let paths = DDIPaths()
        var cancelled = false
        var reports: [String] = []
        let session = DDISession(pairingFilePath: "pair", configuration: .init(), cancellationCheck: {
            if cancelled { throw CancellationError() }
        }, report: { reports.append($0) })

        for code: Int32 in [14, 29] {
            Fixture.reset(.personalized, copy: code)
            try check(!session.isMounted(), "An empty copy_devices response is not a mount failure")
            check(reports.last == "[DDI] legacy.query empty \(code)/0", "Only copy_devices interprets 14/29 as empty")
            Fixture.reset(.personalized, connect: code)
            expectDeviceError(code) { _ = try session.isMounted() }
            check(reports.last == "[DDI] legacy.connect failed \(code)/0", "Service failures are separate from queries")
            Fixture.reset(.cryptex, cryptex: 22, copy: code)
            try check(!session.isMounted(), "A legacy empty response resolves an inconclusive cryptex query")
        }
        Fixture.reset(.personalized, copy: -2)
        expectDeviceError(23) { _ = try session.isMounted() }
        Fixture.reset(.cryptex, cryptex: -1, copy: 23)
        reports.removeAll()
        try check(session.isMounted() && deviceQueries() == 0, "A mounted cryptex needs no legacy query")
        check(reports == ["[DDI] cryptex.query mounted"], "Keep the normal path concise")
        Fixture.reset(.cryptex, cryptex: 1, copy: -1)
        reports.removeAll()
        try check(session.isMounted(), "A legacy result can resolve a cryptex connection reset")
        check(reports == ["[DDI] cryptex.query failed 1/0 reset", "[DDI] legacy.fallback", "[DDI] legacy.query mounted"],
              "Keep the recovered failure stage without the raw socket error")
        Fixture.reset(.cryptex, cryptex: -2)
        try check(!session.isMounted() && deviceQueries() == 1, "Ignore a partial cryptex result on error")
        Fixture.reset(.cryptex, cryptex: 22, copy: -1)
        try check(session.isMounted(), "Legacy mount wins when cryptex is unavailable")
        Fixture.reset(.cryptex, cryptex: 22, copy: 23)
        expectDeviceError(22) { _ = try session.isMounted() }
        Fixture.reset(.cryptex, copy: 23)
        reports.removeAll()
        try check(!session.isMounted(), "An empty cryptex result survives a failed legacy query")
        check(reports == ["[DDI] cryptex.query empty", "[DDI] legacy.fallback", "[DDI] legacy.query failed 23/0"],
              "Retain an inconclusive fallback even when the first response suffices")
        Fixture.reset(.cryptex, cryptex: 3, copy: -1)
        reports.removeAll()
        expectDeviceError(3) { _ = try session.isMounted() }
        check(reports == ["[DDI] cryptex.query failed 3/0"], "An access failure never announces a fallback")
        Fixture.reset(.cryptex, copy: 3)
        expectDeviceError(3) { _ = try session.isMounted() }
        Fixture.reset(.cryptex, cryptex: 22, copy: 29)
        let cancelledQuery = DDISession(pairingFilePath: "pair", configuration: .init(), cancellationCheck: {
            if deviceQueries() > 0 { throw CancellationError() }
        })
        do { _ = try cancelledQuery.isMounted(); preconditionFailure("Cancellation was mistaken for an empty result") }
        catch is CancellationError { checks += 1 }
        Fixture.reset(.cryptex, connect: 1)
        reports.removeAll()
        let cancelledFallback = DDISession(pairingFilePath: "pair", configuration: .init(), cancellationCheck: {
            if cancelled { throw CancellationError() }
        }, report: {
            reports.append($0)
            if $0 == "[DDI] legacy.fallback" { cancelled = true }
        })
        do { _ = try cancelledFallback.isMounted(); preconditionFailure("Ignored cancellation before opening image mounter") }
        catch is CancellationError { cancelled = false }
        check(reports == ["[DDI] cryptex.query empty", "[DDI] legacy.fallback"], "Never open a cancelled fallback service")
        Fixture.reset(.personalized, connect: 1)
        reports.removeAll()
        expectDeviceError(1) { try session.mountDDI(paths: paths, verify: {}) { _ in } }
        check(Fixture.attempts == 1 && mountAttempts() == 0, "An interrupted service open does not trigger a recheck")
        check(reports == ["[DDI] personalized.connect failed 1/0 reset"], "Do not report an unissued mount")

        for method in [DDIMountMethod.cryptex, .personalized] {
            let mountStage = method == .cryptex ? "cryptex.mount" : "personalized.mount"
            let queryStage = method == .cryptex ? "cryptex.query" : "legacy.query"
            for code: Int32 in [0, 1, 2, 23] {
                Fixture.reset(method, cryptex: -1, copy: -1, mount: code)
                reports.removeAll()
                var verifications = 0
                var progress: [Double] = []
                try session.mountDDI(paths: paths, verify: { verifications += 1 }) { progress.append($0) }
                check(verifications == 1 && mountAttempts() == 1, "Verify exactly once and never repeat the mount")
                check(Fixture.attempts == 2 && Fixture.closed == 2, "Re-open the signed tunnel before verifying")
                check(cryptexQueries() + deviceQueries() == 1, "Avoid a redundant post-recovery query")
                check(Fixture.invalidations == (code == 0 ? 0 : 1), "Discard the old port after a failed mount request")
                let outcome = code == 0 ? "ack" : "failed \(code)/0" + (code == 1 ? " reset" : "")
                check(reports.first == "[DDI] \(mountStage) \(outcome)", "Only report the FFI response before verification")
                check(reports.suffix(2) == ["[DDI] \(queryStage) mounted", "[DDI] verify mounted"],
                      "Confirm success after an independent read")
                check(reports.count == 3 + Fixture.invalidations && !progress.isEmpty, "Keep recovery guidance and progress")
            }

            Fixture.reset(method, mount: 1)
            expectDeviceError(1) { try session.mountDDI(paths: paths, verify: {}) { _ in } }
            check(mountAttempts() == 1 && Fixture.attempts == 2, "An empty recheck preserves the original error")
            check(reports.last == "[DDI] verify empty", "Distinguish an empty recheck from a failed one")
            Fixture.reset(method, cryptex: 22, copy: 23, mount: 1)
            expectDeviceError(1) { try session.mountDDI(paths: paths, verify: {}) { _ in } }
            let verificationCode = method == .cryptex ? 22 : 23
            check(reports.last == "[DDI] verify failed \(verificationCode)/0", "Record verification errors without replacing the mount error")
            Fixture.reset(method, mount: 23)
            expectDeviceError(23) { try session.mountDDI(paths: paths, verify: {}) { _ in } }
            check(Fixture.attempts == 2 && mountAttempts() == 1, "Recheck an ambiguous mount response without replaying it")
            Fixture.reset(method, cryptex: -1, copy: -1, mount: 3)
            expectDeviceError(3) { try session.mountDDI(paths: paths, verify: {}) { _ in } }
            check(Fixture.attempts == 1, "A device lock cannot be masked by a recheck")
            Fixture.reset(method, mount: 1)
            Fixture.denials[2] = StikJITError.offlineDeviceBinding(.deviceMismatch)
            do { try session.mountDDI(paths: paths, verify: {}) { _ in }; preconditionFailure("Denied recheck succeeded") }
            catch StikJITError.offlineDeviceBinding(.deviceMismatch) { checks += 1 }
            Fixture.reset(method, cryptex: 3, copy: 3, mount: 1)
            expectDeviceError(3) { try session.mountDDI(paths: paths, verify: {}) { _ in } }
            Fixture.reset(method, mount: 1)
            Fixture.denials[2] = StikJITError.device(code: 42, subCode: 7, message: "PairVerifyFailed /private/pairing.plist UDID=secret")
            expectDeviceError(42) { try session.mountDDI(paths: paths, verify: {}) { _ in } }
            check(reports.suffix(2) == ["[DDI] query.connect failed 42/7", "[DDI] verify failed 42/7"],
                  "Never include pairing paths, identifiers or raw errors")
            Fixture.reset(method, mount: 1)
            reports.removeAll()
            do { try session.mountDDI(paths: paths, verify: { cancelled = true }) { _ in }; preconditionFailure("Ignored cancellation") }
            catch is CancellationError { cancelled = false }
            check(mountAttempts() == 1 && Fixture.attempts == 1, "Cancellation stops verification")
            check(!reports.contains { $0.hasPrefix("[DDI] verify ") }, "Never report an outcome for a cancelled verification")
            Fixture.reset(method, mount: 1)
            Fixture.denials[2] = CancellationError()
            do { try session.mountDDI(paths: paths, verify: {}) { _ in }; preconditionFailure("Ignored late cancellation") }
            catch is CancellationError { checks += 1 }
            Fixture.reset(method)
            do { try session.mountDDI(paths: paths, verify: {}) { _ in }; preconditionFailure("Unverified mount") }
            catch StikJITError.ddiNotMounted { checks += 1 }
            Fixture.reset(method)
            reports.removeAll()
            try session.mountDDI(paths: paths) { _ in }
            check(Fixture.attempts == 1, "Direct mount avoids an extra query after acknowledgement")
            check(reports == ["[DDI] \(mountStage) ack"], "An acknowledgement is not proof of a verified mount")
            Fixture.reset(method, cryptex: -1, copy: -1, mount: 1)
            try session.mountDDI(paths: paths) { _ in }
            check(Fixture.attempts == 2 && mountAttempts() == 1, "Direct mount also verifies a lost reply")
        }
        Fixture.reset(.cryptex)
        Fixture.denials[1] = StikJITError.device(code: 1, subCode: 0, message: "Connection reset by peer")
        expectDeviceError(1) { try session.mountDDI(paths: paths, verify: {}) { _ in } }
        check(Fixture.attempts == 1 && mountAttempts() == 0, "No recheck before issuing a mount")
        check(reports.last == "[DDI] mount.connect failed 1/0", "Do not infer a specific OS error from a generic code")
        check(outstanding() == 0 && Fixture.authorized == Fixture.closed, "All native allocations and tunnels released")
        print("\(checks) DDI session checks passed with stubbed device transport")
    }
}
