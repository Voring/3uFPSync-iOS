import Combine
import Foundation
import SwiftUI
import UIKit

/// A user-imported IPA stored in the shared library so the background install
/// task keeps file access after the document picker's security scope ends.
struct SelectedIPA: Identifiable, Equatable, Sendable {
    let id: UUID
    let fileURL: URL
    let originalName: String
    let byteCount: Int64

    init(id: UUID, fileURL: URL, originalName: String, byteCount: Int64) {
        self.id = id
        self.fileURL = fileURL
        self.originalName = originalName
        self.byteCount = byteCount
    }

    init(record: ImportedIPARecord) {
        self.init(id: record.id, fileURL: record.fileURL,
                  originalName: record.originalName, byteCount: record.byteCount)
    }
}

/// UI state for the installer: pairing record, loopback tunnel, wireless
/// pairing, the running install job and the session log.
@MainActor
final class InstallViewModel: ObservableObject {
    // MARK: - Pairing

    @Published private(set) var pairingKind: PairingKind?
    @Published private(set) var pairingName: String?
    @Published private(set) var pairingByteCount: Int = 0
    @Published var importError: String?
    @Published private(set) var pairingFeedbackCount = 0

    // MARK: - Imported IPA library

    @Published private(set) var importedIPAs: [SelectedIPA] = []
    @Published private(set) var selectedIPAIDs: Set<UUID> = []
    @Published var selectionError: String?
    @Published private(set) var batchReports: [InstallReport] = []
    @Published private(set) var batchTotal = 0
    @Published private(set) var batchIndex = 0

    // MARK: - Install job

    @Published private(set) var isInstalling = false
    @Published private(set) var activeSource: InstallSource?
    @Published private(set) var activeStage: InstallStage?
    @Published private(set) var stageMessage = ""
    @Published private(set) var stageNotes: [Int: String] = [:]
    @Published private(set) var progress: Double = 0
    @Published private(set) var report: InstallReport?
    @Published private(set) var installError: String?
    @Published private(set) var cancelRequested = false
    @Published private(set) var successFeedbackCount = 0
    @Published private(set) var failureFeedbackCount = 0
    @Published private(set) var authorizationDate: Date?
    @Published private(set) var authorizedUDID: String?

    // MARK: - Log

    @Published private(set) var logLines: [String] = []

    // MARK: - Collaborators

    let loopback: LoopbackTunnel
    let wireless: WirelessPairing

    // MARK: - Private state

    private struct RunConfiguration {
        let peerIP: String
        let lockdownPort: UInt16
        let remotePairingPort: UInt16
    }

    private var pairingData: Data?
    private let pairingURL: URL
    /// Pairing records are tiny plists; anything larger is a mis-picked file.
    private let maxPairingBytes = 256 * 1024
    private var currentCancel: CancelToken?
    private var activeRunID = 0
    private var receivedFinished = false
    private var lastRunConfig: RunConfiguration?
    private var batchContinuation: CheckedContinuation<Void, Never>?
    private var itemProgress: Double = 0
    private var lastBatchItems: [SelectedIPA] = []
    private var loopbackSubscription: AnyCancellable?
    private var wirelessSubscription: AnyCancellable?

    // MARK: - Init

    init() {
        loopback = LoopbackTunnel()
        wireless = WirelessPairing()
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        pairingURL = documents.appendingPathComponent("pairing.plist")
        if let storedDate = UserDefaults.standard.object(forKey: "lastAuthorizedAt") as? Date {
            authorizationDate = storedDate
        }
        authorizedUDID = UserDefaults.standard.string(forKey: "lastAuthorizedUDID")
        loadStoredPairing()
        loadImportedIPAs()

        // Forward nested ObservableObject changes so views observing this model
        // refresh when the tunnel or wireless pairing state changes.
        loopbackSubscription = loopback.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        wirelessSubscription = wireless.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        wireless.onPaired = { [weak self] data in
            _ = Task { @MainActor in self?.adoptWirelessPairing(data) }
        }
        wireless.log = { [weak self] line in
            _ = Task { @MainActor in self?.appendLog(line) }
        }
    }

