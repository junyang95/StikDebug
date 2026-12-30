import Foundation

private enum ProbeError: Error, Equatable { case prepare, launch, enable, resume }

/// Only test instrumentation is shared between queues; keep it synchronized so
/// the cancellation scenarios exercise production synchronization without races.
private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [String] = []
    private var storedError: Error?

    func append(_ event: String) {
        lock.lock(); storedEvents.append(event); lock.unlock()
    }
    func record(_ error: Error) {
        lock.lock(); storedError = error; lock.unlock()
    }
    var events: [String] {
        lock.lock(); defer { lock.unlock() }; return storedEvents
    }
    var error: Error? {
        lock.lock(); defer { lock.unlock() }; return storedError
    }
}

@main
enum LauncherOperationTests {
    static func main() throws {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            precondition(condition(), name)
            count += 1
        }
        func cancelled(_ action: () throws -> Void, _ name: String) {
            do { try action(); preconditionFailure(name) }
            catch is CancellationError { count += 1 }
            catch { preconditionFailure("\(name): unexpected \(error)") }
        }
        func wait(_ gate: DispatchSemaphore, _ name: String) {
            precondition(gate.wait(timeout: .now() + 5) == .success, "Timed out: \(name)")
        }

        let pending = LauncherOperationToken()
        let connectionCheckStarted = DispatchSemaphore(value: 0)
        let connectionCheckReturns = DispatchSemaphore(value: 0)
        let waitingFinished = DispatchSemaphore(value: 0)
        let waitingProbe = Probe()
        DispatchQueue.global().async {
            connectionCheckStarted.signal()
            guard connectionCheckReturns.wait(timeout: .now() + 5) == .success else {
                preconditionFailure("Connection check test was not released")
            }
            do { try pending.beginWork(); waitingProbe.append("device command") }
            catch { waitingProbe.record(error) }
            waitingFinished.signal()
        }
        wait(connectionCheckStarted, "connection check started")
        check(pending.leaveForeground(), "Background cancels a connection check still waiting")
        connectionCheckReturns.signal()
        wait(waitingFinished, "late connection check returned")
        check(waitingProbe.events.isEmpty && waitingProbe.error is CancellationError,
              "A late connection check cannot admit a device command")
        check(!pending.allowsForegroundCompletion, "Late console completion is not admitted")

        let started = LauncherOperationToken()
        try started.beginWork()
        check(!started.leaveForeground(), "Background preserves already admitted bounded work")
        try started.check()
        check(!started.allowsForegroundCompletion, "Admitted work cannot start a console after backgrounding")
        try started.beginWork()
        check(!started.allowsForegroundCompletion, "Reusing an admitted token cannot erase foreground history")
        started.cancel()
        cancelled({ try started.check() }, "Connection invalidation still cancels admitted work")
        cancelled({ try started.beginWork() }, "An explicitly cancelled token cannot admit work")

        let fresh = LauncherOperationToken()
        check(fresh.allowsForegroundCompletion, "Current foreground admission may complete")
        try fresh.beginWork()
        check(fresh.allowsForegroundCompletion, "Starting a command preserves its foreground admission")
        fresh.cancel()
        check(!fresh.allowsForegroundCompletion, "Explicit cancellation blocks foreground completion")

        let launchToken = LauncherOperationToken()
        try launchToken.beginWork()
        let launched = DispatchSemaphore(value: 0)
        let returnFromLaunch = DispatchSemaphore(value: 0)
        let launchFinished = DispatchSemaphore(value: 0)
        let launchProbe = Probe()
        DispatchQueue.global().async {
            do {
                _ = try LauncherApplicationLaunch.run(script: "test", prepare: { _ in }, launch: { suspended in
                    launchProbe.append(suspended ? "launch suspended" : "launch running")
                    launched.signal()
                    guard returnFromLaunch.wait(timeout: .now() + 5) == .success else {
                        preconditionFailure("Blocking launch test was not released")
                    }
                    return 42
                }, checkCancelled: { try launchToken.check() }, enable: { pid, _, _ in
                    launchProbe.append("enable \(pid)")
                }, resume: { pid in
                    launchProbe.append("resume \(pid)")
                })
            } catch { launchProbe.record(error) }
            launchFinished.signal()
        }
        wait(launched, "native launch entered")
        launchToken.cancel()
        returnFromLaunch.signal()
        wait(launchFinished, "cancelled launch cleanup")
        check(launchProbe.events == ["launch suspended", "resume 42"],
              "Cancellation during launch skips enable and resumes once")
        check(launchProbe.error is CancellationError, "Launch cancellation propagates")

        var events: [String] = []
        do {
            _ = try LauncherApplicationLaunch.run(script: "test", prepare: { _ in }, launch: { _ in
                events.append("launch"); return 43
            }, checkCancelled: {}, enable: { _, _, _ in
                events.append("enable"); throw ProbeError.enable
            }, resume: { _ in
                events.append("resume"); throw ProbeError.resume
            })
            preconditionFailure("Enable failure should propagate")
        } catch {
            check(error as? ProbeError == .enable, "Failed recovery preserves the original enable error")
        }
        check(events == ["launch", "enable", "resume"], "Enable failure attempts recovery exactly once")

