import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var model: InstallViewModel
    @Binding var selectedTab: AppTab
    @AppStorage("peerIP") private var peerIP = "10.7.0.1"
    @AppStorage("lockdownPort") private var lockdownPort = "62078"
    @AppStorage("remotePairingPort") private var remotePairingPort = "49152"
    @AppStorage("appLanguage") private var appLanguage = "system"
    @State private var sourceCredential = ""
    @State private var showPairingImporter = false
    @State private var showClearConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                aboutSection
                languageSection
                credentialSection
                pairingSection
                authorizationSection
                loopbackSection
                diagnosticsSection
                connectionSection
                logSection
            }
            .navigationTitle(L("设置"))
            .navigationBarTitleDisplayMode(.large)
            .sheet(isPresented: $showPairingImporter) {
                DocumentPickerView(types: [.propertyList, .xml, .data],
                                   allowsMultipleSelection: false,
                                   asCopy: true,
                                   onPick: { urls in
                                       showPairingImporter = false
                                       if let url = urls.first { model.importPairing(from: url) }
                                   },
                                   onCancel: { showPairingImporter = false })
            }
            .alert(L("导入失败"), isPresented: importErrorBinding) {
                Button(L("好"), role: .cancel) { model.importError = nil }
            } message: {
                Text(model.importError ?? "")
            }
            .alert(L("清除配对记录？"), isPresented: $showClearConfirmation) {
                Button(L("清除配对记录"), role: .destructive) {
                    model.wireless.reset()
                    model.clearPairing()
                }
                Button(L("取消"), role: .cancel) { }
            } message: {
                Text(L("清除后需要重新配对才能安装应用。"))
            }
            .task { sourceCredential = CredentialStore.load() }
            .onChange(of: sourceCredential) { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    CredentialStore.delete()
                } else if sourceCredentialIsValid {
                    CredentialStore.save(trimmed)
                }
            }
        }
    }

    // MARK: - Reauthorization

    private var authorizationSection: some View {
        Section {
            LabeledContent(L("授权状态")) {
                HStack(spacing: 6) {
                    if model.isReauthorizing {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityHidden(true)
                    }
                    Label(model.authorizationStatusTitle,
                          systemImage: model.authorizationStatusSymbol)
                        .font(.rowDetail)
                        .foregroundStyle(model.authorizationStatusTint)
                }
            }
            if let detail = model.authorizationDetail {
                Text(detail)
                    .font(.rowCaption)
                    .foregroundStyle(.secondary)
            }
            Button {
                selectedTab = .install
                model.reauthorize()
            } label: {
                settingsRow(symbol: "checkmark.shield",
                            tint: Theme.accent,
                            title: L("重新授权"),
                            subtitle: model.isInstalling
                                ? L("当前有任务进行中")
                                : L("重新写入 3u / FairPlay 设备授权（不安装应用）"))
            }
            .buttonStyle(.plain)
            .disabled(model.isInstalling || !model.hasPairing)
            .accessibilityHint(L("重新执行 step2、ATC 同步和 step3，将设备授权写入 FairPlay keybag"))
        } header: {
            Text(L("设备授权"))
        } footer: {
            Text(L("正常安装时会自动完成授权。普通重启、系统更新、卸载重装 App 不会清除授权；抹掉设备、恢复出厂或恢复系统备份后，需要在这里重新授权一次。"))
        }
    }

    // MARK: - Language

    private var languageSection: some View {
        Section {
            Picker(L("语言"), selection: $appLanguage) {
                ForEach(L10n.supported, id: \.code) { item in
                    Text(item.code == "system" ? L("跟随系统") : item.name).tag(item.code)
                }
            }
            .pickerStyle(.menu)
        } header: {
            Text(L("语言"))
        } footer: {
            Text(L("跟随系统会根据设备语言自动选择"))
        }
    }

    // MARK: - Source credential

    private var credentialSection: some View {
        Section {
            LabeledContent(L("源 FairPlay 凭证")) {
                SecureField(L("32 位十六进制"), text: $sourceCredential)
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .font(.technical)
            }
            if !sourceCredentialIsValid {
                Label(L("凭证需为 32 位十六进制。"), systemImage: "exclamationmark.triangle.fill")
                    .font(.rowCaption)
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(L("源凭证"))
        } footer: {
            Text(L("可选。仅用于解开非 c1f2 加密的 SINF；留空时只尝试 c1f2。仅保存在本机。"))
        }
    }

    private var sourceCredentialIsValid: Bool {
        let value = sourceCredential.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return true }
        return value.count == 32 && value.allSatisfy { $0.isHexDigit }
    }

    // MARK: - Pairing

    private var pairingSection: some View {
        Section {
            wirelessRow

            Button {
                showPairingImporter = true
            } label: {
                settingsRow(symbol: "doc.badge.plus",
                            tint: Theme.accent,
                            title: L("导入配对文件"),
                            subtitle: pairingImportSubtitle)
            }
            .buttonStyle(.plain)
            .disabled(model.isInstalling)
            .accessibilityHint(L("从“文件”App 选择远程配对或传统配对文件"))

            if model.hasPairing {
                LabeledContent(L("配对类型")) {
                    Text(model.pairingKind?.displayName ?? L("已配对"))
                        .foregroundStyle(.primary)
                }
                LabeledContent(L("配对来源")) {
                    Text(model.pairingName ?? L("配对记录"))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                Button(role: .destructive) {
                    showClearConfirmation = true
                } label: {
                    Label(L("清除配对记录"), systemImage: "trash")
                        .foregroundStyle(Theme.danger)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .disabled(model.isInstalling)
            } else {
                LabeledContent(L("当前配对")) {
                    Text(L("未配对"))
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(L("配对"))
        } footer: {
            Text(L("配对记录只保存在本机并排除在备份之外。无线配对仅支持 iOS 27 系统。"))
        }
    }

    @ViewBuilder
    private var wirelessRow: some View {
        if !WirelessPairing.isSupported {
            settingsRow(symbol: "wifi.slash",
                        tint: Color.secondary,
                        title: L("无线配对不可用"),
                        subtitle: String(format: L("无线配对只支持 iOS 27 系统，当前系统是 %@，请改用导入配对文件"), WirelessPairing.systemVersionText))
        } else if model.wireless.isRunning {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    ProgressView()
                        .frame(width: 29, height: 29)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("正在等待设备连接"))
                            .font(.rowTitleMedium)
                        Text(String(format: L("打开 设置 → 隐私与安全性 → 开发者模式，点「%@」配对；配对码也会显示在灵动岛。"), WirelessPairing.displayName))
                            .font(.rowCaption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let pin = model.wireless.pin {
                    HStack(alignment: .firstTextBaseline) {
                        Text(L("配对码"))
                            .font(.rowCaption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text(pin)
                            .font(.pinCode)
                            .contentTransition(.numericText())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(format: L("配对码 %@"), pin.map { String($0) }.joined(separator: " ")))
                }
                Button(role: .destructive) {
                    model.wireless.cancel()
                } label: {
                    Label(L("取消配对"), systemImage: "xmark.circle")
                        .foregroundStyle(Theme.danger)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
            .padding(.vertical, 2)
        } else {
            Button {
                model.wireless.start()
            } label: {
                settingsRow(symbol: "wifi",
                            tint: Theme.accent,
                            title: model.hasPairing ? L("重新无线配对") : L("开始无线配对"),
                            subtitle: wirelessSubtitle)
            }
            .buttonStyle(.plain)
            .disabled(model.isInstalling)
            .accessibilityHint(L("发布本机配对服务，然后在系统设置的开发者模式里确认配对"))
        }
    }

    private var wirelessSubtitle: String {
        switch model.wireless.phase {
        case .paired:
            return L("无线配对完成，配对记录已保存。")
        case .failed(let message):
            return String(format: L("上次失败：%@。点按重试。"), message)
        case .idle, .advertising:
            return L("手机与本机配对，无需电脑或配对文件（iOS 27）。")
        }
    }

    private var pairingImportSubtitle: String {
        if model.hasPairing { return model.pairingDetail }
        return L("从“文件”App 选择远程配对或传统配对文件")
    }

    // MARK: - Loopback

    private var loopbackSection: some View {
        Section {
            Toggle(isOn: model.loopback.enabledBinding) {
                Label(L("内置回环"), systemImage: "dot.radiowaves.left.and.right")
                    .font(.rowTitle)
            }
            .tint(Theme.accent)
            .disabled(!model.loopback.isAvailable || model.loopback.isBusy)
            .accessibilityHint(L("开启后由 App 自带隧道把 10.7.0.1 反射到本机"))

            if let error = model.loopback.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.rowCaption)
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(L("回环"))
        } footer: {
            Text(L("内置回环需要安装包签名包含 Network Extension 权限（packet-tunnel-provider 与 allow-vpn）。如果当前签名没有这些权限，请关闭内置回环并改用 LocalDevVPN 等外部回环 App。"))
        }
    }

    // MARK: - Peer and ports

    private var diagnosticsSection: some View {
        Section {
            NavigationLink {
                TunnelDiagnosticsView()
            } label: {
                Label(L("隧道诊断"), systemImage: "stethoscope")
            }
        } header: {
            Text(L("诊断"))
        } footer: {
            Text(L("检查回环、lockdown 与远程配对端口是否真的可达，结果可一键复制。"))
        }
    }

    private var connectionSection: some View {
        Section {
            LabeledContent(L("对端地址")) {
                TextField("10.7.0.1", text: $peerIP)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .font(.technical)
            }
            LabeledContent(L("lockdown 端口")) {
                TextField("62078", text: $lockdownPort)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .font(.technical)
            }
            LabeledContent(L("远程配对端口")) {
                TextField("49152", text: $remotePairingPort)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .font(.technical)
            }
            if hasInvalidEndpoint {
                Label(endpointWarning, systemImage: "exclamationmark.triangle.fill")
                    .font(.rowCaption)
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(L("对端与端口"))
        } footer: {
            Text(L("内置回环默认把 10.7.0.1 反射到本机；使用外部回环 App 时保持默认即可。修改后自动保存。"))
        }
    }

    private var hasInvalidEndpoint: Bool {
        if !isValidIPv4Address(peerIP) { return true }
        if UInt16(lockdownPort.trimmingCharacters(in: .whitespacesAndNewlines)) == nil { return true }
        if UInt16(remotePairingPort.trimmingCharacters(in: .whitespacesAndNewlines)) == nil { return true }
        return false
    }

    private var endpointWarning: String {
        if !isValidIPv4Address(peerIP) {
            return L("对端地址不是有效的 IPv4 地址，安装将无法开始。")
        }
        return L("端口需为 1–65535 的数字，无效时安装会使用默认端口。")
    }

    // MARK: - Log and About

    private var logSection: some View {
        Section {
            NavigationLink {
                LogView(model: model)
            } label: {
                settingsRow(symbol: "text.page",
                            tint: Theme.accent,
                            title: L("安装日志"),
                            subtitle: logSubtitle)
            }
        } header: {
            Text(L("日志"))
        } footer: {
            Text(L("可查看完整日志、复制全文或导出 txt；导出内容包含 App 版本、系统版本、设备型号、配对方式与隧道配置。"))
        }
    }

    private var logSubtitle: String {
        model.logLines.isEmpty ? L("暂无日志") : String(format: L("%d 行 · 查看、复制或导出 txt"), model.logLines.count)
    }

    private var aboutSection: some View {
        Section {
            LabeledContent(L("应用")) {
                Text(model.appDisplayName)
                    .foregroundStyle(.primary)
            }
            LabeledContent(L("版本")) {
                Text(model.appVersionText)
                    .font(.technical)
                    .foregroundStyle(.secondary)
            }
            LabeledContent(L("系统要求")) {
                Text(L("iOS 16.4 或更高版本"))
                    .foregroundStyle(.secondary)
            }
            LabeledContent(L("作者")) {
                Text("soci-art")
                    .foregroundStyle(.secondary)
            }
            Link(destination: URL(string: "https://github.com/soci-art/3uFPSync-iOS")!) {
                HStack(spacing: 6) {
                    Text(L("项目仓库"))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text("soci-art/3uFPSync-iOS")
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel(L("项目仓库 soci-art/3uFPSync-iOS，点击打开 GitHub"))
            Link(destination: URL(string: "https://github.com/khanhduytran0/3uFPSync")!) {
                HStack(spacing: 6) {
                    Text(L("上游项目"))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text("khanhduytran0/3uFPSync")
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel(L("上游项目 khanhduytran0/3uFPSync，点击打开 GitHub"))
        } header: {
            Text(L("关于"))
        } footer: {
            Text(L("3uFPSync-iOS 是设备端应用安装器，配对记录与安装日志只保存在本机。"))
        }
    }

    // MARK: - Helpers

    private func settingsRow(symbol: String, tint: Color, title: String, subtitle: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            IconTile(symbol: symbol, tint: tint, side: 29)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.rowTitle)
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.rowCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var importErrorBinding: Binding<Bool> {
        Binding(get: { model.importError != nil },
                set: { if !$0 { model.importError = nil } })
    }
}

// MARK: - Log detail

struct LogView: View {
    @ObservedObject var model: InstallViewModel
    @State private var exportURL: URL?
    @State private var copiedCount = 0
    @State private var showCopiedTip = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if model.logLines.isEmpty {
                EmptyStateView(title: L("暂无日志"),
                               systemImage: "text.page",
                               description: L("开始一次安装后，这里会显示完整过程。"))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(model.logText)
                            .font(.logLine)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .id("log-end")
                    }
                    .onChange(of: model.logLines.count) { _ in
                        if reduceMotion {
                            proxy.scrollTo("log-end", anchor: .bottom)
                        } else {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                proxy.scrollTo("log-end", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .background(InstallerBackground())
        .navigationTitle(L("安装日志"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    model.copyLog()
                    copiedCount += 1
                    showCopiedTip = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        showCopiedTip = false
                    }
                } label: {
                    Label(showCopiedTip ? L("已复制") : L("复制"),
                          systemImage: showCopiedTip ? "checkmark" : "doc.on.doc")
                }
                .disabled(model.logLines.isEmpty)
                .accessibilityLabel(showCopiedTip ? L("已复制日志") : L("复制日志"))

                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label(L("导出"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(model.logLines.isEmpty)
                    .accessibilityLabel(L("导出日志"))
                }
            }
        }
        .onAppear { exportURL = model.exportLogFileURL() }
        .onChange(of: model.logLines.count) { _ in
            exportURL = model.exportLogFileURL()
        }
        .hapticFeedback(.selection, trigger: copiedCount)
    }
}
