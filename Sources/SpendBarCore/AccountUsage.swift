import Foundation

/// Provider-neutral view of one account's usage, what the UI and history store consume.
/// Provider-specific detail stays reachable through `detail`.
public struct AccountUsage: Equatable {
    public enum Detail: Equatable {
        case claude(ClaudeUsageSnapshot)
        case codex(CodexUsageSnapshot)
    }

    /// 5-hour window. Nil when the plan has none (Codex Plus).
    public let session: UsageWindow?
    /// 7-day window.
    public let weekly: UsageWindow?
    /// Per-model / per-surface weekly windows (Claude: Fable etc.). Empty for Codex.
    public let scoped: [ScopedUsageWindow]
    public let planType: String?
    /// Extra-usage spend consumed, in major units of `spendCurrency`. Nil when not reported.
    public let spendUsed: Decimal?
    public let spendCurrency: String?
    public let fetchedAt: Date
    public let detail: Detail

    public init(session: UsageWindow?, weekly: UsageWindow?, scoped: [ScopedUsageWindow], planType: String?,
                spendUsed: Decimal?, spendCurrency: String?, fetchedAt: Date, detail: Detail) {
        self.session = session
        self.weekly = weekly
        self.scoped = scoped
        self.planType = planType
        self.spendUsed = spendUsed
        self.spendCurrency = spendCurrency
        self.fetchedAt = fetchedAt
        self.detail = detail
    }

    public var tightestPercent: Double? {
        ([session, weekly].compactMap { $0?.percent } + scoped.map { $0.window.percent }).max()
    }
}

public extension ClaudeUsageSnapshot {
    var unified: AccountUsage {
        AccountUsage(session: session, weekly: weekly, scoped: scoped, planType: subscriptionType,
                     spendUsed: spend?.used?.decimalValue, spendCurrency: spend?.used?.currency,
                     fetchedAt: fetchedAt, detail: .claude(self))
    }
}

public extension CodexUsageSnapshot {
    var unified: AccountUsage {
        AccountUsage(session: session, weekly: weekly, scoped: [], planType: planType,
                     spendUsed: nil, spendCurrency: nil, fetchedAt: fetchedAt, detail: .codex(self))
    }
}
