import SpendBarCore
import SwiftUI

enum Theme {
    static let panelWidth: CGFloat = 340
    static let cardRadius: CGFloat = 12

    static func tint(_ level: UsageLevel) -> Color {
        switch level {
        case .ok: return Color(red: 0.22, green: 0.72, blue: 0.42)
        case .warning: return Color(red: 0.96, green: 0.62, blue: 0.16)
        case .critical: return Color(red: 0.93, green: 0.30, blue: 0.28)
        }
    }

    static func tint(percent: Double?, thresholds: UsageLevel.Thresholds = .standard) -> Color {
        guard let percent else { return .secondary }
        return tint(UsageLevel(percent: percent, thresholds: thresholds))
    }

    static func percentText(_ value: Double?) -> String {
        guard let value else { return "–" }
        return "\(Int(value.rounded()))%"
    }

    static func glyph(for provider: Provider) -> String {
        switch provider {
        case .claude: return "sparkle"
        case .codex: return "terminal"
        }
    }

    static func providerColor(_ provider: Provider) -> Color {
        switch provider {
        case .claude: return Color(red: 0.85, green: 0.47, blue: 0.34)
        case .codex: return Color(red: 0.25, green: 0.55, blue: 0.95)
        }
    }

    static func money(_ amount: Decimal, currency: String) -> String {
        amount.formatted(.currency(code: currency).precision(.fractionLength(0...2)))
    }
}
