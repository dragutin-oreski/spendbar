import SpendBarCore
import SwiftUI

/// One bar: label, fill, percentage, recharge countdown. Used for 5h, 7d and per-model caps alike.
struct GaugeRow: View {
    let label: String
    let window: UsageWindow?
    let now: Date
    var thresholds: UsageLevel.Thresholds = .standard
    var height: CGFloat = 7
    var dimmed = false

    private var tint: Color { Theme.tint(percent: window?.percent, thresholds: thresholds) }

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Bar(fraction: (window?.percent ?? 0) / 100, tint: tint)
                .frame(height: height)
            Text(Theme.percentText(window?.percent))
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint)
                .frame(width: 40, alignment: .trailing)
            Text(ResetCountdown.compact(until: window?.resetsAt, now: now) ?? "")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 50, alignment: .trailing)
                .help(ResetCountdown.sentence(until: window?.resetsAt, now: now) ?? "reset time unknown")
        }
        .opacity(dimmed ? 0.45 : 1)
    }

    struct Bar: View {
        let fraction: Double
        let tint: Color

        var body: some View {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(LinearGradient(colors: [tint.opacity(0.75), tint], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(geo.size.height, min(1, max(0, fraction)) * geo.size.width))
                }
            }
        }
    }
}
