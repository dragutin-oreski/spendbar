import SpendBarCore
import SwiftUI
import WidgetKit

@main
struct SpendBarWidgetBundle: WidgetBundle {
    var body: some Widget {
        SpendBarWidget()
    }
}

struct SpendBarWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SpendBarUsage", provider: SnapshotProvider()) { entry in
            SpendBarWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("SpendBar")
        .description("Claude and Codex usage across your accounts, with time to recharge.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

/// Reads the snapshot the app wrote. Entries every 15 minutes keep countdowns honest between reloads;
/// the app also asks WidgetKit to reload whenever a poll changes something.
struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: Self.sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        let snapshot = context.isPreview ? Self.sample : WidgetSnapshotStore.read(from: WidgetSnapshotStore.widgetSideURL())
        completion(SnapshotEntry(date: Date(), snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let snapshot = WidgetSnapshotStore.read(from: WidgetSnapshotStore.widgetSideURL())
        let now = Date()
        let entries = (0..<4).map { i in SnapshotEntry(date: now.addingTimeInterval(Double(i) * 15 * 60), snapshot: snapshot) }
        completion(Timeline(entries: entries, policy: .atEnd))
    }

    static let sample = WidgetSnapshot(updatedAt: Date(), accounts: [
        .init(id: "claude:work", alias: "work", provider: .claude, planType: "team",
              session: .init(percent: 58, resetsAt: Date().addingTimeInterval(3600)), weekly: .init(percent: 28, resetsAt: Date().addingTimeInterval(4 * 86_400)),
              scoped: [.init(label: "Fable", window: .init(percent: 50, resetsAt: Date().addingTimeInterval(4 * 86_400)))],
              tightestLabel: "5h", tightestPercent: 58, tightestIsScoped: false, error: nil, stale: false),
        .init(id: "claude:client", alias: "client", provider: .claude, planType: "team",
              session: .init(percent: 41, resetsAt: Date().addingTimeInterval(1800)), weekly: .init(percent: 67, resetsAt: Date().addingTimeInterval(4 * 86_400)),
              scoped: [.init(label: "Fable", window: .init(percent: 96, resetsAt: Date().addingTimeInterval(4 * 86_400)))],
              tightestLabel: "Fable", tightestPercent: 96, tightestIsScoped: true, error: nil, stale: false),
        .init(id: "codex:codex", alias: "codex", provider: .codex, planType: "team",
              session: .init(percent: 15, resetsAt: Date().addingTimeInterval(7200)), weekly: .init(percent: 53, resetsAt: Date().addingTimeInterval(3 * 86_400)),
              scoped: [], tightestLabel: "7d", tightestPercent: 53, tightestIsScoped: false, error: nil, stale: false),
    ])
}

// MARK: - Views

enum WidgetTheme {
    static func tint(_ percent: Double?, scoped: Bool = false) -> Color {
        guard let percent else { return .secondary }
        switch UsageLevel(percent: percent, thresholds: scoped ? .scoped : .standard) {
        case .ok: return Color(red: 0.22, green: 0.72, blue: 0.42)
        case .warning: return Color(red: 0.96, green: 0.62, blue: 0.16)
        case .critical: return Color(red: 0.93, green: 0.30, blue: 0.28)
        }
    }

    static func provider(_ p: Provider) -> Color {
        p == .claude ? Color(red: 0.85, green: 0.47, blue: 0.34) : Color(red: 0.25, green: 0.55, blue: 0.95)
    }

    static func pct(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))%" } ?? "–" }
}

struct SpendBarWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SnapshotEntry

    var body: some View {
        if let snapshot = entry.snapshot, !snapshot.accounts.isEmpty {
            switch family {
            case .systemSmall: SmallView(snapshot: snapshot, now: entry.date)
            case .systemMedium: MediumView(snapshot: snapshot, now: entry.date)
            default: LargeView(snapshot: snapshot, now: entry.date)
            }
        } else {
            VStack(spacing: 6) {
                Image(systemName: "gauge.with.dots.needle.33percent").font(.title2).foregroundStyle(.secondary)
                Text("Open SpendBar once to start polling").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }
}

/// Small: the single tightest constraint, plus one line per account.
struct SmallView: View {
    let snapshot: WidgetSnapshot
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let t = snapshot.tightest {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(WidgetTheme.pct(t.percent))
                        .font(.system(size: 30, weight: .bold).monospacedDigit())
                        .foregroundStyle(WidgetTheme.tint(t.percent, scoped: t.account.tightestIsScoped))
                    Spacer(minLength: 0)
                }
                Text("\(t.account.alias) · \(t.label)")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if let reset = resetFor(t) {
                    Text("recharges in \(reset)").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 2)
            ForEach(snapshot.accounts.prefix(5)) { a in
                HStack(spacing: 4) {
                    Circle().fill(WidgetTheme.tint(a.tightestPercent, scoped: a.tightestIsScoped)).frame(width: 5, height: 5)
                    Text(a.alias).font(.system(size: 10, weight: a.isActive(now: now) ? .bold : .regular)).lineLimit(1)
                    if a.isActive(now: now) { Circle().fill(WidgetTheme.provider(a.provider)).frame(width: 4, height: 4) }
                    Spacer(minLength: 2)
                    Text(WidgetTheme.pct(a.tightestPercent)).font(.system(size: 10, weight: .semibold).monospacedDigit())
                }
            }
        }
    }

    private func resetFor(_ t: (account: WidgetSnapshot.Account, label: String, percent: Double)) -> String? {
        let a = t.account
        let window: WidgetSnapshot.Window? = t.label == "5h" ? a.session : (t.label == "7d" ? a.weekly : a.scoped.first { $0.label == t.label }?.window)
        return ResetCountdown.compact(until: window?.resetsAt, now: now)
    }
}

