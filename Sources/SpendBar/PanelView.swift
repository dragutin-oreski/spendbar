import SpendBarCore
import SwiftUI

struct PanelView: View {
    let poller: Poller
    @AppStorage("refreshIntervalSeconds") private var refreshInterval: Int = 180

    /// Floors: Claude 3 min, Codex 5 min (see PollPolicy). Codex therefore ignores the 3-minute choice.
    private static let intervals: [(label: String, seconds: Int)] = [
        ("3 min", 180), ("5 min", 300), ("10 min", 600), ("15 min", 900),
    ]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 0) {
                header(now: context.date)
                Divider()
                VStack(spacing: 10) {
                    section(.claude, now: context.date)
                    section(.codex, now: context.date)
                    if let error = AppModel.shared.loadError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                    if poller.accounts.isEmpty && AppModel.shared.loadError == nil {
                        EmptyStateView()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                Divider()
                footer
            }
        }
        .frame(width: Theme.panelWidth)
        .background(.ultraThinMaterial)
        .onChange(of: refreshInterval) { _, seconds in
            poller.setInterval(TimeInterval(seconds))
        }
    }

    private func header(now: Date) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(nsImage: MenuBarIcon.image(percent: poller.tightestPercent))
            VStack(alignment: .leading, spacing: 1) {
                Text("SpendBar").font(.system(size: 14, weight: .semibold))
                Text(updatedText(now: now))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(spendSummary)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var spendSummary: String {
        let totals = poller.totalSpend.filter { $0.value > 0 }
        if totals.isEmpty { return "no extra usage" }
        return "extra usage " + totals.sorted { $0.key < $1.key }.map { Theme.money($0.value, currency: $0.key) }.joined(separator: " + ")
    }

    private func updatedText(now: Date) -> String {
        guard let last = poller.lastRefreshAt else { return "not refreshed yet" }
        if now.timeIntervalSince(last) < 60 { return "updated just now" }
        return "updated \(ResetCountdown.compact(until: now, now: last) ?? "") ago"
    }

    @ViewBuilder
    private func section(_ provider: Provider, now: Date) -> some View {
        let states = poller.orderedStates.filter { $0.account.provider == provider }
        if !states.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(provider == .claude ? "CLAUDE" : "CODEX")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 4)
                    .padding(.top, 2)
                ForEach(states, id: \.account.id) { state in
                    AccountCardView(state: state, now: now)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Picker("Refresh", selection: $refreshInterval) {
                ForEach(Self.intervals, id: \.seconds) { item in
                    Text("every \(item.label)").tag(item.seconds)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 110)
            .help("Claude polls at this cadence; Codex at least every 5 min")
            Button {
                Task { await poller.refreshAll() }
            } label: {
                Label("Refresh now", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .controlSize(.small)
                .keyboardShortcut("q")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}


/// No accounts: either nothing was found on first run, or accounts.json lists none.
private struct EmptyStateView: View {
    private static let example = """
    {
      "version": 1,
      "accounts": [
        { "alias": "work", "provider": "claude", "configDir": "~/.claude" },
        { "alias": "codex", "provider": "codex", "configDir": "~/.codex" }
      ]
    }
    """

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No accounts yet").font(.system(size: 13, weight: .semibold))
            Text("SpendBar found no Claude Code or Codex config folder (it looks for ~/.claude, ~/.claude-*, ~/.codex, ~/.codex-*, $CLAUDE_CONFIG_DIR and $CODEX_HOME). Log in to Claude Code or Codex and reopen SpendBar, or list your folders in:")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(AccountsStore.fileURL.path)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(Self.example)
                .font(.system(size: 10, design: .monospaced))
                .textSelection(.enabled)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
            HStack {
                Button("Show in Finder") {
                    let url = AccountsStore.fileURL
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()])
                }
                .controlSize(.small)
                Text("Then quit and reopen SpendBar.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
