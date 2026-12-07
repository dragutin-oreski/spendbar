import SpendBarCore
import SwiftUI

struct AccountCardView: View {
    let state: AccountState
    let now: Date

    /// The sparkline only appears once history covers this much time; before that it is a flat line.
    static let sparklineMinimumSpan: TimeInterval = 6 * 3600

    private var usage: AccountUsage? { state.usage }
    private var dimmed: Bool { state.isShowingStaleData }
    private var isActive: Bool { state.isActive(now: now) }
    private var accent: Color { Theme.providerColor(state.account.provider) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let usage {
                gauges(usage)
            } else if state.phase == .loading || state.phase == .idle {
                Text("Loading…").font(.caption).foregroundStyle(.secondary)
            }
            if showsSparkline {
                trend
            }
            if let trend = state.trend, trend.willExhaustBeforeReset {
                statusLine(icon: "flame.fill", tint: Theme.tint(.warning),
                           text: "At this pace the week runs out \(trend.exhaustionDate(from: now).flatMap { ResetCountdown.compact(until: $0, now: now) }.map { "in \($0)" } ?? "before it resets")")
            }
            if let error = state.lastError {
                statusLine(icon: errorIcon(error), tint: error.isConfigurationProblem ? Theme.tint(.critical) : Theme.tint(.warning), text: errorText(error))
            }
            ForEach(state.warnings, id: \.self) { warning in
                statusLine(icon: "exclamationmark.triangle.fill", tint: Theme.tint(.warning), text: warning)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .fill(isActive ? accent.opacity(0.13) : Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(accent.opacity(isActive ? 0.45 : 0), lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.3), value: isActive)
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: Theme.glyph(for: state.account.provider))
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Theme.providerColor(state.account.provider), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(state.account.alias)
                .font(.system(size: 14, weight: .semibold))
            if isActive {
                HStack(spacing: 3) {
                    Circle().fill(accent).frame(width: 6, height: 6)
                    Text(activityText)
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(accent)
                .help("The CLI for this account wrote to its config dir recently")
            } else if let plan = usage?.planType {
                Text(plan.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
            }
            Spacer()
            if state.phase == .loading {
                ProgressView().controlSize(.mini)
            } else if let tightest {
                // Which limit is the binding one, and how full it is.
                HStack(spacing: 4) {
                    Text(tightest.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(Theme.percentText(tightest.percent))
                        .font(.system(size: 15, weight: .bold).monospacedDigit())
                        .foregroundStyle(Theme.tint(percent: tightest.percent, thresholds: tightest.thresholds))
                }
                .opacity(dimmed ? 0.45 : 1)
                .help("The limit closest to running out on this account")
            }
        }
    }

    private var activityText: String {
        guard let last = state.lastActivityAt else { return "active" }
        let seconds = now.timeIntervalSince(last)
        if seconds < 90 { return "active now" }
        return "active \(ResetCountdown.compact(until: now, now: last) ?? "")" + " ago"
    }

    /// The binding limit: highest utilisation across 5h, 7d and per-model caps, with its label and bands.
    private var tightest: (label: String, percent: Double, thresholds: UsageLevel.Thresholds)? {
        guard let usage else { return nil }
        var candidates: [(String, Double, UsageLevel.Thresholds)] = []
        if let s = usage.session { candidates.append(("5h", s.percent, .standard)) }
        if let w = usage.weekly { candidates.append(("7d", w.percent, .standard)) }
        for sc in usage.scoped { candidates.append((sc.label, sc.window.percent, .scoped)) }
        return candidates.max { $0.1 < $1.1 }.map { (label: $0.0, percent: $0.1, thresholds: $0.2) }
    }

    // MARK: gauges

    @ViewBuilder
    private func gauges(_ usage: AccountUsage) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if let session = usage.session {
                GaugeRow(label: "5 h", window: session, now: now, dimmed: dimmed)
            } else {
                HStack(spacing: 10) {
                    Text("5 h").font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
                    Text("no 5-hour window on this plan").font(.caption).foregroundStyle(.tertiary)
                }
            }
            if let weekly = usage.weekly {
                GaugeRow(label: "7 d", window: weekly, now: now, dimmed: dimmed)
            }
            ForEach(Array(usage.scoped.enumerated()), id: \.offset) { _, scoped in
                GaugeRow(label: scoped.label, window: scoped.window, now: now, thresholds: .scoped, height: 5, dimmed: dimmed)
            }
            if usage.session == nil && usage.weekly == nil && usage.scoped.isEmpty {
                Text("no numeric quota reported").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: trend

    /// Stable range label: "24h" until a day of history exists, then "7d".
    private var trendSpanLabel: String {
        guard let first = state.series.first?.ts else { return "" }
        return now.timeIntervalSince(first) >= 24 * 3600 ? "7d" : "24h"
    }

    private var showsSparkline: Bool {
        guard let first = state.series.first?.ts, state.series.count >= 2 else { return false }
        return now.timeIntervalSince(first) >= Self.sparklineMinimumSpan
    }

    private var trend: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("7d usage over \(trendSpanLabel)")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                Spacer()
                if let first = state.series.first, let last = state.series.last {
                    Text("\(Int(first.weekly.rounded())) → \(Int(last.weekly.rounded()))%")
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if let t = state.trend, t.percentPerHour > 0 {
                    Text(String(format: "+%.0f%% / day", t.percentPerHour * 24))
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            SparklineView(series: state.series, now: now, tint: Theme.tint(percent: usage?.weekly?.percent))
                .frame(height: 28)
        }
        .padding(.top, 2)
        .opacity(dimmed ? 0.45 : 1)
    }

    // MARK: status lines

    private func statusLine(icon: String, tint: Color, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).foregroundStyle(.secondary)
        }
        .font(.caption)
        .lineLimit(2)
    }

    private func errorIcon(_ error: FetchError) -> String {
        switch error {
        case .staleCredential, .unauthorized: return "key.slash"
        case .rateLimited: return "hourglass"
        case .missingConfigDir, .noCredential, .codexNotInstalled: return "folder.badge.questionmark"
        case .keychainDenied, .forbidden: return "lock.slash"
        case .parse: return "questionmark.square.dashed"
        case .transport, .http, .codex: return "wifi.exclamationmark"
        }
    }

    private func errorText(_ error: FetchError) -> String {
        switch error {
        case .staleCredential: return "Token expired. Run the CLI in this account's dir to refresh."
        case .unauthorized: return "Token rejected (401). Log in again in this account's dir."
        case .forbidden: return "Token lacks the usage scope (403)."
        case .rateLimited: return "Rate limited. Retrying \(state.nextPollAt.flatMap { ResetCountdown.compact(until: $0, now: now) }.map { "in \($0)" } ?? "with backoff")."
        case .missingConfigDir(let path): return "Config dir not found: \(path)"
        case .noCredential: return "No credential found for this dir."
        case .keychainDenied: return "Keychain access denied."
        case .parse: return "Unrecognised API response. The endpoint may have changed."
        case .transport(let m): return "Network error: \(m)"
        case .http(let status): return "HTTP \(status) from the usage API."
        case .codexNotInstalled: return "codex CLI not found."
        case .codex(let m): return "Codex app-server: \(m)"
        }
    }
}
