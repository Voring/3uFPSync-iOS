import Darwin
import Foundation
import NetworkExtension
import SwiftUI

/// Drives the embedded loopback tunnel (`FPSyncTunnel.appex`).
///
/// The extension reflects 10.7.0.1 back to this device, so the probe's
/// lockdown/ATC steps can run without LocalDevVPN or any other external
/// loopback app. Saving the VPN configuration makes iOS ask for permission the
/// first time; signing must include the Network Extension entitlement.
@MainActor
final class LoopbackTunnel: ObservableObject {
    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var lastError: String?
    /// Result of the last lockdown handshake against the peer address.
    ///
    /// A bare TCP connect is not enough: proxy VPNs accept the SYN inside their
    /// tun and never reach 10.7.0.1, while a closed RemotePairing port made a
    /// working LocalDevVPN loopback look down. See `LockdownProbe`.
    @Published private(set) var probeOutcome = LockdownProbe.Outcome(state: .unreachable,
                                                                   detail: "not probed yet")
    /// True when the peer address is really this device, no matter whether the
    /// tunnel is the built-in extension or an external loopback app.
    var tunnelReachable: Bool {
        probeOutcome.state == .reachable || probeOutcome.state == .loopbackOnly
    }
    /// True when the RemotePairing listener answers on loopback itself, so no
    /// loopback VPN is needed at all.
    var isDirect: Bool { probeOutcome.detail.hasPrefix("local RSD") }
    @Published private(set) var isProbing = false

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    private var monitorTimer: Timer?
    private var probeGeneration = 0

    var isAvailable: Bool { extensionBundleURL != nil }
    var isConnected: Bool { status == .connected }
    var isBusy: Bool {
        status == .connecting || status == .reasserting || status == .disconnecting
    }
    var isOn: Bool {
        status == .connected || status == .connecting || status == .reasserting
    }
    var isTunnelConnected: Bool { tunnelReachable }

    var tunnelStatusTitle: String {
        if isDirect { return L("本机直连可用") }
        switch probeOutcome.state {
        case .reachable: return L("隧道已连接")
        case .loopbackOnly: return L("隧道已连接 · 服务未就绪")
        case .intercepted: return L("隧道被代理接管")
        case .unreachable:
            return isProbing || isBusy ? L("隧道检测中…") : L("隧道未连接")
        }
    }

    var tunnelStatusSymbol: String {
        switch probeOutcome.state {
        case .reachable: return "checkmark.circle.fill"
        case .loopbackOnly: return "exclamationmark.circle.fill"
        case .intercepted: return "exclamationmark.triangle.fill"
        case .unreachable: return isProbing || isBusy ? "arrow.triangle.2.circlepath" : "circle"
        }
    }

    var tunnelStatusTint: Color {
        switch probeOutcome.state {
        case .reachable: return Theme.accent
        case .loopbackOnly: return Theme.warning
        case .intercepted: return Theme.warning
        case .unreachable: return Color.secondary
        }
    }

    /// Shown under the status chips when TCP connects but lockdown never
    /// answers, which is what a proxy VPN looks like from here.
    var tunnelHint: String? {
        if isDirect {
            return L("回环没有把 10.7.0.1 反射过来，但本机的远程配对端口可以直接连：安装会自动走 127.0.0.1，不再依赖回环。")
        }
        switch probeOutcome.state {
        case .intercepted:
            return L("检测到 10.7.0.1 被代理 App 接管：TCP 能连上，但 lockdown 没有回应。安装前请先关闭代理，或让代理把 10.7.0.0/8 设为直连。")
        case .loopbackOnly:
            return L("回环本身是通的，但远程配对端口没有监听：通常是没开开发者模式，或该系统版本没有把该服务对本机开放。到「设置 → 隧道诊断」看细节。")
        case .reachable, .unreachable:
            return nil
        }
    }

