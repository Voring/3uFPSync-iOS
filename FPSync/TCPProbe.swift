import Darwin
import Foundation

/// One non-blocking TCP connect, classified.
///
/// The classification matters more than the boolean: through a working
/// loopback a closed port answers RST (`.refused`), while a proxy tun accepts
/// the SYN and then hangs (`.connected` but silent) and a missing reflection
/// drops the packet (`.timedOut`).
enum TCPProbeResult: Equatable, Sendable {
    case connected
    case refused
    case timedOut
    case unreachable
    case failed(Int32)

    var text: String {
        switch self {
        case .connected: return "connected"
        case .refused: return "refused (RST)"
        case .timedOut: return "timeout"
        case .unreachable: return "unreachable"
        case .failed(let code): return "error \(code)"
        }
    }
}

enum TCPProbe {
    static func connect(host: String, port: UInt16, timeout: TimeInterval = 0.8) -> TCPProbeResult {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failed(errno) }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return .unreachable }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                Darwin.connect(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return .connected }
        if errno != EINPROGRESS {
            switch errno {
            case ECONNREFUSED: return .refused
            case ETIMEDOUT: return .timedOut
            case EHOSTUNREACH, ENETUNREACH: return .unreachable
            default: return .failed(errno)
            }
        }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let selected = poll(&descriptor, 1, Int32(max(1, timeout * 1000)))
        guard selected > 0 else { return .timedOut }

        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0 else { return .failed(errno) }
        switch soError {
        case 0: return .connected
        case ECONNREFUSED: return .refused
        case ETIMEDOUT: return .timedOut
        case EHOSTUNREACH, ENETUNREACH: return .unreachable
        default: return .failed(soError)
        }
    }
}

/// IPv4 addresses this device currently holds, per interface.
enum LocalInterfaces {
    static func ipv4() -> [(name: String, address: String)] {
        var result: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let raw = current.pointee.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            // sockaddr starts with sa_len/sa_family/sin_port: the address is at
            // offset 4, so the buffer has to be read as sockaddr_in.
            var addr = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else { continue }
            result.append((String(cString: current.pointee.ifa_name), String(cString: buffer)))
        }
        return result
    }

    static func summary() -> String {
        let addresses = ipv4()
        let interesting = addresses.filter { $0.name.hasPrefix("utun") || $0.name.hasPrefix("en") || $0.name == "lo0" }
        guard !interesting.isEmpty else { return "none" }
        return interesting.map { "\($0.name)=\($0.address)" }.joined(separator: " ")
    }
}

/// Which local address a packet to `host` would leave from — i.e. which
/// interface the system's routing table picked.
///
/// A UDP `connect()` sends nothing but fills in the route, so this answers
/// "did 10.7.0.1 actually go into the tunnel, or out over Wi-Fi?" without
/// touching the network.
enum OutboundRoute {
    static func sourceAddress(to host: String, port: UInt16 = 9) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }

        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                Darwin.connect(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { return nil }

        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let read = withUnsafeMutablePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                getsockname(fd, sock, &length)
            }
        }
        guard read == 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }

    static func interfaceName(for address: String?) -> String? {
        guard let address else { return nil }
        return LocalInterfaces.ipv4().first { $0.address == address }?.name
    }
}
