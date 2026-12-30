import Foundation

@main enum RemotePairingPortTests {
    private static func read(_ cache: RemotePairingPortCache) -> UInt16 {
        cache.resolve(address: "10.7.0.1", port: 49152)
    }

    static func main() {
        let never = RemotePairingPortCache { preconditionFailure("Unexpected discovery") }
        precondition(read(never) == 49152)
        print("PASS Main thread does not discover or block")

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            precondition(never.resolve(address: "127.0.0.1", port: 49152) == 49152)
            precondition(never.resolve(address: "10.7.0.1", port: 51234) == 51234)
            print("PASS Explicit addresses and ports are preserved")

            var now: TimeInterval = 100
            var calls = 0
            let cache = RemotePairingPortCache(uptime: { now }) {
                calls += 1
                return [UInt16(53000), nil, UInt16(0), UInt16(53001)][calls - 1]
            }
            DispatchQueue.concurrentPerform(iterations: 32) { _ in precondition(read(cache) == 53000) }
            precondition(calls == 1)
            now += 29
            precondition(read(cache) == 53000 && calls == 1)
            print("PASS Concurrent checks share a single lookup and a 30-second cache")
            now += 1
            precondition(read(cache) == 49152 && calls == 2)
            now += 4
            precondition(read(cache) == 49152 && calls == 2)
            now += 1
            precondition(read(cache) == 49152 && calls == 3)
            cache.invalidate()
            precondition(read(cache) == 53001 && calls == 4)
            print("PASS Missing or zero port falls back for five seconds, explicit invalidation forces lookup")

            let started = DispatchSemaphore(value: 0)
            let proceed = DispatchSemaphore(value: 0)
            var attempts = 0
            let stale = RemotePairingPortCache {
                attempts += 1
                if attempts > 1 { return 53002 }
                started.signal()
                proceed.wait()
                return 53003
            }
            DispatchQueue.global().async {
                started.wait()
                stale.invalidate()
                proceed.signal()
            }
            precondition(read(stale) == 49152)
            precondition(read(stale) == 53002 && attempts == 2)
            print("PASS Late result after network invalidation is discarded")

            let unblock = DispatchSemaphore(value: 0)
            let waiting = RemotePairingPortCache {
                unblock.wait()
                return 53003
            }
            let start = ProcessInfo.processInfo.systemUptime
            precondition(read(waiting) == 49152)
            unblock.signal()
            precondition(ProcessInfo.processInfo.systemUptime - start < 2)
            print("PASS Slow lookup does not block beyond its deadline")
        }
        precondition(done.wait(timeout: .now() + 10) == .success)
    }
}
