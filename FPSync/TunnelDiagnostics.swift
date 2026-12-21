import Foundation

/// Snapshot of everything that can make the loopback look broken, so a log
/// paste answers "is the packet even routed into the tunnel", "is the
/// reflection working", "is anything listening" and "is the port right"
/// without guesswork.
struct TunnelDiagnostic: Identifiable, Sendable {
    enum Level: Sendable {
        case ok
        case warn
        case bad
        case info
    }

    let id = UUID()
    let title: String
    let value: String
    let level: Level
}

enum TunnelDiagnostics {
    /// Port nobody listens on. Through a working loopback it answers RST, which
    /// proves packets really reach this device; through a proxy it either
    /// "connects" or times out.
    static let controlPort: UInt16 = 65432

    static func run(peerHost: String,
                    lockdownPort: UInt16,
                    remotePairingPort: UInt16) -> [TunnelDiagnostic] {
        var items: [TunnelDiagnostic] = []
        let peer = peerHost
        let peerIsLoopback = peer == "127.0.0.1" || peer == "localhost"

        // 0. Interfaces, read from sockaddr_in (not sockaddr) this time.
        let addresses = LocalInterfaces.ipv4()
        let utun = addresses.filter { $0.name.hasPrefix("utun") }
        items.append(TunnelDiagnostic(
            title: "接口地址",
            value: addresses.map { "\($0.name)=\($0.address)" }.joined(separator: " ") + (addresses.isEmpty ? "none" : ""),
            level: utun.isEmpty ? .bad : .info))

        // 1. Does the routing table put 10.7.0.1 inside the tunnel at all?
        let outbound = OutboundRoute.sourceAddress(to: peer)
        let outboundName = OutboundRoute.interfaceName(for: outbound)
        let inTunnel = outboundName?.hasPrefix("utun") ?? false
        items.append(TunnelDiagnostic(
            title: "发往 \(peer) 的出口",
            value: "\(outbound ?? "none") (\(outboundName ?? "unknown"))",
            level: peerIsLoopback || inTunnel ? .ok : .bad))

        // 2. Remote pairing listener may be on a random port; find it first.
        let discovered = RemotePairingPortResolver.discoverOwnPort(timeout: 2)
        items.append(TunnelDiagnostic(
            title: "Bonjour _remotepairing._tcp",
            value: discovered.map { "advertised port \($0)" } ?? "not advertised",
            level: discovered == nil ? .bad : .ok))

        // 3. Reflection proof: a closed port must answer RST.
        let control = TCPProbe.connect(host: peer, port: controlPort, timeout: 0.8)
        items.append(TunnelDiagnostic(
            title: "对照端口 \(peer):\(controlPort)（应 RST）",
            value: control.text,
            level: control == .refused ? .ok : .bad))

        // 4. Lockdown: raw TCP, then a real QueryType handshake.
        let lockdownTCP = TCPProbe.connect(host: peer, port: lockdownPort, timeout: 0.8)
        items.append(TunnelDiagnostic(
            title: "lockdown TCP \(peer):\(lockdownPort)",
            value: lockdownTCP.text,
            level: lockdownTCP == .connected ? .ok : .bad))

        let handshake = LockdownProbe.probe(host: peer, port: lockdownPort, timeout: 0.8)
        items.append(TunnelDiagnostic(
            title: "lockdown QueryType \(peer):\(lockdownPort)",
            value: "\(stateText(handshake.state)) · \(handshake.detail)",
            level: handshake.state == .reachable ? .ok : .bad))

        // 5. Remote pairing: configured port and the advertised one.
        let configured = TCPProbe.connect(host: peer, port: remotePairingPort, timeout: 0.8)
        items.append(TunnelDiagnostic(
            title: "远程配对 TCP \(peer):\(remotePairingPort)（配置）",
            value: configured.text,
            level: configured == .connected ? .ok : .bad))

        var discoveredResult: TCPProbeResult?
        if let discovered, discovered != remotePairingPort {
            let result = TCPProbe.connect(host: peer, port: discovered, timeout: 0.8)
            discoveredResult = result
            items.append(TunnelDiagnostic(
                title: "远程配对 TCP \(peer):\(discovered)（广播）",
                value: result.text,
                level: result == .connected ? .ok : .bad))
        }

        // 6. Localhost, bypassing the tunnel: is the service bound loosely
        //    enough to answer on this device at all?
        let localLockdown = TCPProbe.connect(host: "127.0.0.1", port: lockdownPort, timeout: 0.5)
        items.append(TunnelDiagnostic(
            title: "本机 127.0.0.1:\(lockdownPort)",
            value: localLockdown.text,
            level: localLockdown == .connected ? .ok : .warn))

        let localRSD = TCPProbe.connect(host: "127.0.0.1", port: discovered ?? remotePairingPort, timeout: 0.5)
        items.append(TunnelDiagnostic(
            title: "本机 127.0.0.1:\(discovered ?? remotePairingPort)",
            value: localRSD.text,
            level: localRSD == .connected ? .ok : .warn))

        // 7. Verdict.
        let serviceAnswers = handshake.state == .reachable
            || configured == .connected
            || discoveredResult == .connected
        let swallowed = control == .connected || lockdownTCP == .connected

        let verdict: (String, TunnelDiagnostic.Level)
        if serviceAnswers {
            verdict = ("回环可用，服务也在监听，安装应该能走下去。", .ok)
        } else if localRSD == .connected {
            verdict = ("本机 127.0.0.1:\(discovered ?? remotePairingPort) 只是 TCP 能连，一开口就被 RST：那个端口上的服务不讲 RPPairing 协议。iOS 17.3 及更早没有提供该服务，安装流程在这类系统上无法进行。", .bad)
        } else if !peerIsLoopback, !inTunnel {
            verdict = ("发往 \(peer) 的包从 \(outboundName ?? "未知接口") 出去了，没进隧道：回环 App 的 \(peer)/32 路由没生效，所以连接必然超时。先确认回环 App 里显示已连接，再试「内置回环」。", .bad)
        } else if control == .refused {
            verdict = ("回环反射是通的（对照端口回了 RST），但 \(lockdownPort) 和 \(discovered ?? remotePairingPort) 都没有服务监听。", .bad)
        } else if swallowed {
            verdict = ("对端把连接吞了但从不回应，典型的代理类 VPN 接管 \(peer) 的表现。", .bad)
        } else {
            verdict = ("包进了隧道但没有回来：回环扩展把 10.7.0.1 反射到本机这一步没成功，或反射回来的包被系统丢掉了。", .bad)
        }
        items.append(TunnelDiagnostic(title: "结论", value: verdict.0, level: verdict.1))

        // 8. The advert port is worth calling out: the install flow defaults to
        //    49152, which is only right while iOS keeps handing out that port.
        if let discovered, discovered != remotePairingPort, configured != .connected {
            items.append(TunnelDiagnostic(
                title: "端口提示",
                value: "远程配对实际广播在 \(discovered)，配置里写的是 \(remotePairingPort)。回环恢复后 App 会自动用广播端口，也可以在设置里手动改成 \(discovered) 试试。",
                level: .info))
        }

        return items
    }

    static func text(peerHost: String, lockdownPort: UInt16, remotePairingPort: UInt16) -> String {
        let items = run(peerHost: peerHost, lockdownPort: lockdownPort, remotePairingPort: remotePairingPort)
        return items.map { "\($0.title): \($0.value)" }.joined(separator: "\n")
    }

    private static func stateText(_ state: LockdownProbe.State) -> String {
        switch state {
        case .reachable: return "reachable"
        case .loopbackOnly: return "loopback only"
        case .intercepted: return "intercepted"
        case .unreachable: return "unreachable"
        }
    }
}