    // MARK: - Derived state

    var hasPairing: Bool { pairingKind != nil && pairingData != nil }
    /// The full install flow needs an rppairing record; legacy lockdown records are read-only.
    var requiresRemotePairing: Bool { pairingKind?.rawValue == PairingKind.lockdown.rawValue }
    var isCancelling: Bool { isInstalling && cancelRequested }
    var progressPercent: Int { Int((min(max(progress, 0), 1) * 100).rounded()) }

    var pairingDetail: String {
        guard let kind = pairingKind else { return L("未配对") }
        let name = pairingName ?? L("配对记录")
        return "\(kind.displayName) · \(name) · \(byteCountText(Int64(pairingByteCount)))"
    }

    var selectedIPAs: [SelectedIPA] {
        importedIPAs.filter { selectedIPAIDs.contains($0.id) }
    }

    var hasStoredAuthorization: Bool {
        authorizationDate != nil && authorizedUDID != nil
    }

    var isBatchResult: Bool {
        batchTotal > 1 && !batchReports.isEmpty && !isInstalling
    }

    var batchSucceededCount: Int {
        batchReports.filter { $0.installed }.count
    }

    var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version)(\(build))"
    }

    var appDisplayName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "3uFPSync-iOS"
    }

    // MARK: - Pairing storage

    private func loadStoredPairing() {
        guard let data = try? Data(contentsOf: pairingURL),
              let kind = PairingRecord.detectKind(data: data) else { return }
        pairingData = data
        pairingKind = kind
        pairingName = L("已保存的配对文件")
        pairingByteCount = data.count
        excludePairingFromBackup()
        appendLog(String(format: L("已载入本机保存的配对记录（%@，%d 字节）"), String(kind.displayName), Int(data.count)))
    }

    /// Write the pairing record with file protection and keep it out of backups.
    private func savePairing(_ data: Data) throws {
        try data.write(to: pairingURL, options: [.atomic, .completeFileProtection])
        excludePairingFromBackup()
    }

    private func excludePairingFromBackup() {
        var url = pairingURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    func importPairing(from url: URL) {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            if let size = values.fileSize, size > maxPairingBytes {
                importError = String(format: L("文件太大（%d 字节），不是有效的配对文件。"), size)
                appendLog(String(format: L("导入失败：文件过大（%d 字节）"), Int(size)))
                return
            }
            let data = try Data(contentsOf: url)
            guard data.count <= maxPairingBytes else {
                importError = String(format: L("文件太大（%d 字节），不是有效的配对文件。"), data.count)
                appendLog(String(format: L("导入失败：文件过大（%d 字节）"), Int(data.count)))
                return
            }
            guard let kind = PairingRecord.detectKind(data: data) else {
                importError = L("这个文件不是配对文件：缺少远程配对或传统配对所需的字段。")
                appendLog(String(format: L("导入失败：无法识别的配对文件 %@"), String(url.lastPathComponent)))
                return
            }
            try savePairing(data)
            if pairingData != data { clearStoredAuthorization() }
            pairingData = data
            pairingKind = kind
            pairingName = url.lastPathComponent
            pairingByteCount = data.count
            importError = nil
            pairingFeedbackCount += 1
            appendLog(String(format: L("已导入配对文件 %@，类型=%@，大小=%d 字节"), String(url.lastPathComponent), String(kind.displayName), Int(data.count)))
        } catch {
            importError = String(format: L("读取失败：%@"), error.localizedDescription)
            appendLog(String(format: L("导入失败：%@"), String(error.localizedDescription)))
        }
    }

    /// Adopt a record produced by wireless self-pairing: same validation,
    /// same storage, same detection chain as an imported pairing file.
    func adoptWirelessPairing(_ data: Data) {
        guard data.count <= maxPairingBytes else {
            importError = String(format: L("无线配对返回的记录过大（%d 字节），已拒绝保存。"), data.count)
            appendLog(String(format: L("无线配对记录被拒绝：%d 字节"), Int(data.count)))
            return
        }
        guard let kind = PairingRecord.detectKind(data: data) else {
            importError = L("无线配对返回的记录无法识别，请重试或改用导入配对文件。")
            appendLog(String(format: L("无线配对记录被拒绝：无法识别，%d 字节"), Int(data.count)))
            return
        }
        do {
            try savePairing(data)
        } catch {
            importError = String(format: L("配对记录保存失败：%@"), error.localizedDescription)
            appendLog(String(format: L("无线配对记录保存失败：%@"), String(error.localizedDescription)))
            return
        }
        if pairingData != data { clearStoredAuthorization() }
        pairingData = data
        pairingKind = kind
        pairingName = L("无线配对记录")
        pairingByteCount = data.count
        importError = nil
        pairingFeedbackCount += 1
        appendLog(String(format: L("已保存无线配对记录，类型=%@，大小=%d 字节"), String(kind.displayName), Int(data.count)))
    }

    func clearPairing() {
        try? FileManager.default.removeItem(at: pairingURL)
        pairingData = nil
        pairingKind = nil
        pairingName = nil
        pairingByteCount = 0
        clearStoredAuthorization()
        appendLog(L("已清除配对记录"))
    }

    private func clearStoredAuthorization() {
        guard authorizationDate != nil || authorizedUDID != nil else { return }
        authorizationDate = nil
        authorizedUDID = nil
        UserDefaults.standard.removeObject(forKey: "lastAuthorizedAt")
        UserDefaults.standard.removeObject(forKey: "lastAuthorizedUDID")
        appendLog(L("已清除旧的设备授权状态"))
    }

    // MARK: - Imported IPA library

    private func loadImportedIPAs() {
        let records = ImportedIPAStore.loadRecords()
        importedIPAs = records.map(SelectedIPA.init(record:))
        let valid = Set(importedIPAs.map(\.id))
        if let stored = UserDefaults.standard.stringArray(forKey: "selectedIPAIDs") {
            selectedIPAIDs = Set(stored.compactMap(UUID.init(uuidString:))).intersection(valid)
        } else {
            selectedIPAIDs = valid
        }
        persistSelection()
    }

    /// Reload the shared library (e.g. after returning from the share extension).
    func reloadImportedIPAs() {
        let records = ImportedIPAStore.loadRecords()
        let previous = Set(importedIPAs.map(\.id))
        importedIPAs = records.map(SelectedIPA.init(record:))
        selectedIPAIDs = selectedIPAIDs.intersection(Set(importedIPAs.map(\.id)))
        persistSelection()
        let added = importedIPAs.filter { !previous.contains($0.id) }
        if !added.isEmpty {
            selectedIPAIDs.formUnion(added.map(\.id))
            persistSelection()
            for item in added {
                appendLog(String(format: L("已导入 IPA：%@，大小 %@"), String(item.originalName), String(byteCountText(item.byteCount))))
            }
        }
    }

    private func persistSelection() {
        UserDefaults.standard.set(selectedIPAIDs.map(\.uuidString), forKey: "selectedIPAIDs")
    }

    /// Import one or more IPAs from the document picker or an external app.
    func importIPAs(from urls: [URL]) {
        guard !urls.isEmpty, !isInstalling else { return }
        selectionError = nil
        let ipaURLs = urls.filter { $0.pathExtension.lowercased() == "ipa" }
        guard !ipaURLs.isEmpty else {
            selectionError = L("只能导入 .ipa 文件")
            return
        }
        Task { @MainActor in
            let outcomes: [(ImportedIPARecord?, String?)] = await Task.detached(priority: .userInitiated) {
                ipaURLs.map { url -> (ImportedIPARecord?, String?) in
                    do { return (try ImportedIPAStore.importFile(from: url), nil) }
                    catch { return (nil, error.localizedDescription) }
                }
            }.value
            self.reloadImportedIPAs()
            var newIDs = Set<UUID>()
            var failures: [String] = []
            for (record, error) in outcomes {
                if let record {
                    newIDs.insert(record.id)
                    self.appendLog(String(format: L("已导入 IPA：%@，大小 %@"), String(record.originalName), String(byteCountText(record.byteCount))))
                } else if let error {
                    failures.append(error)
                }
            }
            self.selectedIPAIDs.formUnion(newIDs)
            self.persistSelection()
            if !failures.isEmpty {
                self.selectionError = String(format: L("部分 IPA 导入失败：%@"), failures[0])
            }
        }
    }

    func toggleSelection(for ipa: SelectedIPA) {
        if selectedIPAIDs.contains(ipa.id) {
            selectedIPAIDs.remove(ipa.id)
        } else {
            selectedIPAIDs.insert(ipa.id)
        }
        persistSelection()
    }

    func selectAllImportedIPAs() {
        selectedIPAIDs = Set(importedIPAs.map(\.id))
        persistSelection()
    }

    func clearImportedSelection() {
        selectedIPAIDs.removeAll()
        persistSelection()
    }

    func removeImportedIPA(_ ipa: SelectedIPA) {
        guard !isInstalling else { return }
        ImportedIPAStore.delete(ImportedIPARecord(id: ipa.id,
                                                   storedName: ipa.fileURL.lastPathComponent,
                                                   originalName: ipa.originalName,
                                                   byteCount: ipa.byteCount,
                                                   addedAt: Date()))
        importedIPAs.removeAll { $0.id == ipa.id }
        selectedIPAIDs.remove(ipa.id)
        persistSelection()
    }

    // MARK: - Install

    func run(source: InstallSource) {
        guard !isInstalling else { return }
        let skipAuthorization = source != .reauthorize && hasStoredAuthorization
        guard let configuration = makeConfiguration(skipAuthorization: skipAuthorization) else {
            installError = L("尚未配对。请先在“设置”里完成无线配对或导入配对文件。")
            failureFeedbackCount += 1
            appendLog(L("无法开始安装：缺少配对记录"))
            return
        }
        if case .ipaFile(let url) = source, !FileManager.default.fileExists(atPath: url.path) {
            installError = L("所选 IPA 文件已不可用，请重新选择。")
            failureFeedbackCount += 1
            appendLog(L("无法开始安装：IPA 文件不存在"))
            return
        }

        activeRunID += 1
        let runID = activeRunID
        receivedFinished = false
        cancelRequested = false
        report = nil
        batchReports = []
        batchTotal = 0
        batchIndex = 0
        lastBatchItems = []
        installError = nil
        activeStage = nil
        stageNotes = [:]
        stageMessage = L("正在准备安装…")
        progress = 0
        itemProgress = 0
        isInstalling = true
        activeSource = source
        let token = CancelToken()
        currentCancel = token
        lastRunConfig = RunConfiguration(peerIP: configuration.peerIP,
                                         lockdownPort: configuration.lockdownPort,
                                         remotePairingPort: configuration.remotePairingPort)

        appendLog(String(format: L("=== 开始安装 %@ ==="), String(source.displayName)))
        appendLog(String(format: L("对端 %@，lockdown 端口 %d，远程配对端口 %d，配对方式=%@"), String(configuration.peerIP), Int(configuration.lockdownPort), Int(configuration.remotePairingPort), String(configuration.pairingKind.displayName)))

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            InstallEngine.run(configuration: configuration, source: source, cancelToken: token) { event in
                _ = Task { @MainActor in
                    self?.handle(event, runID: runID)
                }
            }
            _ = Task { @MainActor in
                self?.finishRun(runID: runID, token: token)
            }
        }
    }

    /// Install all currently selected IPAs. A single selection runs the normal
    /// flow; multiple selections run sequentially as one batch.
    func installSelectedIPAs() {
        guard !isInstalling else { return }
        let items = selectedIPAs
        guard !items.isEmpty else {
            selectionError = L("请选择要安装的 IPA")
            return
        }
        if items.count == 1 {
            run(source: .ipaFile(items[0].fileURL))
            return
        }
        startBatch(items)
    }

    private func startBatch(_ items: [SelectedIPA]) {
        guard !isInstalling else { return }
        for item in items where !FileManager.default.fileExists(atPath: item.fileURL.path) {
            installError = L("所选 IPA 文件已不可用，请重新选择。")
            failureFeedbackCount += 1
            appendLog(String(format: L("无法开始批量安装：IPA 文件不存在 %@"), String(item.originalName)))
            return
        }
        guard let configuration = makeConfiguration(skipAuthorization: hasStoredAuthorization) else {
            installError = L("尚未配对。请先在“设置”里完成无线配对或导入配对文件。")
            failureFeedbackCount += 1
            appendLog(L("无法开始安装：缺少配对记录"))
            return
        }

        activeRunID += 1
        let runID = activeRunID
        receivedFinished = false
        cancelRequested = false
        report = nil
        batchReports = []
        batchTotal = items.count
        batchIndex = 0
        lastBatchItems = items
        installError = nil
        activeStage = nil
        stageNotes = [:]
        stageMessage = L("正在准备安装…")
        progress = 0
        itemProgress = 0
        isInstalling = true
        activeSource = .ipaFile(items[0].fileURL)
        let token = CancelToken()
        currentCancel = token
        lastRunConfig = RunConfiguration(peerIP: configuration.peerIP,
                                         lockdownPort: configuration.lockdownPort,
                                         remotePairingPort: configuration.remotePairingPort)
        appendLog(String(format: L("=== 开始批量安装 %d 个 IPA ==="), Int(items.count)))
        appendLog(String(format: L("对端 %@，lockdown 端口 %d，远程配对端口 %d，配对方式=%@"), String(configuration.peerIP), Int(configuration.lockdownPort), Int(configuration.remotePairingPort), String(configuration.pairingKind.displayName)))

        Task { @MainActor [weak self] in
            guard let self else { return }
            for (index, item) in items.enumerated() {
                if token.isCancelled { break }
                self.beginBatchItem(index: index, total: items.count, source: .ipaFile(item.fileURL))
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    self.batchContinuation = continuation
                    DispatchQueue.global(qos: .userInitiated).async {
                        InstallEngine.run(configuration: configuration,
                                          source: .ipaFile(item.fileURL),
                                          cancelToken: token) { event in
                            Task { @MainActor [weak self] in
                                self?.handle(event, runID: runID)
                            }
                        }
                    }
                }
            }
            self.finishBatch(runID: runID, token: token)
        }
    }

    private func beginBatchItem(index: Int, total: Int, source: InstallSource) {
        batchIndex = index
        batchTotal = total
        activeSource = source
        activeStage = nil
        stageNotes = [:]
        stageMessage = L("正在准备安装…")
        itemProgress = 0
        receivedFinished = false
        progress = Double(index) / Double(max(1, total))
        appendLog(String(format: L("=== 开始安装 %@（%d/%d） ==="), String(source.displayName), Int(index + 1), Int(total)))
    }

    /// Re-run only the AirFair authorization sync (no IPA install).
    func reauthorize() {
        guard !isInstalling else { return }
        run(source: .reauthorize)
    }

    /// Stages shown in the progress view; reauthorization skips IPA stages.
    var displayedStages: [InstallStage] {
        if activeSource == .reauthorize {
            return [.prepare, .authorize, .finished]
        }
        return InstallStage.allCases
    }

    // MARK: - Device authorization status

    var isReauthorizing: Bool {
        isInstalling && activeSource == .reauthorize
    }

    var authorizationStatusTitle: String {
        if isReauthorizing { return L("授权中…") }
        return authorizationDate == nil ? L("未授权") : L("已授权")
    }

    var authorizationStatusSymbol: String {
        if isReauthorizing { return "arrow.triangle.2.circlepath" }
        return authorizationDate == nil ? "circle" : "checkmark.circle.fill"
    }

    var authorizationStatusTint: Color {
        if isReauthorizing { return Theme.warning }
        return authorizationDate == nil ? Color.secondary : Theme.accent
    }

    var authorizationDetail: String? {
        guard let authorizationDate else { return nil }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.locale = L10n.locale
        return String(format: L("上次授权：%@"), formatter.string(from: authorizationDate))
    }

    func cancelInstall() {
        guard isInstalling, !cancelRequested else { return }
        cancelRequested = true
        stageMessage = L("正在取消安装…")
        currentCancel?.cancel()
        appendLog(L("已请求取消安装"))
    }

    func retryLastInstall() {
        guard !isInstalling else { return }
        if batchTotal > 1 && !lastBatchItems.isEmpty {
            startBatch(lastBatchItems)
            return
        }
        guard let source = activeSource else { return }
        run(source: source)
    }

    /// Clear the success card or the failure state and return to the actions.
    func dismissOutcome() {
        guard !isInstalling else { return }
        report = nil
        batchReports = []
        batchTotal = 0
        batchIndex = 0
        lastBatchItems = []
        installError = nil
        activeStage = nil
        stageNotes = [:]
        stageMessage = ""
        progress = 0
        activeSource = nil
    }

    private func handle(_ event: InstallEvent, runID: Int) {
        guard runID == activeRunID else { return }
        switch event {
        case .stage(let stage, let message):
            if stage.rawValue == InstallStage.finished.rawValue {
                if let previous = activeStage, previous != .finished {
                    stageNotes[previous.rawValue] = completionText(for: previous)
                }
                activeStage = .finished
                stageNotes[stage.rawValue] = message
                stageMessage = message
                updateItemProgress(1)
            } else {
                if let previous = activeStage, previous != stage {
                    stageNotes[previous.rawValue] = completionText(for: previous)
                }
                activeStage = stage
                stageMessage = message
                stageNotes[stage.rawValue] = message
                updateItemProgress(stageRange(for: stage).lowerBound)
            }
        case .progress(let value):
            // Engine progress is stage-local (0...1); map it into one continuous
            // 0...1 span from 连接设备 to 完成 and never move backwards.
            let sub = min(max(value, 0), 1)
            let range = stageRange(for: activeStage ?? .prepare)
            let mapped = range.lowerBound + (range.upperBound - range.lowerBound) * sub
            updateItemProgress(mapped)
        case .log(let line):
            appendLog(line)
        case .authorized(let udid):
            let now = Date()
            authorizationDate = now
            authorizedUDID = udid
            UserDefaults.standard.set(now, forKey: "lastAuthorizedAt")
            UserDefaults.standard.set(udid, forKey: "lastAuthorizedUDID")
        case .finished(let report):
            receivedFinished = true
            if batchTotal > 1 {
                self.batchReports.append(report)
                activeStage = .finished
                stageMessage = report.message
                updateItemProgress(1)
                if report.installed {
                    appendLog(String(format: L("=== 安装完成：%@ ==="), String(report.appName)))
                } else {
                    appendLog(String(format: L("=== 安装未完成：%@：%@ ==="), String(report.appName), String(report.message)))
                }
                if let continuation = batchContinuation {
                    batchContinuation = nil
                    continuation.resume()
                }
                return
            }
            self.report = report
            isInstalling = false
            currentCancel = nil
            if report.installed {
                activeStage = .finished
                updateItemProgress(1)
                stageMessage = report.message
                installError = nil
                successFeedbackCount += 1
                let doneLabel = activeSource == .reauthorize ? L("授权完成") : L("安装完成")
                appendLog("=== \(doneLabel)：\(report.appName) ===")
            } else {
                let trimmed = report.message.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed == L("已取消") || (cancelRequested && trimmed.isEmpty) {
                    installError = L("已取消安装")
                } else {
                    installError = trimmed.isEmpty ? L("安装未完成，请查看日志了解详情。") : trimmed
                }
                failureFeedbackCount += 1
                let failLabel = activeSource == .reauthorize ? L("授权未完成") : L("安装未完成")
                appendLog("=== \(failLabel)：\(installError ?? "") ===")
            }
        }
    }

    private func updateItemProgress(_ value: Double) {
        itemProgress = max(itemProgress, min(1, value))
        if batchTotal > 1 {
            progress = min(1, (Double(batchIndex) + itemProgress) / Double(batchTotal))
        } else {
            progress = itemProgress
        }
    }

    private func finishBatch(runID: Int, token: CancelToken) {
        guard runID == activeRunID else { return }
        batchContinuation = nil
        isInstalling = false
        currentCancel = nil
        if batchReports.isEmpty {
            installError = (token.isCancelled || cancelRequested)
                ? L("已取消安装") : L("安装未完成，请查看日志了解详情。")
            failureFeedbackCount += 1
            appendLog(String(format: L("=== 批量安装结束：%@ ==="), String(installError ?? "")))
            return
        }
        let successCount = batchReports.filter { $0.installed }.count
        let failedCount = batchReports.count - successCount
        installError = nil
        report = nil
        activeStage = .finished
        progress = 1
        if failedCount == 0 {
            stageMessage = L("全部成功")
            successFeedbackCount += 1
        } else {
            stageMessage = String(format: L("%d 个成功 · %d 个失败"), successCount, failedCount)
            failureFeedbackCount += 1
        }
        if token.isCancelled || cancelRequested {
            appendLog(L("批量安装已取消，剩余项目未安装"))
        }
        appendLog(String(format: L("=== 批量安装完成：成功 %d 个，失败 %d 个 ==="), Int(successCount), Int(failedCount)))
    }

    /// Global 0...1 span owned by each stage, so the progress bar runs
    /// continuously from 连接设备 to 完成 instead of restarting per stage.
    private func stageRange(for stage: InstallStage) -> ClosedRange<Double> {
        if activeSource == .reauthorize {
            switch stage {
            case .prepare: return 0.0...0.35
            case .authorize: return 0.35...1.0
            default: return 1.0...1.0
            }
        }
        switch stage {
        case .prepare: return 0.0...0.12
        case .authorize: return 0.12...0.40
        case .repackage: return 0.40...0.50
        case .upload: return 0.50...0.80
        case .install: return 0.80...1.0
        case .finished: return 1.0...1.0
        }
    }

    /// Text shown under a completed stage (never the last "正在…" message).
    private func completionText(for stage: InstallStage) -> String {
        switch stage {
        case .prepare: return L("设备连接完成")
        case .authorize: return L("授权同步完成")
        case .repackage: return L("IPA 已准备")
        case .upload: return L("上传完成")
        case .install: return L("安装完成")
        case .finished: return L("完成")
        }
    }

    /// Safety net for an engine return without a final `.finished` event.
    private func finishRun(runID: Int, token: CancelToken) {
        guard runID == activeRunID, isInstalling, !receivedFinished else { return }
        if batchTotal > 1 {
            if let continuation = batchContinuation {
                batchContinuation = nil
                continuation.resume()
            }
            return
        }
        isInstalling = false
        currentCancel = nil
        if token.isCancelled || cancelRequested {
            installError = L("已取消安装")
        } else {
            installError = L("安装未完成，请查看日志了解详情。")
        }
        failureFeedbackCount += 1
        appendLog(String(format: L("=== 安装结束：%@ ==="), String(installError ?? "")))
    }

    private func makeConfiguration(skipAuthorization: Bool = false) -> InstallEngine.Configuration? {
        guard let data = pairingData, let kind = pairingKind else { return nil }
        let defaults = UserDefaults.standard
        let rawIP = (defaults.string(forKey: "peerIP") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLockdown = (defaults.string(forKey: "lockdownPort") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawRemote = (defaults.string(forKey: "remotePairingPort") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSourceCredential = CredentialStore.load()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return InstallEngine.Configuration(
            pairingData: data,
            pairingKind: kind,
            peerIP: rawIP.isEmpty ? "10.7.0.1" : rawIP,
            lockdownPort: UInt16(rawLockdown) ?? 62078,
            remotePairingPort: UInt16(rawRemote) ?? 49152,
            skipAuthorization: skipAuthorization,
            sourceCredentialHex: rawSourceCredential.isEmpty ? nil : rawSourceCredential
        )
    }

    // MARK: - Log

    private static let maxLogLines = 2000

    func appendLog(_ line: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logLines.append("[\(stamp)] \(line)")
        if logLines.count > Self.maxLogLines {
            logLines.removeFirst(logLines.count - Self.maxLogLines)
        }
    }

    var logText: String { logLines.joined(separator: "\n") }

    /// Plain-text export with a header so a pasted log is self-describing.
    func exportLogText() -> String {
        let device = UIDevice.current
        var header: [String] = []
        header.append(String(format: L("%@ 安装日志"), String(appDisplayName)))
        header.append(String(format: L("App 版本: %@ %@"), String(appDisplayName), String(appVersionText)))
        header.append(String(format: L("系统: %@ %@ (%@)"), String(device.systemName), String(device.systemVersion), String(ProcessInfo.processInfo.operatingSystemVersionString)))
        header.append(String(format: L("设备: %@"), String(device.model)))
        header.append(String(format: L("配对方式: %@"), String(pairingKind?.displayName ?? L("未配对")))
            + (pairingName.map { "（\($0)）" } ?? ""))
        if let config = lastRunConfig {
            header.append(String(format: L("隧道: 对端 %@，lockdown 端口 %d，远程配对端口 %d"), String(config.peerIP), Int(config.lockdownPort), Int(config.remotePairingPort)))
        } else {
            let defaults = UserDefaults.standard
            let rawIP = (defaults.string(forKey: "peerIP") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lockdown = (defaults.string(forKey: "lockdownPort") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let remote = (defaults.string(forKey: "remotePairingPort") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            header.append(String(format: L("隧道: 对端 %@，lockdown 端口 %@，远程配对端口 %@"), String(rawIP.isEmpty ? "10.7.0.1" : rawIP), String(lockdown.isEmpty ? "62078" : lockdown), String(remote.isEmpty ? "49152" : remote)))
        }
        header.append(String(format: L("内置回环: %@"), String(loopback.isAvailable ? loopback.statusTitle : L("不可用")))
            + String(format: L("（lockdown 探测：%@）"), String(loopback.tunnelReachable ? L("可达") : L("不可达")))
            + " [" + loopback.probeOutcome.detail + "]")
        header.append(String(format: L("Wi-Fi: %@"), String(RemotePairingPortResolver.hasWiFiInterface() ? L("已连接") : L("未连接"))))
        header.append(String(format: L("导出时间: %@"), String(DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium))))
        header.append(String(repeating: "-", count: 36))
        return (header + [logText]).joined(separator: "\n")
    }

    func copyLog() {
        UIPasteboard.general.string = exportLogText()
    }

    /// Write the export as a .txt file (stable path, replaced on each call).
    func exportLogFileURL() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("3uFPSync-iOS-log.txt")
        do {
            try exportLogText().write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