    var statusTitle: String {
        switch status {
        case .connected: return L("已连接")
        case .connecting: return L("正在连接")
        case .reasserting: return L("正在重连")
        case .disconnecting: return L("正在断开")
        case .disconnected: return L("未开启")
        case .invalid: return isAvailable ? L("未配置") : L("没有扩展")
        @unknown default: return L("未知")
        }
    }

    var statusSymbol: String {
        switch status {
        case .connected: return "checkmark.circle.fill"
        case .connecting, .reasserting: return "arrow.triangle.2.circlepath"
        case .disconnecting: return "minus.circle"
        case .disconnected: return "circle"
        case .invalid: return "exclamationmark.circle"
        @unknown default: return "circle"
        }
    }

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self else { return }
                if let connection = note.object as? NEVPNConnection,
                   let manager = self.manager,
                   connection !== manager.connection {
                    return
                }
                self.status = self.manager?.connection.status ?? .invalid
                self.probeTunnel()
            }
        }
    }

    deinit {
        monitorTimer?.invalidate()
    }

    /// Starts periodic tunnel probing. Safe to call repeatedly.
    func startMonitoring() {
        refresh()
        probeTunnel()
        guard monitorTimer == nil else { return }
        let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.probeTunnel() }
        }
        RunLoop.main.add(timer, forMode: .common)
        monitorTimer = timer
    }

    /// Probes the peer's RemotePairing port (the install flow's entry point) and
    /// validates the loopback with a control port that must answer RST.
    ///
    /// A bare TCP connect alone cannot be trusted: proxy VPNs accept the SYN in
    /// their tun, so the control port is what tells a proxy apart from a real
    /// loopback. The advertised port is preferred over the configured one,
    /// because iOS hands RemotePairing a random port after a reboot.
    func probeTunnel() {
        let defaults = UserDefaults.standard
        let rawIP = (defaults.string(forKey: "peerIP") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let host = rawIP.isEmpty ? TunnelConstants.defaultPeerIP.replacingOccurrences(of: "/32", with: "") : rawIP
        let rawPort = (defaults.string(forKey: "remotePairingPort") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let configured = UInt16(rawPort) ?? 49152
        let resolved = UInt16(defaults.integer(forKey: "effectiveRemotePairingPort"))
        let port = resolved > 0 ? resolved : configured
        probeGeneration += 1
        let generation = probeGeneration
        isProbing = true
        Task.detached(priority: .utility) { [weak self] in
            var outcome = Self.evaluate(host: host, rsdPort: port)
            // Nothing cached yet: ask Bonjour for the port iOS handed to the
            // RemotePairing listener this boot, then probe it.
            if outcome.state == .unreachable, defaults.integer(forKey: "effectiveRemotePairingPort") == 0 {
                let resolution = RemotePairingPortResolver.resolve(preferred: configured, host: host, timeout: 2)
                if resolution.port != port {
                    UserDefaults.standard.set(Int(resolution.port), forKey: "effectiveRemotePairingPort")
                    outcome = Self.evaluate(host: host, rsdPort: resolution.port)
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.probeGeneration == generation else { return }
                self.isProbing = false
                self.probeOutcome = outcome
            }
        }
    }

    /// Probes the RemotePairing port — the one the install flow actually dials —
    /// plus a port nobody listens on, which answers RST through a working
    /// reflection and therefore separates "packet never came back" from
    /// "reflection fine, service missing".
    nonisolated private static func evaluate(host: String, rsdPort: UInt16) -> LockdownProbe.Outcome {
        // The RemotePairing listener answers on loopback even when the sandbox
        // denies lockdown (127.0.0.1:62078 → EPERM). That path needs no VPN, so
        // it wins over everything else.
        if host != RemotePairingPortResolver.localHost,
           TCPProbe.connect(host: RemotePairingPortResolver.localHost, port: rsdPort, timeout: 0.5) == .connected {
            return LockdownProbe.Outcome(state: .reachable,
                                         detail: "local RSD \(RemotePairingPortResolver.localHost):\(rsdPort) connected")
        }
        let control = TCPProbe.connect(host: host, port: TunnelDiagnostics.controlPort, timeout: 0.5)
        if control == .connected {
            return LockdownProbe.Outcome(state: .intercepted,
                                         detail: "control port accepted but silent")
        }
        let rsd = TCPProbe.connect(host: host, port: rsdPort, timeout: 0.8)
        if rsd == .connected {
            return LockdownProbe.Outcome(state: .reachable, detail: "RSD \(host):\(rsdPort) connected")
        }
        if control == .refused {
            return LockdownProbe.Outcome(state: .loopbackOnly,
                                         detail: "RSD \(rsd.text); control port RST")
        }
        return LockdownProbe.Outcome(state: .unreachable,
                                     detail: "RSD \(rsd.text); control \(control.text)")
    }

    private var extensionBundleURL: URL? {
        let url = Bundle.main.builtInPlugInsURL?
            .appendingPathComponent(TunnelConstants.extensionBundleName)
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private var providerBundleID: String {
        if let url = extensionBundleURL, let bundle = Bundle(url: url),
           let identifier = bundle.bundleIdentifier {
            return identifier
        }
        return TunnelConstants.providerBundleID
    }

    /// Pick up an existing VPN configuration without creating one.
    func refresh() {
        guard isAvailable else {
            status = .invalid
            return
        }
        Task { @MainActor in
            do {
                let all = try await NETunnelProviderManager.loadAllFromPreferences()
                let id = providerBundleID
                guard let found = all.first(where: {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == id
                }) else {
                    manager = nil
                    status = .invalid
                    return
                }
                manager = found
                status = found.connection.status
            } catch {
                lastError = describe(error)
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard isAvailable, !isBusy, status != .connected else { return }
        lastError = nil
        Task { @MainActor in
            do {
                let manager = try await configuredManager()
                if manager.connection.status == .connected { return }
                try manager.connection.startVPNTunnel()
            } catch {
                lastError = describe(error)
                status = manager?.connection.status ?? .invalid
            }
        }
    }

    func stop() {
        lastError = nil
        manager?.connection.stopVPNTunnel()
        if manager == nil { status = .disconnected }
    }

    private func configuredManager() async throws -> NETunnelProviderManager {
        let id = providerBundleID
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        let manager = all.first(where: {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == id
        }) ?? NETunnelProviderManager()

        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = id
        let rawPeer = (UserDefaults.standard.string(forKey: "peerIP") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let peerCIDR: String
        let serverAddress: String
        if !rawPeer.isEmpty, InstallEngine.isValidIPv4(rawPeer) {
            peerCIDR = rawPeer + "/32"
            serverAddress = rawPeer
        } else {
            peerCIDR = TunnelConstants.defaultPeerIP
            serverAddress = "10.7.0.1"
        }
        proto.serverAddress = serverAddress
        proto.providerConfiguration = [
            TunnelConstants.ifaceIPConfigurationKey: TunnelConstants.defaultIfaceIP,
            TunnelConstants.peerIPConfigurationKey: peerCIDR,
        ]
        manager.protocolConfiguration = proto
        manager.localizedDescription = TunnelConstants.configurationName
        manager.isEnabled = true

        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        self.manager = manager
        status = manager.connection.status
        return manager
    }

    private func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NEVPNErrorDomain {
            switch ns.code {
            case NEVPNError.configurationDisabled.rawValue:
                return L("VPN 配置被系统停用，先关掉其他 VPN 再试")
            case NEVPNError.configurationInvalid.rawValue:
                return L("VPN 配置无效，重试会重新写入配置")
            case NEVPNError.configurationStale.rawValue:
                return L("VPN 配置已过期，重试一次")
            case NEVPNError.connectionFailed.rawValue:
                return L("隧道启动失败，确认签名包含 Network Extension 权限")
            default:
                return String(format: L("VPN 错误（%d）"), ns.code)
            }
        }
        return error.localizedDescription
    }
}
