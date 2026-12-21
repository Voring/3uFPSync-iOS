import SwiftUI
import UniformTypeIdentifiers

enum AppTab: Hashable {
    case install
    case settings
}

struct ContentView: View {
    @StateObject private var model = InstallViewModel()
    @State private var selectedTab: AppTab = .install
    @AppStorage("appLanguage") private var appLanguage = "system"
    @State private var languageRefresh = 0
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $selectedTab) {
            InstallView(model: model, selectedTab: $selectedTab)
                .tabItem { Label(L("安装"), systemImage: "arrow.down.app") }
                .tag(AppTab.install)
            SettingsView(model: model, selectedTab: $selectedTab)
                .tabItem { Label(L("设置"), systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .tint(Theme.accent)
        .id("\(appLanguage)-\(languageRefresh)")
        .environment(\.locale, L10n.locale)
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
        .task { model.loopback.startMonitoring() }
        .onOpenURL { url in
            selectedTab = .install
            if url.isFileURL {
                model.importIPAs(from: [url])
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                languageRefresh += 1
                model.reloadImportedIPAs()
            }
        }
        .hapticFeedback(.selection, trigger: model.loopback.isOn)
        .hapticFeedback(.success, trigger: model.successFeedbackCount)
        .hapticFeedback(.success, trigger: model.pairingFeedbackCount)
        .hapticFeedback(.error, trigger: model.failureFeedbackCount)
    }
}

// MARK: - Install tab

struct InstallView: View {
    @ObservedObject var model: InstallViewModel
    @Binding var selectedTab: AppTab
    @State private var showIPAImporter = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusCard
                    if model.wireless.isRunning && !model.isInstalling {
                        pairingCodeCard
                    }
                    if !model.hasPairing && !model.isInstalling {
                        pairingGuidancePanel
                    }
                    if model.requiresRemotePairing && !model.isInstalling {
                        legacyPairingPanel
                    }
                    contentAfterStatus
                    footerNote
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 32)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(InstallerBackground())
            .navigationTitle(L("安装"))
            .navigationBarTitleDisplayMode(.large)
            .refreshable {
                model.loopback.refresh()
            }
            .sheet(isPresented: $showIPAImporter) {
                DocumentPickerView(types: ipaContentTypes,
                                   allowsMultipleSelection: true,
                                   asCopy: true,
                                   onPick: { urls in
                                       showIPAImporter = false
                                       model.importIPAs(from: urls)
                                   },
                                   onCancel: { showIPAImporter = false })
            }
            .alert(L("选择 IPA 失败"), isPresented: selectionErrorBinding) {
                Button(L("好"), role: .cancel) { model.selectionError = nil }
            } message: {
                Text(model.selectionError ?? "")
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: model.isInstalling)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: model.report?.installed)
        }
    }

    /// iOS has no built-in public UTType that document pickers accept for
    /// `.ipa`; declare one on the fly (same approach TrollStore uses) so the
    /// Files picker enables IPA files instead of graying them out.
    private var ipaContentTypes: [UTType] {
        var types: [UTType] = []
        if let ipa = UTType(filenameExtension: "ipa", conformingTo: .data) {
            types.append(ipa)
        }
        if let tipa = UTType(filenameExtension: "tipa", conformingTo: .data) {
            types.append(tipa)
        }
        types.append(.data)
        return types
    }

    // MARK: Status

    private var statusCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Theme.accent.opacity(0.15))
                        Image(systemName: "arrow.down.app.fill")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    .frame(width: 52, height: 52)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.appDisplayName)
                            .font(.appName)
                        Text(L("设备应用安装器"))
                            .font(.cardBody)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        pairingChip
                        loopbackChip
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        pairingChip
                        loopbackChip
                    }
                }

                if let hint = model.loopback.tunnelHint {
                    Text(hint)
                        .font(.rowCaption)
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                loopbackControl
            }
        }
    }

    @ViewBuilder
    private var loopbackControl: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 12) {
                loopbackLabel
                HStack(spacing: 10) {
                    if model.loopback.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                    }
                    loopbackToggle
                }
            }
        } else {
            HStack(alignment: .center, spacing: 12) {
                loopbackLabel
                Spacer(minLength: 8)
                if model.loopback.isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
                loopbackToggle
            }
        }
    }

    private var loopbackLabel: some View {
        HStack(alignment: .center, spacing: 12) {
            IconTile(symbol: "dot.radiowaves.left.and.right",
                     tint: model.loopback.isOn ? Theme.accent : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("内置回环"))
                    .font(.rowTitleMedium)
                Text(loopbackGuidance)
                    .font(.rowCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var loopbackToggle: some View {
        Toggle(L("内置回环"), isOn: model.loopback.enabledBinding)
            .labelsHidden()
            .tint(Theme.accent)
            .disabled(!model.loopback.isAvailable || model.loopback.isBusy)
            .accessibilityHint(L("开启后由 App 自带隧道把 10.7.0.1 反射到本机"))
    }

    private var pairingChip: some View {
        StatusChip(text: model.hasPairing
                    ? String(format: L("已配对 · %@"), model.pairingKind?.displayName ?? "")
                    : L("未配对"),
                   symbol: model.hasPairing ? "key.fill" : "key",
                   tint: model.hasPairing ? Theme.accent : Color.secondary)
    }

    /// Tunnel status is detected by probing the peer port, so it reflects
    /// built-in loopback, LocalDevVPN or any other external loopback alike.
    private var loopbackChip: some View {
        StatusChip(text: model.loopback.tunnelStatusTitle,
                   symbol: model.loopback.tunnelStatusSymbol,
                   tint: model.loopback.tunnelStatusTint)
    }

    private var loopbackGuidance: String {
        let lb = model.loopback
        guard lb.isAvailable else {
            return L("此构建没有内置回环扩展，请使用 LocalDevVPN 等外部回环。")
        }
        if let error = lb.lastError { return error }
        if lb.isConnected { return L("10.7.0.1 已反射到本机，无需再开外部回环 App。") }
        if lb.isBusy { return L("正在建立隧道，首次使用需要在系统弹窗里允许 VPN 配置。") }
        return L("开启后由 App 自带隧道接管 10.7.0.1；也可以继续使用外部回环 App。")
    }

    private var pairingGuidancePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            NoticePanel(symbol: "key",
                        title: L("尚未配对"),
                        message: L("安装前需要配对记录。前往“设置”完成无线配对（iOS 27），或导入配对文件。"),
                        tint: Theme.warning)
            SecondaryActionButton(title: L("前往设置"), systemImage: "gearshape") {
                selectedTab = .settings
            }
        }
    }

    private var legacyPairingPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            NoticePanel(symbol: "key",
                        title: L("当前是传统配对"),
                        message: L("完整安装流程需要远程配对记录（无线配对或远程配对文件），请在“设置”里重新配对。"),
                        tint: Theme.warning)
            SecondaryActionButton(title: L("前往设置"), systemImage: "gearshape") {
                selectedTab = .settings
            }
        }
    }

    // MARK: Pairing code

    private var pairingCodeCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    IconTile(symbol: "wifi", side: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("无线配对"))
                            .font(.cardTitle)
                        Text(L("正在等待设备连接"))
                            .font(.cardBody)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                if let pin = model.wireless.pin {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("配对码"))
                            .font(.rowCaption)
                            .foregroundStyle(.secondary)
                        Text(pin)
                            .font(.system(size: 42, weight: .bold, design: .monospaced))
                            .tracking(4)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .textSelection(.enabled)
                            .accessibilityLabel(String(format: L("配对码 %@"),
                                                       pin.map { String($0) }.joined(separator: " ")))
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.fieldRadius, style: .continuous))
                    Text(String(format: L("打开 设置 → 隐私与安全性 → 开发者模式，点「%@」配对；配对码也会显示在灵动岛。"),
                                WirelessPairing.displayName))
                        .font(.rowCaption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                        Text(L("正在生成配对码…"))
                            .font(.rowCaption)
                            .foregroundStyle(.secondary)
                    }
                }
                SecondaryActionButton(title: L("取消配对"),
                                      systemImage: "xmark.circle",
                                      tint: Theme.danger) {
                    model.wireless.cancel()
                }
            }
        }
    }

    // MARK: Body after status

    private var installFailed: Bool {
        model.installError != nil && !model.isInstalling
    }

    @ViewBuilder
    private var contentAfterStatus: some View {
        if model.isInstalling || (installFailed && model.activeStage != nil) {
            activityCard
        } else if model.isBatchResult {
            batchSummaryCard
        } else if let report = model.report, report.installed {
            successCard(report)
        } else {
            if let error = model.installError {
                VStack(alignment: .leading, spacing: 10) {
                    NoticePanel(symbol: "exclamationmark.triangle.fill",
                                title: L("无法开始安装"),
                                message: error,
                                tint: Theme.danger)
                    SecondaryActionButton(title: L("关闭"), systemImage: "xmark") {
                        model.dismissOutcome()
                    }
                }
            }
            actionsSection
        }
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: L("安装应用"))
            localDevVPNCard
            ipaCard
        }
    }

    private var localDevVPNCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    IconTile(symbol: "network", side: 34)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("安装 LocalDevVPN"))
                            .font(.cardTitle)
                        Text(L("安装内置的 LocalDevVPN（已针对 3u 授权重新个性化），自动完成授权同步、SINF 处理、上传与安装。"))
                            .font(.cardBody)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                PrimaryActionButton(title: L("安装 LocalDevVPN"), systemImage: "arrow.down.app") {
                    model.run(source: .localDevVPN)
                }
                .disabled(!model.hasPairing)
            }
        }
    }

    private var ipaCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    IconTile(symbol: "shippingbox", side: 34)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("安装 IPA 文件"))
                            .font(.cardTitle)
                        Text(L("选择 App Store 已下架的加密 IPA（需 3u/c1f2 凭证加密）；未加密或已解密的 IPA 不提供安装。可多选，支持从其它 App 分享导入。"))
                            .font(.cardBody)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if model.importedIPAs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("还没有导入 IPA"))
                            .font(.rowTitleMedium)
                        Text(L("点击下方按钮选择，或从其它 App 分享到 3uFPSync-iOS。"))
                            .font(.rowCaption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.fieldRadius, style: .continuous))
                } else {
                    HStack {
                        Text(L("已导入的 IPA"))
                            .font(.rowCaption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text(String(format: L("已选 %d 个"), model.selectedIPAs.count))
                            .font(.rowCaption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    VStack(spacing: 8) {
                        ForEach(model.importedIPAs) { ipa in
                            importedIPARow(ipa)
                        }
                    }
                }
                SecondaryActionButton(title: L("选择 IPA 文件"), systemImage: "doc.badge.plus") {
                    showIPAImporter = true
                }
                if !model.importedIPAs.isEmpty {
                    PrimaryActionButton(title: L("安装 IPA"), systemImage: "arrow.down.app") {
                        model.installSelectedIPAs()
                    }
                    .disabled(!model.hasPairing || model.selectedIPAs.isEmpty)
                }
            }
        }
    }

    private func importedIPARow(_ ipa: SelectedIPA) -> some View {
        let selected = model.selectedIPAIDs.contains(ipa.id)
        return HStack(spacing: 6) {
            Button {
                model.toggleSelection(for: ipa)
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected ? Theme.accent : Color.secondary)
                        .accessibilityHidden(true)
                    IconTile(symbol: "doc.zipper", tint: selected ? Theme.accent : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ipa.originalName)
                            .font(.rowTitleMedium)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(byteCountText(ipa.byteCount))
                            .font(.rowCaption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(selected
                ? String(format: L("%@，已选中"), ipa.originalName)
                : String(format: L("%@，未选中"), ipa.originalName))
            Button {
                model.removeImportedIPA(ipa)
            } label: {
                Image(systemName: "xmark.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(format: L("移除 %@"), ipa.originalName))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.fieldRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.fieldRadius, style: .continuous)
                .strokeBorder(selected ? Theme.accent.opacity(0.45) : Color.clear, lineWidth: 1)
        )
    }

    // MARK: Install activity

    private var activityCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    if installFailed {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(Theme.danger)
                            .accessibilityHidden(true)
                    } else {
                        ProgressView()
                            .controlSize(.regular)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(activityTitle)
                            .font(.cardTitle)
                        Text(activitySubtitle)
                            .font(.cardBody)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                if !installFailed {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: min(max(model.progress, 0), 1))
                            .progressViewStyle(.linear)
                            .tint(Theme.accent)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: model.progress)
                            .accessibilityLabel(L("安装进度"))
                            .accessibilityValue("\(model.progressPercent)%")
                        HStack(alignment: .firstTextBaseline) {
                            Text(model.stageMessage.isEmpty ? L("正在准备…") : model.stageMessage)
                                .font(.rowCaption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Text("\(model.progressPercent)%")
                                .font(.technicalSmall)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 0) {
                    let stages = model.displayedStages
                    ForEach(Array(stages.enumerated()), id: \.offset) { index, stage in
                        stageRow(stage, isLast: index == stages.count - 1)
                    }
                }

                if installFailed {
                    if let error = model.installError {
                        NoticePanel(symbol: "exclamationmark.triangle.fill",
                                    title: model.activeSource == .reauthorize ? L("授权未完成") : L("安装未完成"),
                                    message: error,
                                    tint: Theme.danger)
                    }
                    VStack(spacing: 10) {
                        if model.activeSource != nil {
                            PrimaryActionButton(title: L("重试"), systemImage: "arrow.clockwise") {
                                model.retryLastInstall()
                            }
                        }
                        SecondaryActionButton(title: L("关闭"), systemImage: "xmark") {
                            model.dismissOutcome()
                        }
                    }
                } else {
                    SecondaryActionButton(title: model.isCancelling ? L("正在取消…") : L("取消安装"),
                                          systemImage: "stop.circle",
                                          tint: Theme.danger) {
                        model.cancelInstall()
                    }
                    .disabled(model.isCancelling)
                }
            }
        }
    }

    private var activityTitle: String {
        let reauthorizing = model.activeSource == .reauthorize
        if installFailed { return reauthorizing ? L("授权未完成") : L("安装未完成") }
        if model.isCancelling { return L("正在取消…") }
        if reauthorizing { return L("正在重新授权") }
        let name = model.activeSource?.displayName ?? L("应用")
        if model.batchTotal > 1 {
            return String(format: L("正在安装 %@ (第 %d / %d 个)"),
                          name, model.batchIndex + 1, model.batchTotal)
        }
        return String(format: L("正在安装 %@"), name)
    }

    private var activitySubtitle: String {
        if installFailed { return L("可以重试，或关闭后重新选择安装源。") }
        if model.isCancelling { return L("正在等待当前步骤安全结束。") }
        return L("请保持设备连接，并让 App 保持在前台。")
    }

    private enum StageVisualState {
        case pending, active, done, failed
    }

    private func stageState(for stage: InstallStage) -> StageVisualState {
        guard let active = model.activeStage else { return .pending }
        if installFailed {
            if stage.rawValue < active.rawValue { return .done }
            if stage.rawValue == active.rawValue { return .failed }
            return .pending
        }
        if stage.rawValue < active.rawValue { return .done }
        if stage.rawValue == active.rawValue { return .active }
        return .pending
    }

    private func stageDetail(for stage: InstallStage, state: StageVisualState) -> String {
        switch state {
        case .pending: return L("等待中")
        case .active: return model.stageMessage.isEmpty ? L("进行中") : model.stageMessage
        case .done: return model.stageNotes[stage.rawValue] ?? L("已完成")
        case .failed: return L("未完成")
        }
    }

    private func stageRow(_ stage: InstallStage, isLast: Bool) -> some View {
        let state = stageState(for: stage)
        let detail = stageDetail(for: stage, state: state)
        return HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                stageNode(stage, state: state)
                    .frame(width: 28, height: 28)
                if !isLast {
                    Rectangle()
                        .fill(state == .done ? Theme.accent.opacity(0.55)
                                             : Color(uiColor: .separator).opacity(0.7))
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .padding(.vertical, 2)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(stage.title)
                    .font(state == .pending ? .rowTitle : .rowTitleMedium)
                    .foregroundStyle(state == .pending ? Color.secondary : Color.primary)
                Text(detail)
                    .font(.rowCaption)
                    .foregroundStyle(state == .failed ? Theme.danger : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, isLast ? 0 : 14)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(stage.title)，\(detail)")
    }

    @ViewBuilder
    private func stageNode(_ stage: InstallStage, state: StageVisualState) -> some View {
        ZStack {
            Circle()
                .fill(nodeTint(state).opacity(state == .pending ? 0.06 : 0.14))
            Circle()
                .strokeBorder(nodeTint(state).opacity(state == .pending ? 0.25 : 0.50), lineWidth: 1)
            switch state {
            case .pending:
                Image(systemName: stage.symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            case .active:
                ProgressView()
                    .controlSize(.mini)
            case .done:
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accent)
            case .failed:
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.danger)
            }
        }
        .accessibilityHidden(true)
    }

    private func nodeTint(_ state: StageVisualState) -> Color {
        switch state {
        case .pending: return .secondary
        case .active, .done: return Theme.accent
        case .failed: return Theme.danger
        }
    }

    // MARK: Success

    private var batchSummaryCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: model.batchReports.allSatisfy(\.installed)
                          ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.title)
                        .foregroundStyle(model.batchReports.allSatisfy(\.installed) ? Theme.success : Theme.warning)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("批量安装"))
                            .font(.cardTitle)
                        Text(model.batchReports.allSatisfy(\.installed)
                             ? L("全部成功")
                             : String(format: L("%d 个成功 · %d 个失败"),
                                      model.batchSucceededCount,
                                      model.batchReports.count - model.batchSucceededCount))
                            .font(.cardBody)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(model.batchReports.enumerated()), id: \.offset) { _, report in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: report.installed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(report.installed ? Theme.accent : Theme.danger)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(report.appName)
                                    .font(.rowTitleMedium)
                                if !report.message.isEmpty {
                                    Text(report.message)
                                        .font(.rowCaption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.fieldRadius, style: .continuous))
                PrimaryActionButton(title: L("再来一次"), systemImage: "arrow.clockwise") {
                    model.retryLastInstall()
                }
                SecondaryActionButton(title: L("完成"), systemImage: "checkmark") {
                    model.dismissOutcome()
                }
            }
        }
    }

    private func successCard(_ report: InstallReport) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title)
                        .foregroundStyle(Theme.success)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.activeSource == .reauthorize ? L("授权完成") : L("安装完成"))
                            .font(.cardTitle)
                        Text(report.appName)
                            .font(.rowTitleMedium)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 10) {
                    DetailRow(label: model.activeSource == .reauthorize ? L("项目") : L("应用"),
                              value: report.appName)
                    if let bundleID = report.bundleIdentifier, !bundleID.isEmpty {
                        DetailRow(label: "Bundle ID", value: bundleID, monospaced: true)
                    }
                    if !report.message.isEmpty {
                        DetailRow(label: L("结果"), value: report.message)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.fieldRadius, style: .continuous))
                PrimaryActionButton(title: L("再来一次"), systemImage: "arrow.clockwise") {
                    model.retryLastInstall()
                }
                SecondaryActionButton(title: L("完成"), systemImage: "checkmark") {
                    model.dismissOutcome()
                }
            }
        }
    }

    private var footerNote: some View {
        Text(L("安装需要已完成的配对记录，以及可用的内置回环或外部回环连接。"))
            .font(.rowCaption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 4)
            .padding(.horizontal, 8)
    }

    private var selectionErrorBinding: Binding<Bool> {
        Binding(get: { model.selectionError != nil },
                set: { if !$0 { model.selectionError = nil } })
    }
}
