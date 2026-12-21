import Darwin
import Foundation

/// Proves that `host:port` really reaches this iPhone's `lockdownd`, instead of
/// trusting a bare `connect()`.
///
/// Why a handshake is required:
/// - A bare TCP connect is a false positive behind any proxy VPN (sing-box,
///   Clash, Stash, Surge…). Their tun inbound accepts the SYN immediately and
///   only fails later while dialling upstream, so `connect()` returns 0 even
///   though nothing at 10.7.0.1 ever answers.
/// - Bare connect also misses the real loopback when the probed port happens to
///   be closed (the RemotePairing listener on 49152 only exists while remote
///   pairing is active), so a working LocalDevVPN loopback looked "down".
///
/// The lockdown `QueryType` request is answered by `lockdownd` before any
/// pairing/session is needed, so a valid framed plist reply is proof that the
/// packet landed on this device rather than in a proxy.
enum LockdownProbe {
    enum State: Equatable, Sendable {
        /// lockdownd answered a framed `QueryType` — the loopback really works.
        case reachable
        /// TCP connected, but nothing spoke lockdown: a proxy swallowed it.
        case intercepted
        /// The loopback reflection works (a closed port answered RST) but
        /// neither lockdown nor RemotePairing is listening here.
        case loopbackOnly
        /// TCP never connected and nothing proved the packet left the device.
        case unreachable
    }

    struct Outcome: Sendable {
        let state: State
        /// ASCII diagnostics, shown in the exported install log.
        let detail: String
    }

    static func probe(host: String, port: UInt16, timeout: TimeInterval = 0.8) -> Outcome {
        let target = "\(host):\(port)"
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return Outcome(state: .unreachable, detail: "socket() failed errno=\(errno)") }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            return Outcome(state: .unreachable, detail: "bad address \(host)")
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let connectResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                connect(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connectResult != 0 {
            guard errno == EINPROGRESS else {
                return Outcome(state: .unreachable, detail: "connect \(target) errno=\(errno)")
            }
            guard wait(fd: fd, events: Int16(POLLOUT), timeout: timeout) else {
                return Outcome(state: .unreachable, detail: "connect \(target) timeout \(ms(timeout))ms")
            }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0, soError == 0 else {
                return Outcome(state: .unreachable, detail: "connect \(target) so_error=\(soError)")
            }
        }

        guard writeAll(fd: fd, data: queryTypeRequest, timeout: timeout) else {
            return Outcome(state: .intercepted, detail: "connected \(target) but write failed")
        }
        guard let header = readExactly(fd: fd, count: 4, timeout: timeout) else {
            return Outcome(state: .intercepted, detail: "connected \(target) but no lockdown reply")
        }
        let size = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        guard size > 0, size < 1 << 20 else {
            return Outcome(state: .intercepted, detail: "connected \(target) but bad frame size \(size)")
        }
        guard let payload = readExactly(fd: fd, count: Int(size), timeout: timeout) else {
            return Outcome(state: .intercepted, detail: "connected \(target) but truncated reply")
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: payload, options: [], format: nil),
              let dictionary = plist as? [String: Any] else {
            return Outcome(state: .intercepted, detail: "connected \(target) but reply is not a plist")
        }
        let type = dictionary["Type"] as? String ?? "?"
        if let error = dictionary["Error"] as? String {
            // Still lockdownd: it answered, it just refused the request.
            return Outcome(state: .reachable, detail: "lockdown \(target) error=\(error)")
        }
        return Outcome(state: .reachable, detail: "lockdown \(target) type=\(type)")
    }

    // MARK: - Framing

    /// `<4-byte big-endian length><plist>`: exactly what `lockdownd` speaks.
    private static let queryTypeRequest: Data = {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Label</key><string>com.sociart.fpsync.probe</string><key>Request</key><string>QueryType</string></dict></plist>
        """
        var data = Data()
        var length = UInt32(xml.utf8.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(Data(xml.utf8))
        return data
    }()

    private static func ms(_ timeout: TimeInterval) -> Int {
        Int(max(1, timeout * 1000))
    }

    private static func wait(fd: Int32, events: Int16, timeout: TimeInterval) -> Bool {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        let milliseconds = Int32(ms(timeout))
        while true {
            let result = poll(&descriptor, 1, milliseconds)
            if result > 0 {
                if descriptor.revents & Int16(POLLNVAL) != 0 { return false }
                return descriptor.revents & events != 0
            }
            if result == 0 { return false }
            if errno == EINTR { continue }
            return false
        }
    }

    private static func writeAll(fd: Int32, data: Data, timeout: TimeInterval) -> Bool {
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            guard wait(fd: fd, events: Int16(POLLOUT), timeout: timeout) else { return false }
            let written = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
            return false
        }
        return true
    }

    private static func readExactly(fd: Int32, count: Int, timeout: TimeInterval) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: max(count, 1))
        while data.count < count {
            guard wait(fd: fd, events: Int16(POLLIN), timeout: timeout) else { return nil }
            let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, count - data.count)
            }
            if readCount > 0 {
                data.append(contentsOf: buffer[0..<readCount])
                continue
            }
            if readCount == 0 { return nil }
            if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
            return nil
        }
        return data
    }
}
