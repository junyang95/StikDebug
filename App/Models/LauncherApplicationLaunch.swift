import Foundation

/// Keeps cancellation between application launch and JIT activation recoverable.
/// Native calls already in progress are allowed to return before cleanup runs.
enum LauncherApplicationLaunch {
    enum ReadinessError: LocalizedError {
        case timedOut
        case failed(Error)

        var errorDescription: String? {
            switch self {
            case .timedOut: return NSLocalizedString("error.jit_readiness_timeout", comment: "")
            case .failed(let error): return error.localizedDescription
            }
        }
    }

    /// Check the live device on the serial worker, where polling a cached UI
    /// flag would prevent preparation from making progress. Never race a native
    /// call with another operation, even if it returns after the deadline.
    static func checkReadiness<Ready>(
        checkCancelled: @escaping () throws -> Void,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        prepare: (@escaping () throws -> Void) throws -> Ready
    ) throws -> Ready {
        let deadline = now().advanced(by: .seconds(20))
        func check() throws {
            try checkCancelled()
            guard now() < deadline else { throw ReadinessError.timedOut }
        }
        try check()
        do {
            let ready = try prepare(check)
            try check()
            return ready
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ReadinessError {
            throw error
        } catch {
            throw ReadinessError.failed(error)
        }
    }

    static func run<Script, Ready>(
        script: Script?,
        prepare: (@escaping () throws -> Void) throws -> Ready,
        launch: (_ startSuspended: Bool) throws -> Int32,
        checkCancelled: @escaping () throws -> Void,
        enable: (_ pid: Int32, _ script: Script, _ ready: Ready) throws -> Void,
        resume: (_ pid: Int32) throws -> Void,
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) throws -> Int32 {
        guard let script else {
            try checkCancelled()
            return try launch(false)
        }
        let ready = try checkReadiness(checkCancelled: checkCancelled, now: now, prepare: prepare)
        let pid = try launch(true)

        do {
            // Launch can block while a connection is invalidated. Check again
            // before opening a separate JIT session for its suspended process.
            try checkCancelled()
            try enable(pid, script, ready)
        } catch {
            // Recovery must not depend on the cancelled admission token, and a
            // recovery error must not hide the original cancellation/JIT error.
            try? resume(pid)
            throw error
        }
        return pid
    }
}
