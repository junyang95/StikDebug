import Foundation
@_implementationOnly import idevice

// Exercise the real JITSession without a device. Tests supply a dummy tunnel,
// never invoke scripts or heartbeat, and simulate debugger responses in C.
enum StikJIT {
    struct Configuration {}
    struct RunningProcess { let pid: Int32; let name: String }
    struct Script {}
}
struct TXMPresence { let isPresent: Bool? }
struct DeviceTunnel {
    let adapter = OpaquePointer(bitPattern: 1)
    let handshake = OpaquePointer(bitPattern: 2)
    func free() { DeviceTunnelFactory.openTunnels -= 1 }
}
struct DeviceTunnelFactory {
    static var openTunnels = 0
    let pairingFilePath: String
    let configuration: StikJIT.Configuration
    var report: (String) -> Void = { _ in }
    func validatePairingFile() throws {}
    func makeTunnel(cancellationCheck: () throws -> Void = {}) throws -> DeviceTunnel {
        try cancellationCheck()
        Self.openTunnels += 1
        return DeviceTunnel()
    }
}
struct DebugHeartbeatSession {
    let pairingFilePath: String
    let configuration: StikJIT.Configuration
    let progress: (String) -> Void
    func start() throws { fatalError("Unexpected heartbeat") }
    func stop() {}
}
struct ScriptRunner {
    let targetPID: Int32
    let debugProxy: OpaquePointer
    let script: StikJIT.Script
    let txmPresence: TXMPresence
    let progress: (String) -> Void
    let cancellationCheck: () throws -> Void
    func run() throws { fatalError("Unexpected script") }
}

@_silgen_name("session_test_begin") private func begin(_ fault: UnsafePointer<CChar>)
@_silgen_name("session_test_end") private func end(_ commands: Int32, _ proxies: Int32)
@_silgen_name("session_test_error") private func testError(_ message: UnsafePointer<CChar>?) -> UnsafeMutablePointer<IdeviceFfiError>

@main enum JITSessionTests {
    static func main() throws {
        let session = JITSession(pairingFilePath: "", configuration: .init())
        let tests: [(fault: String, expected: String?, commands: Int32, proxies: Int32)] = [
            ("missing server", "Remote server was not returned", 0, 0),
            ("partial server", "failed to connect remote server — reset", 0, 0),
            ("missing proxy", "Failed to establish a debugserver connection to the target process.", 0, 1),
            ("partial proxy", "failed to connect debug proxy — reset", 0, 1),
            ("ack", nil, 3, 1),
            ("unsupported negotiation", nil, 3, 1),
            ("missing command", "Failed to create debugger command", 0, 1),
            ("command error", "debugserver command failed — reset", 2, 1),
            ("bad encoding", "Invalid UTF-8 in debugger response", 1, 1),
            ("success", nil, 3, 1)
        ]
        for test in tests {
            test.fault.withCString(begin)
            var logs: [String] = []
            do {
                try session.enableJIT(targetPID: 42, script: .init(), forceScript: false,
                                      txmPresence: .init(isPresent: false), progress: { logs.append($0) })
                precondition(test.expected == nil, "Accepted \(test.fault)")
                if test.fault == "ack" || test.fault == "unsupported negotiation" {
                    precondition(logs.contains { $0.contains("reset") }, "Missing negotiation failure log")
                }
            } catch StikJITError.device(let code, let subCode, let detail) {
                precondition(detail == test.expected, "Unexpected \(detail) for \(test.fault)")
                if detail.hasSuffix(" — reset") { precondition(code == 1 && subCode == 7) }
            } catch StikJITError.debugProxyUnavailable {
                precondition(test.fault == "missing proxy")
            }
            end(test.commands, test.proxies)
            precondition(DeviceTunnelFactory.openTunnels == 0)
            print("PASS debugger handles: \(test.fault)")
        }
        "processes".withCString(begin)
        let processes = try session.runningProcesses()
        precondition(processes.count == 1 && processes[0].name == "Fallback" && DeviceTunnelFactory.openTunnels == 0)
        end(0, 0)
        print("PASS invalid process name falls back to the executable")
        let cases: [([CChar]?, String)] = [
            (nil, "stage"), ([0], "stage"), ([-1, 0], "stage"),
            (Array("stage".utf8CString), "stage"), (Array("Socket(54)".utf8CString), "stage — Socket(54)")
        ]
        for (bytes, expected) in cases {
            let result = (bytes ?? []).withUnsafeBufferPointer {
                IdeviceFFI.consume(testError(bytes == nil ? nil : $0.baseAddress), fallback: "stage")
            }
            guard case .device(let code, let subCode, let detail) = result else { fatalError("Lost transport error") }
            precondition(code == 1 && subCode == 7)
            precondition(detail == expected)
            end(0, 0)
        }
        print("PASS nil, empty, malformed, repeated, and distinct FFI error details")
        print("\(tests.count + 1 + cases.count) JIT session tests passed")
    }
}