        var didLaunch = false
        events = []
        cancelled({
            _ = try LauncherApplicationLaunch.run(script: "test", prepare: { _ in }, launch: { _ in
                didLaunch = true
                return 44
            }, checkCancelled: {
                if didLaunch { throw CancellationError() }
            }, enable: { _, _, _ in events.append("enable") }, resume: { _ in
                events.append("resume"); throw ProbeError.resume
            })
        }, "Failed recovery preserves the original cancellation")
        check(events == ["resume"], "Cancellation cleanup does not accidentally enable JIT")

        events = []
        do {
            _ = try LauncherApplicationLaunch.run(script: "test", prepare: { _ in }, launch: { _ in
                throw ProbeError.launch
            }, checkCancelled: {}, enable: { _, _, _ in events.append("enable") }, resume: { _ in events.append("resume") })
            preconditionFailure("Launch failure should propagate")
        } catch {
            check(error as? ProbeError == .launch && events.isEmpty,
                  "A failed launch never resumes an unknown process")
        }

        let cancelledBeforeLaunch = LauncherOperationToken()
        cancelledBeforeLaunch.cancel()
        events = []
        cancelled({
            _ = try LauncherApplicationLaunch.run(script: "test", prepare: { _ in }, launch: { _ in
                events.append("launch"); return 45
            }, checkCancelled: { try cancelledBeforeLaunch.check() }, enable: { _, _, _ in
                events.append("enable")
            }, resume: { _ in events.append("resume") })
        }, "Cancellation before launch propagates")
        check(events.isEmpty, "Cancelled queued work never launches or resumes anything")

        events = []
        let changedRoute = LauncherOperationToken()
        cancelled({
            _ = try LauncherApplicationLaunch.run(script: "test", prepare: { _ in
                events.append("prepare")
                changedRoute.cancel()
            }, launch: { _ in events.append("launch"); return 48 }, checkCancelled: changedRoute.check,
               enable: { _, _, _ in events.append("enable") }, resume: { _ in events.append("resume") })
        }, "Late preparation for a previous configuration must be discarded")
        check(events == ["prepare"], "Route changes during preparation cancel before suspending the app")

        events = []
        do {
            _ = try LauncherApplicationLaunch.run(script: "test", prepare: { _ -> Void in
                events.append("prepare")
                throw ProbeError.prepare
            }, launch: { _ in events.append("launch"); return 49 }, checkCancelled: {},
               enable: { _, _, _ in events.append("enable") }, resume: { _ in events.append("resume") })
            preconditionFailure("Readiness failure should propagate")
        } catch LauncherApplicationLaunch.ReadinessError.failed(let original) {
            check(original as? ProbeError == .prepare && events == ["prepare"],
                  "A preparation failure preserves the cause and never suspends the app")
        }

        let start = ContinuousClock.now
        var time = start
        for cooperative in [true, false] {
            time = start
            events = []
            do {
                _ = try LauncherApplicationLaunch.run(script: "test", prepare: { check in
                    events.append("prepare")
                    time = start.advanced(by: .seconds(20))
                    if cooperative { try check() }
                    events.append("returned")
                }, launch: { _ in events.append("launch"); return 50 }, checkCancelled: {},
                   enable: { _, _, _ in events.append("enable") }, resume: { _ in events.append("resume") },
                   now: { time })
                preconditionFailure("Expired readiness must not issue a launch")
            } catch LauncherApplicationLaunch.ReadinessError.timedOut {
                check(events == (cooperative ? ["prepare"] : ["prepare", "returned"]),
                      "Deadline stops retries and rejects late native results")
            }
        }

        time = start
        events = []
        let jitPID = try LauncherApplicationLaunch.run(script: "test", prepare: { check in
            events.append("prepare")
            time = start.advanced(by: .seconds(19))
            try check()
            return "ready"
        }, launch: { suspended in
            time = start.advanced(by: .seconds(25))
            events.append(suspended ? "launch suspended" : "launch running"); return 46
        }, checkCancelled: {}, enable: { pid, script, ready in
            events.append("enable \(pid) \(script) \(ready)")
        }, resume: { _ in events.append("resume") }, now: { time })
        check(jitPID == 46 && events == ["prepare", "launch suspended", "enable 46 test ready"],
              "JIT uses the live readiness result once and its deadline does not cancel attach after launch")
        events = []
        let plainPID = try LauncherApplicationLaunch.run(script: nil as String?, prepare: { _ in events.append("prepare") }, launch: { suspended in
            events.append(suspended ? "launch suspended" : "launch running"); return 47
        }, checkCancelled: {}, enable: { _, _, _ in events.append("enable") }, resume: { _ in events.append("resume") })
        check(plainPID == 47 && events == ["launch running"], "Ordinary launch never suspends or enables JIT")

        print("\(count) launcher operation tests passed")
    }
}
