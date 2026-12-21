import SwiftUI
import UIKit

/// Live probe of the loopback path, so a screenshot of this screen answers
/// "is the reflection working", "is anything listening" and "is the peer
/// address right" in one go.
struct TunnelDiagnosticsView: View {
    @State private var items: [TunnelDiagnostic] = []
    @State private var isRunning = false

    var body: some View {
        List {
            Section {
                if items.isEmpty && isRunning {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L("正在诊断…"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(.rowCaption)
                            .foregroundStyle(.secondary)
                        Text(item.value)
                            .font(.footnote.monospaced())
                            .foregroundStyle(color(for: item.level))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .navigationTitle(L("隧道诊断"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(L("复制")) {
                    UIPasteboard.general.string = plainText
                }
                .disabled(items.isEmpty)
                Button(L("再次诊断")) { run() }
            }
        }
        .task {
            if items.isEmpty { run() }
        }
        .refreshable { run() }
    }

    private var plainText: String {
        items.map { "\($0.title): \($0.value)" }.joined(separator: "\n")
    }

    private func color(for level: TunnelDiagnostic.Level) -> Color {
        switch level {
        case .ok: return Theme.success
        case .warn: return Theme.warning
        case .bad: return Theme.danger
        case .info: return .primary
        }
    }

    private func run() {
        guard !isRunning else { return }
        isRunning = true
        let defaults = UserDefaults.standard
        let rawIP = (defaults.string(forKey: "peerIP") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let host = rawIP.isEmpty ? "10.7.0.1" : rawIP
        let lockdown = UInt16((defaults.string(forKey: "lockdownPort") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 62078
        let remote = UInt16((defaults.string(forKey: "remotePairingPort") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 49152

        Task.detached(priority: .userInitiated) {
            let result = TunnelDiagnostics.run(peerHost: host,
                                               lockdownPort: lockdown,
                                               remotePairingPort: remote)
            await MainActor.run {
                items = result
                isRunning = false
            }
        }
    }
}