/// Medium: one row per account with 5h / 7d / scoped mini bars.
struct MediumView: View {
    let snapshot: WidgetSnapshot
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(snapshot.accounts) { a in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 2).fill(WidgetTheme.provider(a.provider)).frame(width: 3, height: 14)
                    Text(a.alias).font(.system(size: 11, weight: .semibold)).frame(width: 78, alignment: .leading).lineLimit(1)
                        .foregroundStyle(a.isActive(now: now) ? WidgetTheme.provider(a.provider) : .primary)
                    MiniBar(label: "5h", window: a.session, scoped: false)
                    MiniBar(label: "7d", window: a.weekly, scoped: false)
                    if let sc = a.scoped.first {
                        MiniBar(label: sc.label, window: sc.window, scoped: true)
                    } else {
                        Spacer().frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(a.isActive(now: now) ? WidgetTheme.provider(a.provider).opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                .opacity(a.stale ? 0.5 : 1)
            }
            Spacer(minLength: 0)
            Text("updated \(ResetCountdown.compact(until: now, now: snapshot.updatedAt) ?? "just now") ago")
                .font(.system(size: 9)).foregroundStyle(.tertiary)
        }
    }
}

/// Large: gauges with countdowns, close to the panel.
struct LargeView: View {
    let snapshot: WidgetSnapshot
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(snapshot.accounts) { a in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2).fill(WidgetTheme.provider(a.provider)).frame(width: 3, height: 12)
                        Text(a.alias).font(.system(size: 12, weight: .semibold))
                        if a.isActive(now: now) {
                            Text("● active").font(.system(size: 8, weight: .semibold)).foregroundStyle(WidgetTheme.provider(a.provider))
                        } else if let plan = a.planType { Text(plan.uppercased()).font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary) }
                        Spacer()
                        if let l = a.tightestLabel, let p = a.tightestPercent {
                            Text("\(l) \(WidgetTheme.pct(p))").font(.system(size: 11, weight: .bold).monospacedDigit())
                                .foregroundStyle(WidgetTheme.tint(p, scoped: a.tightestIsScoped))
                        }
                    }
                    if let s = a.session { GaugeLine(label: "5h", window: s, scoped: false, now: now) }
                    if let w = a.weekly { GaugeLine(label: "7d", window: w, scoped: false, now: now) }
                    ForEach(a.scoped, id: \.label) { sc in GaugeLine(label: sc.label, window: sc.window, scoped: true, now: now) }
                    if let e = a.error { Text(e).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1) }
                }
                .padding(6)
                .background(a.isActive(now: now) ? WidgetTheme.provider(a.provider).opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .opacity(a.stale ? 0.5 : 1)
            }
            Spacer(minLength: 0)
            Text("updated \(ResetCountdown.compact(until: now, now: snapshot.updatedAt) ?? "just now") ago")
                .font(.system(size: 9)).foregroundStyle(.tertiary)
        }
    }
}

struct MiniBar: View {
    let label: String
    let window: WidgetSnapshot.Window?
    let scoped: Bool

    var body: some View {
        HStack(spacing: 3) {
            Text(label).font(.system(size: 9)).foregroundStyle(.secondary).frame(width: 26, alignment: .trailing).lineLimit(1).minimumScaleFactor(0.7)
            Bar(fraction: (window?.percent ?? 0) / 100, tint: WidgetTheme.tint(window?.percent, scoped: scoped)).frame(height: 5)
            Text(WidgetTheme.pct(window?.percent)).font(.system(size: 9, weight: .semibold).monospacedDigit()).frame(width: 26, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
    }
}

struct GaugeLine: View {
    let label: String
    let window: WidgetSnapshot.Window
    let scoped: Bool
    let now: Date

    var body: some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
            Bar(fraction: window.percent / 100, tint: WidgetTheme.tint(window.percent, scoped: scoped)).frame(height: 5)
            Text(WidgetTheme.pct(window.percent)).font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(WidgetTheme.tint(window.percent, scoped: scoped)).frame(width: 30, alignment: .trailing)
            Text(ResetCountdown.compact(until: window.resetsAt, now: now) ?? "").font(.system(size: 9).monospacedDigit())
                .foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
        }
    }
}

struct Bar: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(tint).frame(width: max(geo.size.height, min(1, max(0, fraction)) * geo.size.width))
            }
        }
    }
}
