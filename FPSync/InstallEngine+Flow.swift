import Darwin
import Foundation
import IDevice

// Full install flow: pairing tunnel → device info → 3u step2 → ATC
// RequestingSync/ReadyForSync → AFC afsync.rq/.sig → 3u step3 → AFC write
// afsync.rs/.sig → FinishedSyncingMetadata → IPA repersonalize (for imported
// IPAs) → upload to /PublicStaging → InstallationProxy install.

private struct InstallFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct DeviceInfo {
    var udid: String?
    var productVersion: String?
    var productType: String?
    var buildVersion: String?
    var fairPlayCertificate: Data?
    var fairPlayDeviceType: UInt64?
    var keyTypeSupportVersion: UInt64?
}

extension InstallEngine {
    static func flowRun(configuration: Configuration, source: InstallSource,
                        cancelToken: CancelToken,
                        onEvent: @escaping (InstallEvent) -> Void) {
        var stage: InstallStage = .prepare
        var bundleID: String?
        var appName = source.displayName

        func log(_ line: String) { onEvent(.log(line)) }
        func stageEvent(_ next: InstallStage, _ message: String) {
            stage = next
            onEvent(.stage(next, message))
        }
        func checkCancelled() throws {
            if cancelToken.isCancelled {
                throw InstallFailure(message: L("已取消"))
            }
        }
        func finishFailure(_ error: Error) {
            let message = error.localizedDescription
            log(String(format: L("安装失败：%@"), String(message)))
            onEvent(.finished(InstallReport(appName: appName, bundleIdentifier: bundleID,
                                            installed: false, message: message)))
        }

        do {
            idevice_set_global_timeout(15)
            guard isValidIPv4(configuration.peerIP) else {
                throw InstallFailure(message: String(format: L("对端地址不是 IPv4：%@"), String(configuration.peerIP)))
            }
            // The whole flow dials the device's RPPairing/RSD service. iOS 17.3 and
            // earlier do not expose it (a TCP connect to the port is answered with
            // RST as soon as RPPairing is spoken), so fail fast instead of burning
            // minutes on timeouts.
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(
                OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)
            ) else {
                throw InstallFailure(message: L("设备安装需要 iOS 17.4 及以上：本流程依赖设备端的 RPPairing/RSD 服务，iOS 17.3 及更早版本没有提供该协议。"))
            }
            guard configuration.pairingKind == .rppairing else {
                throw InstallFailure(message: L("安装需要远程配对（或 iOS 27 无线配对）记录；传统 lockdown 配对不支持完整授权流程"))
            }

            var pairingFile: OpaquePointer? = nil
            let parseErr = configuration.pairingData.withUnsafeBytes { buf in
                rp_pairing_file_from_bytes(buf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                           UInt(configuration.pairingData.count), &pairingFile)
            }
            if let parseErr { throw ffiFailure(parseErr) }
            guard let pairingFile else { throw InstallFailure(message: L("配对文件句柄为空")) }
            defer { rp_pairing_file_free(pairingFile) }

            stageEvent(.prepare, L("正在建立配对隧道…"))
            log(String(format: L("配对方式=远程配对 peer=%@ remotePairingPort=%d"), String(configuration.peerIP), Int(configuration.remotePairingPort)))

            let portResolution = RemotePairingPortResolver.resolve(
                preferred: configuration.remotePairingPort,
                host: configuration.peerIP,
                timeout: 3)
            let effectivePort = portResolution.port
            log(String(format: L("配对端口解析：配置=%d 实际=%d 来源=%@ Wi-Fi=%@ 可达=%@"), Int(configuration.remotePairingPort), Int(effectivePort), String(portResolution.source), String(portResolution.hasWiFi ? L("已连接") : L("未连接")), String(portResolution.reachable ? L("是") : L("否"))))
            log(String(format: L("配对隧道候选：%@"), portResolution.candidates
                .map { "\($0.host):\($0.port)(\($0.source))" }
                .joined(separator: ", ")))

            var adapter: OpaquePointer? = nil
            var handshake: OpaquePointer? = nil
            var lastTunnelFailure: String?
            var lastEndpoint = portResolution.candidates[0]
            for endpoint in portResolution.candidates {
                lastEndpoint = endpoint
                log(String(format: L("配对隧道尝试 %@:%d（%@）"), endpoint.host, Int(endpoint.port), endpoint.source))
                for attempt in 1...2 {
                    try checkCancelled()
                    var newAdapter: OpaquePointer? = nil
                    var newHandshake: OpaquePointer? = nil
                    var tunnelErr: UnsafeMutablePointer<IdeviceFfiError>? = nil
                    withSockaddr(ip: endpoint.host, port: endpoint.port) { ptr, len in
                        tunnelErr = "3uFPSync".withCString { host in
                            tunnel_create_rppairing(ptr, len, host, pairingFile, nil, nil,
                                                    &newAdapter, &newHandshake)
                        }
                    }
                    if let tunnelErr {
                        lastTunnelFailure = AfcIO.describe(tunnelErr)
                        idevice_error_free(tunnelErr)
                        log(String(format: L("配对隧道连接失败（第 %d/2 次）：%@"), Int(attempt), String(lastTunnelFailure ?? "")))
                    } else if let newAdapter, let newHandshake {
                        adapter = newAdapter
                        handshake = newHandshake
                        break
                    } else {
                        lastTunnelFailure = L("配对隧道句柄为空")
                        log(String(format: L("配对隧道连接失败（第 %d/2 次）：句柄为空"), Int(attempt)))
                    }
                    if attempt < 2 { usleep(500_000) }
                }
                if adapter != nil, handshake != nil { break }
            }
            guard let adapter, let handshake else {
                let raw = lastTunnelFailure ?? L("未知错误")
                if !portResolution.hasWiFi {
                    throw InstallFailure(message: String(format: L("无法连接配对端口 %@:%d（%@）。当前未连接 Wi-Fi，iOS 在仅使用蜂窝数据时会关闭远程配对端口，请连接 Wi-Fi 后重试"), lastEndpoint.host, Int(lastEndpoint.port), String(raw)))
                }
                if !portResolution.reachable {
                    throw InstallFailure(message: String(format: L("无法连接配对端口 %@:%d（%@）。端口不可达，请确认内置回环或 LocalDevVPN 等外部回环已真正连通，并保持 Wi-Fi 连接"), lastEndpoint.host, Int(lastEndpoint.port), String(raw)))
                }
                throw InstallFailure(message: String(format: L("配对隧道连接失败（端口 %d，已重试 %d 次）：%@"), Int(lastEndpoint.port), Int(portResolution.candidates.count * 2), String(raw)))
            }
            defer {
                rsd_handshake_free(handshake)
                adapter_free(adapter)
            }
            let usedEndpoint = lastEndpoint
            UserDefaults.standard.set(Int(usedEndpoint.port), forKey: "effectiveRemotePairingPort")
            UserDefaults.standard.set(usedEndpoint.host, forKey: "effectivePeerHost")
            try checkCancelled()
            log(String(format: L("配对隧道与 RSD 握手已建立（%@:%d）"), usedEndpoint.host, Int(usedEndpoint.port)))
            onEvent(.progress(0.5))

            // Device info via RSD lockdown.
            stageEvent(.prepare, L("正在读取设备信息…"))
            let info = try readDeviceInfo(adapter: adapter, handshake: handshake, log: log)
            guard let udid = info.udid, !udid.isEmpty else {
                throw InstallFailure(message: L("没有读到设备 UDID"))
            }
            let fpCert = info.fairPlayCertificate ?? Data()
            let fpDeviceType = UInt32(info.fairPlayDeviceType ?? 0)
            let keyTypeSupport = UInt32(info.keyTypeSupportVersion ?? 0)
            log(String(format: L("设备：%@ iOS %@ UDID %@ FairPlay 证书 %d 字节 设备类型 %d KeyType %d"), String(info.productType ?? "?"), String(info.productVersion ?? "?"), String(ThreeUPack.maskedUDID(udid)), Int(fpCert.count), Int(fpDeviceType), Int(keyTypeSupport)))
            onEvent(.progress(1.0))
            try checkCancelled()

            // AFC connection is kept for auth files and IPA staging.
            var afc: OpaquePointer? = nil
            if let err = afc_client_connect_rsd(adapter, handshake, &afc) {
                throw ffiFailure(err)
            }
            guard let afc else { throw InstallFailure(message: L("AFC 句柄为空")) }
            defer { afc_client_free(afc) }

            // MARK: - Authorize
            let skipAuth = source != .reauthorize && configuration.skipAuthorization
            if skipAuth {
                stageEvent(.authorize, L("使用已保存的设备授权"))
                log(L("已授权，跳过 step2 / ATC / step3 在线认证"))
                onEvent(.progress(1.0))
                try checkCancelled()
            } else {
                try performAuthorization(adapter: adapter, handshake: handshake, afc: afc,
                                         udid: udid, fpCert: fpCert, fpDeviceType: fpDeviceType,
                                         keyTypeSupport: keyTypeSupport, cancelToken: cancelToken,
                                         announceProgress: true, stageEvent: stageEvent,
                                         log: log, onEvent: onEvent)
                try checkCancelled()
            }

            // MARK: - Reauthorize / Repackage
            if case .reauthorize = source {
                stageEvent(.finished, L("授权已重新写入"))
                log(L("重新授权完成（未安装任何应用）"))
                onEvent(.finished(InstallReport(appName: L("设备授权"), bundleIdentifier: nil,
                                                installed: true, message: L("设备授权已重新写入"))))
                return
            }

            stageEvent(.repackage, L("正在准备 IPA…"))
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("3uFPSync-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workDir) }

            let ipaToInstall: URL
            switch source {
            case .localDevVPN:
                guard let bundled = Bundle.main.url(forResource: bundledLocalDevVPNResource,
                                                    withExtension: "ipa") else {
                    throw InstallFailure(message: L("内置 LocalDevVPN IPA 缺失"))
                }
                ipaToInstall = bundled
                appName = "LocalDevVPN"
                bundleID = "com.jkcoxson.LocalDevVPN"
                let size = (try? bundled.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                log(String(format: L("使用内置 LocalDevVPN IPA（%d 字节，已针对 3u 授权重新个性化）"), Int(size)))
                onEvent(.progress(1.0))
            case .reauthorize:
                throw InstallFailure(message: L("重新授权流程不应进入 IPA 处理阶段"))
            case .ipaFile(let url):
                stageEvent(.repackage, L("正在读取 IPA 文件…"))
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let inputCopy = workDir.appendingPathComponent("input.ipa")
                try FileManager.default.copyItem(at: url, to: inputCopy)
                let output = workDir.appendingPathComponent("personalized.ipa")
                stageEvent(.repackage, L("正在检查并重新个性化 SINF…"))
                let result = try IPAPersonalizer.personalize(ipaURL: inputCopy,
                                                             outputURL: output,
                                                             sourceCredentialHex: configuration.sourceCredentialHex,
                                                             log: log)
                ipaToInstall = output
                appName = result.displayName ?? source.displayName
                bundleID = result.bundleIdentifier
                log(String(format: L("IPA 处理完成：SINF 修改 %d 个，跳过 %d 个（共 %d 个）"), Int(result.modifiedSINFs), Int(result.skippedSINFs), Int(result.totalSINFs)))
                onEvent(.progress(1.0))
            }
            try checkCancelled()

            // MARK: - Upload
            stageEvent(.upload, L("正在上传安装包…"))
            AfcIO.makeDirectory(client: afc, path: "/PublicStaging")
            // 固定文件名：先删掉上次异常退出可能留下的同名包，再上传。
            let remotePath = "/PublicStaging/fpsync-staging.ipa"
            AfcIO.remove(client: afc, path: remotePath)
            defer { AfcIO.remove(client: afc, path: remotePath) }

            let writeHandle = try AfcIO.openWrite(client: afc, path: remotePath)
            var closed = false
            defer { if !closed { AfcIO.close(handle: writeHandle) } }
            let fileHandle = try FileHandle(forReadingFrom: ipaToInstall)
            defer { try? fileHandle.close() }
            let total = (try? ipaToInstall.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            var sent = 0
            var lastLoggedMB = -1
            while true {
                try checkCancelled()
                let chunk = try fileHandle.read(upToCount: 512 * 1024) ?? Data()
                if chunk.isEmpty { break }
                try AfcIO.write(handle: writeHandle, data: chunk)
                sent += chunk.count
                if total > 0 {
                    onEvent(.progress(min(1, Double(sent) / Double(total))))
                }
                let mb = sent / (1024 * 1024)
                if mb != lastLoggedMB && mb % 4 == 0 {
                    lastLoggedMB = mb
                    log(String(format: L("已上传 %d MB / %d MB"), Int(mb), Int(max(1, total / (1024 * 1024)))))
                }
            }
            AfcIO.close(handle: writeHandle)
            closed = true
            log(String(format: L("上传完成：%d 字节 → %@"), Int(sent), String(remotePath)))
            onEvent(.progress(1.0))
            try checkCancelled()

            // MARK: - Install
            stageEvent(.install, L("正在安装…"))
            let ipaSizeBytes = (try? ipaToInstall.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let ipaSizeMB = Double(max(1, ipaSizeBytes)) / (1024 * 1024)
            let installTimeout = min(900, max(180, 180 + ipaSizeMB * 0.5))
            log(String(format: L("安装阶段超时 %d 秒（IPA %d MB）"), Int(installTimeout), Int(ipaSizeMB)))
            func runInstall() throws -> Bool {
                try installPackageRaw(adapter: adapter, handshake: handshake,
                                      remotePath: remotePath, bundleIdentifier: bundleID,
                                      timeout: installTimeout, cancelToken: cancelToken, log: log,
                                      onProgress: { onEvent(.progress($0)) })
            }
            var skipped = false
            do {
                skipped = try runInstall()
            } catch let failure as InstallFailure where skipAuth && isKeybagMismatch(failure.message) {
                log(L("安装提示 keybag 授权不匹配，回退完整授权同步后重试"))
                stageEvent(.install, L("授权失效，正在重新授权并重试…"))
                try performAuthorization(adapter: adapter, handshake: handshake, afc: afc,
                                         udid: udid, fpCert: fpCert, fpDeviceType: fpDeviceType,
                                         keyTypeSupport: keyTypeSupport, cancelToken: cancelToken,
                                         announceProgress: false, stageEvent: stageEvent,
                                         log: log, onEvent: onEvent)
                try checkCancelled()
                stageEvent(.install, L("正在安装…"))
                skipped = try runInstall()
            }
            if skipped {
                log(String(format: L("设备上已安装 %@，跳过重复安装"), String(appName)))
            } else {
                log(L("installd 安装完成"))
            }

            stageEvent(.finished, skipped ? L("已安装") : L("安装完成"))
            onEvent(.finished(InstallReport(appName: appName, bundleIdentifier: bundleID,
                                            installed: true,
                                            message: skipped
                                                ? String(format: L("%@ 已安装，已跳过重复安装"), appName)
                                                : String(format: L("%@ 已安装"), appName))))
        } catch {
            if !(error is InstallFailure) || (error as? InstallFailure)?.message != L("已取消") {
                log(String(format: L("阶段 %d 出错：%@"), Int(stage.rawValue), String(error.localizedDescription)))
            }
            finishFailure(error)
        }
    }

    // MARK: - Authorization

    /// Runs the 3u AirFair sync (step2 → ATC → step3 → FinishedSyncingMetadata)
    /// and writes the device keybag authorization. `announceProgress` is false
    /// when retrying from inside the install stage after a stale-keybag error.
    private static func performAuthorization(adapter: OpaquePointer, handshake: OpaquePointer,
                                             afc: OpaquePointer, udid: String,
                                             fpCert: Data, fpDeviceType: UInt32,
                                             keyTypeSupport: UInt32, cancelToken: CancelToken,
                                             announceProgress: Bool,
                                             stageEvent: (InstallStage, String) -> Void,
                                             log: @escaping (String) -> Void,
                                             onEvent: @escaping (InstallEvent) -> Void) throws {
        func checkCancelled() throws {
            if cancelToken.isCancelled { throw InstallFailure(message: L("已取消")) }
        }
        func progress(_ value: Double) {
            if announceProgress { onEvent(.progress(value)) }
        }
        if announceProgress { stageEvent(.authorize, L("正在向 3u 验证设备…")) }
        let threeU = ThreeUClient()
        let step2 = try threeU.step2(udid: udid, log: log)
        log(String(format: L("step2 通过：value=0x%08x Grappa %d 字节"), step2.value, step2.grappa.count))
        progress(0.25)
        try checkCancelled()

        guard let atcPort = rsdServicePort(handshake: handshake,
                                           name: "com.apple.atc.shim.remote", log: log) else {
            throw InstallFailure(message: L("RSD 没有公布 com.apple.atc.shim.remote"))
        }
        var atcStreamRaw: OpaquePointer? = nil
        if let err = adapter_connect(adapter, atcPort, &atcStreamRaw) {
            throw ffiFailure(err)
        }
        guard let atcStream = atcStreamRaw else { throw InstallFailure(message: L("ATC 流句柄为空")) }
        defer { if let atcStreamRaw { idevice_stream_free(atcStreamRaw) } }

        let atcConnection = AtcConnection(adapterStream: atcStream, log: log)
        let atcResult = AtcHandshake.run(connection: atcConnection, grappa: step2.grappa,
                                         timeout: 30, cancelToken: cancelToken,
                                         rsdCheckinLabel: "3uFPSync", log: log)
        let outcome: AtcHandshake.Outcome
        switch atcResult {
        case .success(let value): outcome = value
        case .failure(let failure): throw InstallFailure(message: failure.message)
        }
        guard let readyGrappa = outcome.readyGrappa, !readyGrappa.isEmpty else {
            throw InstallFailure(message: L("ReadyForSync 里没有 DeviceInfo.Grappa"))
        }
        log(String(format: L("ReadyForSync 完成，DeviceInfo.Grappa=%d 字节"), Int(readyGrappa.count)))
        progress(0.5)
        try checkCancelled()

        let rq = try AfcIO.readFile(client: afc, path: "/AirFair/sync/afsync.rq")
        let rqSig = try AfcIO.readFile(client: afc, path: "/AirFair/sync/afsync.rq.sig")
        log(String(format: L("读取 afsync.rq=%d 字节，afsync.rq.sig=%d 字节"), Int(rq.count), Int(rqSig.count)))
        progress(0.65)

        if announceProgress { stageEvent(.authorize, L("正在提交 step3 授权…")) }
        let step3 = try threeU.step3(deviceType: fpDeviceType, keyTypeSupport: keyTypeSupport,
                                     step2Value: step2.value, udid: udid,
                                     certificate: fpCert, readyGrappa: readyGrappa,
                                     rq: rq, rqSig: rqSig, log: log)
        if !step3.crcMatches { log(L("警告：step3 响应 CRC 不匹配（继续）")) }
        log(String(format: L("step3 通过：afsync.rs=%d 字节，afsync.rs.sig=%d 字节"), Int(step3.rs.count), Int(step3.rsSig.count)))
        progress(0.8)

        try AfcIO.writeFile(client: afc, path: "/AirFair/sync/afsync.rs", data: step3.rs)
        try AfcIO.writeFile(client: afc, path: "/AirFair/sync/afsync.rs.sig", data: step3.rsSig)
        log(L("已写入 /AirFair/sync/afsync.rs 与 .sig"))

        switch AtcHandshake.finishSync(connection: atcConnection, cancelToken: cancelToken, log: log) {
        case .success:
            log(L("FinishedSyncingMetadata 已发送"))
        case .failure(let failure):
            throw InstallFailure(message: failure.message)
        }
        log(L("授权同步完成") + (step3.numbers.isEmpty ? ""
            : "（auth numbers: \(String(decoding: step3.numbers, as: UTF8.self))）"))
        progress(1.0)
        onEvent(.authorized(udid: udid))
        idevice_stream_free(atcStream)
        atcStreamRaw = nil
    }

    private static func isKeybagMismatch(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("keybag") || lower.contains("matching key")
            || lower.contains("fairplay") || lower.contains("e8008018")
    }

    // MARK: - Raw InstallationProxy

    /// Own InstallationProxy client over the RSD shim so progress, errors and
    /// timeouts are visible (the FFI's blocking install hides all of them).
    /// Returns true when the app was already installed and installation was skipped.
    private static func installPackageRaw(adapter: OpaquePointer, handshake: OpaquePointer,
                                          remotePath: String, bundleIdentifier: String?,
                                          timeout: TimeInterval,
                                          cancelToken: CancelToken,
                                          log: @escaping (String) -> Void,
                                          onProgress: @escaping (Double) -> Void) throws -> Bool {
        let candidateNames = ["com.apple.mobile.installation_proxy.shim.remote",
                              "com.apple.mobile.installation_proxy"]
        var port: UInt16? = nil
        for name in candidateNames {
            if let found = silentRSDServicePort(handshake: handshake, name: name) {
                port = found
                log("RSD \(name) port=\(found)")
                break
            }
        }
        guard let port else { throw InstallFailure(message: L("RSD 没有公布 installation_proxy 服务")) }

        var streamRaw: OpaquePointer? = nil
        if let err = adapter_connect(adapter, port, &streamRaw) {
            throw ffiFailure(err)
        }
        guard let stream = streamRaw else { throw InstallFailure(message: L("InstallationProxy 流句柄为空")) }
        defer { idevice_stream_free(stream) }

        let connection = AtcConnection(adapterStream: stream, log: log)
        switch AtcHandshake.performRSDCheckin(connection: connection, label: "3uFPSync",
                                              cancelToken: cancelToken, timeout: 15, log: log) {
        case .failure(let failure):
            throw InstallFailure(message: failure.message)
        case .success:
            break
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let watchdog = ConnectionWatchdog(connection: connection, cancelToken: cancelToken,
                                          deadline: deadline)
        defer { watchdog.stop() }

        func readReply(deadline: TimeInterval) throws -> [String: Any] {
            while true {
                if cancelToken.isCancelled { throw InstallFailure(message: L("已取消")) }
                if ProcessInfo.processInfo.systemUptime >= deadline || connection.wasForceClosed {
                    throw InstallFailure(message: L("等待 installd 回复超时"))
                }
                switch connection.nextBigEndianFrame() {
                case .failure(let message):
                    if cancelToken.isCancelled { throw InstallFailure(message: L("已取消")) }
                    if ProcessInfo.processInfo.systemUptime >= deadline || connection.wasForceClosed {
                        throw InstallFailure(message: L("等待 installd 回复超时"))
                    }
                    throw InstallFailure(message: String(format: L("读取 installd 回复失败：%@"), String(message)))
                case .frame(let reply):
                    return reply
                }
            }
        }

        // Lookup first: avoid Install failing on an already-present bundle.
        var alreadyInstalled = false
        if let bundleID = bundleIdentifier, !bundleID.isEmpty {
            let lookup: [String: Any] = [
                "Command": "Lookup",
                "ClientOptions": [
                    "ApplicationType": "Any",
                    "BundleIDs": [bundleID],
                ],
            ]
            if let error = connection.sendBigEndianPlist(lookup) {
                log(String(format: L("发送 Lookup 失败（继续按未安装处理）：%@"), String(describing: error)))
            } else {
                do {
                    let reply = try readReply(deadline: deadline)
                    if let result = reply["LookupResult"] as? [String: Any],
                       let installed = result[bundleID] as? [String: Any] {
                        alreadyInstalled = true
                        let version = installed["CFBundleShortVersionString"] as? String ?? "?"
                        let path = installed["Path"] as? String ?? ""
                        log(String(format: L("设备已安装 %@ 版本 %@ %@"), String(bundleID), String(version), String(path)))
                    } else {
                        log(String(format: L("设备未安装 %@"), String(bundleID)))
                    }
                } catch {
                    log(String(format: L("Lookup 失败（继续按未安装处理）：%@"), String(error.localizedDescription)))
                }
            }
        }

        if alreadyInstalled {
            // Built-in LocalDevVPN: keep the existing installation untouched.
            if bundleIdentifier == "com.jkcoxson.LocalDevVPN" {
                onProgress(1)
                return true
            }
            log(String(format: L("改用 Upgrade 命令覆盖已安装的 %@"), String(bundleIdentifier ?? L("应用"))))
        }

        let command = alreadyInstalled ? "Upgrade" : "Install"
        let commandPlist: [String: Any] = [
            "Command": command,
            "ClientOptions": [String: Any](),
            "PackagePath": remotePath,
        ]
        if let error = connection.sendBigEndianPlist(commandPlist) {
            throw InstallFailure(message: String(format: L("发送 %@ 命令失败：%@"), String(command), String(describing: error)))
        }
        log(String(format: L("已发送 %@ 命令，等待 installd 返回…"), String(command)))

        while true {
            let reply: [String: Any]
            do {
                reply = try readReply(deadline: deadline)
            } catch {
                if ProcessInfo.processInfo.systemUptime >= deadline || connection.wasForceClosed {
                    throw InstallFailure(message: String(format: L("安装超时（%d 秒）"), Int(timeout)))
                }
                throw error
            }
            log("installd ← \(reply)")
            if let description = reply["ErrorDescription"] as? String {
                throw InstallFailure(message: String(format: L("安装失败：%@"), String(description)))
            }
            if let error = reply["Error"], !(error is NSNull) {
                let text = (reply["ErrorString"] as? String) ?? "\(error)"
                throw InstallFailure(message: String(format: L("安装失败：%@"), String(text)))
            }
            let status = reply["Status"] as? String
            if let percent = (reply["PercentComplete"] as? NSNumber)?.doubleValue {
                onProgress(min(1, max(0, percent / 100.0)))
            }
            if status == "Complete" {
                onProgress(1)
                return false
            }
        }
    }

    private static func silentRSDServicePort(handshake: OpaquePointer, name: String) -> UInt16? {
        var info: UnsafeMutablePointer<CRsdService>? = nil
        let err = name.withCString { rsd_get_service_info(handshake, $0, &info) }
        if let err {
            idevice_error_free(err)
            return nil
        }
        guard let info else { return nil }
        defer { rsd_free_service(info) }
        return info.pointee.port
    }

    // MARK: - Device info

    private static func readDeviceInfo(adapter: OpaquePointer, handshake: OpaquePointer,
                                       log: @escaping (String) -> Void) throws -> DeviceInfo {
        var client: OpaquePointer? = nil
        if let err = lockdownd_connect_rsd(adapter, handshake, &client) {
            throw ffiFailure(err)
        }
        guard let client else { throw InstallFailure(message: L("lockdown 句柄为空")) }
        defer { lockdownd_client_free(client) }

        var info = DeviceInfo()
        info.productVersion = lockdownString(client: client, key: "ProductVersion", domain: nil, log: log)
        info.udid = lockdownString(client: client, key: "UniqueDeviceID", domain: nil, log: log)
        info.productType = lockdownString(client: client, key: "ProductType", domain: nil, log: log)
        info.buildVersion = lockdownString(client: client, key: "BuildVersion", domain: nil, log: log)
        let domain = "com.apple.mobile.iTunes"
        info.fairPlayCertificate = lockdownData(client: client, key: "FairPlayCertificate",
                                                domain: domain, log: log)
        info.fairPlayDeviceType = lockdownUInt(client: client, key: "FairPlayDeviceType",
                                               domain: domain, log: log)
        info.keyTypeSupportVersion = lockdownUInt(client: client, key: "KeyTypeSupportVersion",
                                                  domain: domain, log: log)
        return info
    }

    private static func lockdownString(client: OpaquePointer, key: String, domain: String?,
                                       log: @escaping (String) -> Void) -> String? {
        var value: plist_t? = nil
        let err = fetchLockdownValue(client: client, key: key, domain: domain, value: &value)
        if let err { log(String(format: L("lockdownd_get_value %@ 失败：%@"), String(key), String(AfcIO.describe(err)))); idevice_error_free(err); return nil }
        guard let value else { return nil }
        defer { plist_free(value) }
        var stringPtr: UnsafeMutablePointer<CChar>? = nil
        plist_get_string_val(value, &stringPtr)
        guard let stringPtr else { return nil }
        let result = String(cString: stringPtr)
        plist_mem_free(stringPtr)
        return result
    }

    private static func lockdownData(client: OpaquePointer, key: String, domain: String?,
                                     log: @escaping (String) -> Void) -> Data? {
        var value: plist_t? = nil
        let err = fetchLockdownValue(client: client, key: key, domain: domain, value: &value)
        if let err { log(String(format: L("lockdownd_get_value %@ 失败：%@"), String(key), String(AfcIO.describe(err)))); idevice_error_free(err); return nil }
        guard let value else { return nil }
        defer { plist_free(value) }
        var dataPtr: UnsafeMutablePointer<CChar>? = nil
        var length: UInt64 = 0
        plist_get_data_val(value, &dataPtr, &length)
        guard let dataPtr else { return nil }
        let result = Data(bytes: dataPtr, count: Int(length))
        plist_mem_free(dataPtr)
        return result
    }

    private static func lockdownUInt(client: OpaquePointer, key: String, domain: String?,
                                     log: @escaping (String) -> Void) -> UInt64? {
        var value: plist_t? = nil
        let err = fetchLockdownValue(client: client, key: key, domain: domain, value: &value)
        if let err { log(String(format: L("lockdownd_get_value %@ 失败：%@"), String(key), String(AfcIO.describe(err)))); idevice_error_free(err); return nil }
        guard let value else { return nil }
        defer { plist_free(value) }
        var number: UInt64 = 0
        plist_get_uint_val(value, &number)
        return number
    }

    private static func fetchLockdownValue(client: OpaquePointer, key: String, domain: String?,
                                           value: inout plist_t?) -> UnsafeMutablePointer<IdeviceFfiError>? {
        key.withCString { keyPtr in
            if let domain {
                return domain.withCString { domainPtr in
                    lockdownd_get_value(client, keyPtr, domainPtr, &value)
                }
            }
            return lockdownd_get_value(client, keyPtr, nil, &value)
        }
    }

    // MARK: - FFI helpers

    static func isValidIPv4(_ ip: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, ip, &addr) == 1
    }

    private static func rsdServicePort(handshake: OpaquePointer, name: String,
                                       log: @escaping (String) -> Void) -> UInt16? {
        var info: UnsafeMutablePointer<CRsdService>? = nil
        let err = name.withCString { rsd_get_service_info(handshake, $0, &info) }
        if let err {
            log(String(format: L("rsd_get_service_info %@ 失败：%@"), String(name), String(AfcIO.describe(err))))
            idevice_error_free(err)
            return nil
        }
        guard let info else { return nil }
        defer { rsd_free_service(info) }
        log("RSD \(name) port=\(info.pointee.port) usesRemoteXPC=\(info.pointee.uses_remote_xpc)")
        return info.pointee.port
    }

    private static func ffiFailure(_ err: UnsafeMutablePointer<IdeviceFfiError>) -> InstallFailure {
        let detail = AfcIO.describe(err)
        idevice_error_free(err)
        return InstallFailure(message: detail)
    }

    private static func withSockaddr(ip: String, port: UInt16,
                                     _ body: (UnsafePointer<sockaddr>, socklen_t) -> Void) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &addr.sin_addr)
        withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}
