import Foundation
import dnssd

/// The launcher connects to its own device via the VPN. Bonjour supplies only
/// the port; neither a discovered host nor an address on the LAN is ever used.
enum RemotePairingPortResolver {
    private static let cache = RemotePairingPortCache { LocalPairingService().findPort() }

    static func resolve(address: String, port: UInt16) -> UInt16 {
        cache.resolve(address: address, port: port)
    }

    static func invalidate() { cache.invalidate() }
}

final class RemotePairingPortCache: @unchecked Sendable {
    // All mutable state (including each entry's fields) is protected by lock.
    private final class Entry: @unchecked Sendable {
        let ready = DispatchGroup()
        var port: UInt16?
        var expires: TimeInterval = .infinity
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.stik.StikJIT.remote-pairing", qos: .userInitiated)
    private var entry: Entry?
    private let uptime: () -> TimeInterval
    private let discover: () -> UInt16?

    init(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         discover: @escaping () -> UInt16?) {
        self.uptime = uptime
        self.discover = discover
    }

    func invalidate() { lock.withLock { entry = nil } }

    func resolve(address: String, port: UInt16) -> UInt16 {
        guard address == "10.7.0.1", port == 49152 else { return port }
        // Many icons can request fresh tunnels concurrently. Share the lookup
        // across those requests and the TCP preflight, never the tunnel itself.
        let current: Entry? = lock.withLock {
            if let entry, entry.expires > uptime() { return entry }
            guard !Thread.isMainThread else { return nil }
            let next = Entry()
            entry = next
            next.ready.enter()
            queue.async { [self] in
                defer { next.ready.leave() }
                let result = discover()
                lock.withLock {
                    guard entry === next else { return }
                    if let result, result > 0 { next.port = result }
                    next.expires = uptime() + (next.port == nil ? 5 : 30)
                }
            }
            return next
        }
        guard let current else { return port }
        if !Thread.isMainThread {
            guard current.ready.wait(timeout: .now() + 0.8) == .success else { return port }
        }
        return lock.withLock { entry === current ? current.port ?? port : port }
    }
}

/// DNS-SD's LocalOnly scope searches services registered on this device.
/// Resolve the SRV record without opening a probe socket to the Bonjour host.
private final class LocalPairingService {
    private var service: (name: String, type: String, domain: String)?
    private var port: UInt16?

    func findPort() -> UInt16? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.75
        // Both callbacks run synchronously inside DNSServiceProcessResult.
        // The refs are deallocated before this context goes out of scope.
        let context = Unmanaged.passUnretained(self).toOpaque()
        var browse: DNSServiceRef?
        let status = DNSServiceBrowse(&browse, 0, kDNSServiceInterfaceIndexLocalOnly,
                                      "_remotepairing._tcp", "local.", { _, flags, _, error, name, type, domain, context in
            guard error == 0, flags & UInt32(kDNSServiceFlagsAdd) != 0,
                  let name, let type, let domain, let context else { return }
            let worker = Unmanaged<LocalPairingService>.fromOpaque(context).takeUnretainedValue()
            worker.service = (String(cString: name), String(cString: type), String(cString: domain))
        }, context)
        guard status == 0, let browse else { return nil }
        defer { DNSServiceRefDeallocate(browse) }
        guard receive(browse, until: deadline), let service else { return nil }

        var resolve: DNSServiceRef?
        let result = DNSServiceResolve(&resolve, 0, kDNSServiceInterfaceIndexLocalOnly, service.name,
                                       service.type, service.domain, { _, _, _, error, _, _, port, _, _, context in
            guard error == 0, let context else { return }
            let worker = Unmanaged<LocalPairingService>.fromOpaque(context).takeUnretainedValue()
            worker.port = UInt16(bigEndian: port)
        }, context)
        guard result == 0, let resolve else { return nil }
        defer { DNSServiceRefDeallocate(resolve) }
        guard receive(resolve, until: deadline) else { return nil }
        return port
    }

    private func receive(_ ref: DNSServiceRef, until deadline: TimeInterval) -> Bool {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        var fd = pollfd(fd: DNSServiceRefSockFD(ref), events: Int16(POLLIN), revents: 0)
        guard remaining > 0, fd.fd >= 0, poll(&fd, 1, Int32(remaining * 1_000)) > 0,
              fd.revents & Int16(POLLIN) != 0 else { return false }
        return DNSServiceProcessResult(ref) == 0
    }
}
