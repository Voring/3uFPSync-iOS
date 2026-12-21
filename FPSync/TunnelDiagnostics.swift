import Foundation

/// Snapshot of everything that can make the loopback look broken, so a log
/// paste answers "is the reflection working", "is anything listening" and
/// "is the peer address right" without guesswork.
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

        let addresses = LocalInterfaces.summary()
        let hasUtun = LocalInterfaces.ipv4().contains { $0.name.hasPrefix("utun") }
        items.append(TunnelDiagnostic(title: "接口地址",
                                      value: addresses,
                                      level: hasUtun ? .info : .bad))

        // 1. Peer reachability, classified instead of boolean.
        let peer = "\(peerHost)"
        let control = TCPProbe.connect(host: peer, port: controlPort, timeout: 0.8)
        items.append(TunnelDiagnostic(title: "对照端口 \(peer):\(controlPort)（应 RST）",
                                      value: control.text,
                                      level: control == .refused ? .ok : .bad))

        let lockdownTCP = TCPProbe.connect(host: peer, port: lockdownPort, timeout: 0.8)
        items.append(TunnelDiagnostic(title: "lockdown TCP \(peer):\(lockdownPort)",
                                      value: lockdownTCP.text,
                                      level: lockdownTCP == .connected ? .ok : .bad))

        let lockdownHandshake = LockdownProbe.probe(host: peer, port: lockdownPort, timeout: 0.8)
        items.append(TunnelDiagnostic(title: "lockdown QueryType \(peer):\(lockdownPort)",
                                      value: "\(stateText(lockdownHandshake.state)) · \(lockdownHandshake.detail)",
                                      level: lockdownHandshake.state == .reachable ? .ok : .bad))

        let rsd = TCPProbe.connect(host: peer, port: remotePairingPort, timeout: 0.8)
        items.append(TunnelDiagnostic(title: "远程配对 TCP \(peer):\(remotePairingPort)",
                                      value: rsd.text,
                                      level: rsd == .connected ? .ok : .bad))

        // 2. Did the loopback make us land on ourselves at all?
        let loopback62078 = TCPProbe.connect(host: "127.0.0.1", port: lockdownPort, timeout: 0.5)
        items.append(TunnelDiagnostic(title: "本机 127.0.0.1:\(lockdownPort)",
                                      value: loopback62078.text,
                                      level: loopback62078 == .connected ? .ok : .warn))

        let loopbackRSD = TCPProbe.connect(host: "127.0.0.1", port: remotePairingPort, timeout: 0.5)
        items.append(TunnelDiagnostic(title: "本机 127.0.0.1:\(remotePairingPort)",
                                      value: loopbackRSD.text,
                                      level: loopbackRSD == .connected ? .ok : .warn))

        // 3. Does the RemotePairing service advertise itself at all?
        let discovered = RemotePairingPortResolver.discoverOwnPort(timeout: 2)
        items.append(TunnelDiagnostic(title: "Bonjour _remotepairing._tcp",
                                      value: discovered.map { "advertised port \($0)" } ?? "not advertised",
                                      level: discovered == nil ? .bad : .ok))

        // 4. Verdict.
        let reflectionWorks = control == .refused
        let serviceAnswers = lockdownHandshake.state == .reachable || rsd == .connected
        let verdict: (String, TunnelDiagnostic.Level)
        if serviceAnswers {
            verdict = ("回环可用，服务也在监听，安装应该能走下去。", .ok)
        } else if reflectionWorks {
            verdict = ("回环反射是通的（对照端口回了 RST），但 \(lockdownPort) 和 \(remotePairingPort) 都没有服务监听：多半是开发者模式没开，或该系统版本的远程配对服务没对本机开放。", .bad)
        } else if control == .connected {
            verdict = ("对端把连接吞了但从不回应，典型的代理类 VPN 接管 10.7.0.1 的表现。", .bad)
        } else {
            verdict = ("包根本没到本机：回环（LocalDevVPN / 内置回环）没有把 \(peerHost) 反射到这台设备。", .bad)
        }
        items.append(TunnelDiagnostic(title: "结论", value: verdict.0, level: verdict.1))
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
