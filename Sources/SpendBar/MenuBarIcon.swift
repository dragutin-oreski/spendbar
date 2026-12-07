import AppKit
import SpendBarCore
import SwiftUI

/// The single menu bar indicator: a ring showing the tightest constraint across every account.
/// Rendered to an NSImage so it can carry colour; the percentage sits beside it as system text.
@MainActor
enum MenuBarIcon {
    static let size: CGFloat = 16

    static func image(percent: Double?) -> NSImage {
        let renderer = ImageRenderer(content: RingView(percent: percent).frame(width: size, height: size))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage(size: NSSize(width: size, height: size))
        image.isTemplate = percent == nil
        return image
    }

    struct RingView: View {
        let percent: Double?

        var body: some View {
            let fraction = min(max((percent ?? 0) / 100, 0), 1)
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.25), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(Theme.tint(percent: percent), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .padding(1.5)
        }
    }
}

struct MenuBarLabel: View {
    let poller: Poller

    var body: some View {
        let percent = poller.tightestPercent
        HStack(spacing: 4) {
            Image(nsImage: MenuBarIcon.image(percent: percent))
            Text(Theme.percentText(percent))
                .monospacedDigit()
        }
    }
}
