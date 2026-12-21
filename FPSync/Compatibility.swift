import SwiftUI
import UIKit

// Compatibility layer for the iOS 16.4 build.
//
// The upstream project targets iOS 17 and uses two iOS 17-only SwiftUI APIs:
// `.sensoryFeedback(_:trigger:)` and `ContentUnavailableView`. Both are
// re-created here on top of APIs that ship with iOS 16.4 (UIKit feedback
// generators and plain stacks), so the call sites in ContentView /
// SettingsView stay readable and keep their behaviour.

// MARK: - Haptics (stands in for `.sensoryFeedback`)

enum HapticFeedbackKind {
    case selection
    case success
    case warning
    case error
    case impact(UIImpactFeedbackGenerator.FeedbackStyle)
}

/// Plays a UIKit feedback generator. Always called from the main thread
/// (SwiftUI `onChange` handlers), matching what `.sensoryFeedback` does.
enum Haptics {
    static func play(_ kind: HapticFeedbackKind) {
        switch kind {
        case .selection:
            let generator = UISelectionFeedbackGenerator()
            generator.prepare()
            generator.selectionChanged()
        case .impact(let style):
            let generator = UIImpactFeedbackGenerator(style: style)
            generator.prepare()
            generator.impactOccurred()
        case .success, .warning, .error:
            let generator = UINotificationFeedbackGenerator()
            generator.prepare()
            generator.notificationOccurred(notificationType(for: kind))
        }
    }

    private static func notificationType(for kind: HapticFeedbackKind) -> UINotificationFeedbackGenerator.FeedbackType {
        switch kind {
        case .success: return .success
        case .warning: return .warning
        default: return .error
        }
    }
}

private struct HapticFeedbackModifier<Value: Equatable>: ViewModifier {
    let kind: HapticFeedbackKind
    let value: Value

    func body(content: Content) -> some View {
        content.onChange(of: value) { _ in
            Haptics.play(kind)
        }
    }
}

extension View {
    /// iOS 16.4 equivalent of `.sensoryFeedback(_:trigger:)`.
    func hapticFeedback<Value: Equatable>(_ kind: HapticFeedbackKind, trigger value: Value) -> some View {
        modifier(HapticFeedbackModifier(kind: kind, value: value))
    }
}

// MARK: - Empty state (stands in for `ContentUnavailableView`)

/// Same role and layout as `ContentUnavailableView(title:systemImage:description:)`,
/// available back to iOS 16.4.
struct EmptyStateView: View {
    let title: String
    let systemImage: String
    var description: String?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            if let description {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
