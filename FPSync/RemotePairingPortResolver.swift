import Darwin
import Foundation

/// Finds the port of this iPhone's `_remotepairing._tcp` listener.
///
/// The listener usually gets 49152, but iOS assigns whatever port is free when
/// it starts (and it moves after reboots / re-pairs). On mobile data only, iOS
/// also keeps the listener closed. SideInstaller solves this the same way:
/// probe the configured port, then resolve this iPhone's
/// `_remotepairing._tcp` Bonjour advertisement and use the advertised port.
enum RemotePairingPortResolver {
    struct Resolution {
        let port: UInt16
        let source: String
        let hasWiFi: Bool
        let reachable: Bool
    }

    static func resolve(preferred: UInt16, host: String, timeout: TimeInterval = 3) -> Resolution {
        let wifi = hasWiFiInterface()
        if tcpReachable(host: host, port: preferred, timeout: 0.8) {
            return Resolution(port: preferred, source: "configured", hasWiFi: wifi, reachable: true)
        }
        if let discovered = discoverOwnPort(timeout: timeout) {
            // The advertisement is authoritative: iOS picks a random port for the
            // RemotePairing listener. The TCP check is only a hint, because the
            // loopback path may be what is broken, not the port.
            let reachable = tcpReachable(host: host, port: discovered, timeout: 0.8)
            return Resolution(port: discovered, source: "bonjour", hasWiFi: wifi, reachable: reachable)
        }
        return Resolution(port: preferred, source: "unreachable", hasWiFi: wifi, reachable: false)
    }

    static func hasWiFiInterface() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            if let ip = numericHost(addr), !ip.hasPrefix("169.254.") {
                return true
            }
        }
        return false
    }

    static func ownIPv4Addresses() -> Set<String> {
        var result = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET),
                  let ip = numericHost(addr) else { continue }
            result.insert(ip)
        }
        return result
    }

    private static func numericHost(_ addr: UnsafePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard getnameinfo(addr, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
        else { return nil }
        return String(cString: host).split(separator: "%").first.map(String.init)
    }

    static func tcpReachable(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                connect(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&descriptor, 1, Int32(max(1, timeout * 1000)))
        guard ready > 0 else { return false }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
        return soError == 0
    }

    /// Browses `_remotepairing._tcp.` and resolves services until one belongs
    /// to an address this iPhone holds. Must be called off the main thread.
    static func discoverOwnPort(timeout: TimeInterval = 3) -> UInt16? {
        let own = ownIPv4Addresses()
        let finder = RemotePairingAdvertFinder(ownAddresses: own)
        DispatchQueue.main.async { finder.start() }
        let port = finder.wait(timeout: timeout)
        DispatchQueue.main.async { finder.stop() }
        return port
    }
}

private final class RemotePairingAdvertFinder: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let ownAddresses: Set<String>
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var foundPort: UInt16?
    private var signalled = false

    init(ownAddresses: Set<String>) {
        self.ownAddresses = ownAddresses
    }

    func start() {
        browser.delegate = self
        browser.schedule(in: .main, forMode: .common)
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.delegate = nil
        browser.stop()
        for service in services {
            service.delegate = nil
            service.stop()
        }
        services.removeAll()
    }

    func wait(timeout: TimeInterval) -> UInt16? {
        _ = semaphore.wait(timeout: .now() + timeout)
        lock.lock()
        defer { lock.unlock() }
        return foundPort
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 1.5)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        for data in sender.addresses ?? [] {
            guard let host = Self.host(from: data), ownAddresses.contains(host) else { continue }
            guard sender.port > 0, let port = UInt16(exactly: sender.port) else { continue }
            lock.lock()
            if !signalled {
                signalled = true
                foundPort = port
                semaphore.signal()
            }
            lock.unlock()
            return
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // Another service may still resolve to this iPhone.
    }

    private static func host(from data: Data) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = data.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return -1 }
            let sock = base.assumingMemoryBound(to: sockaddr.self)
            return getnameinfo(sock, socklen_t(data.count), &host,
                               socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        }
        guard result == 0 else { return nil }
        return String(cString: host).split(separator: "%").first.map(String.init)
    }
}
