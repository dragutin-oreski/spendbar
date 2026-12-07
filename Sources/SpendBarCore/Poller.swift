import Foundation
import Observation

/// Scheduling rules. Pure so they can be tested without a clock.
public struct PollPolicy: Equatable, Sendable {
    /// Verified-safe floors: 180s per token for the rate-limited Claude usage endpoint, 300s for Codex. The UI cannot go below these.
    public static let minimumClaudeInterval: TimeInterval = 180
    public static let minimumCodexInterval: TimeInterval = 300

    public var claudeInterval: TimeInterval = 180
    public var codexInterval: TimeInterval = 300
    /// 429 backoff: base × 2^level, capped. 180 → 360 → 720 → 900.
    public var backoffBase: TimeInterval = 180
    public var backoffCap: TimeInterval = 900
    /// Configuration problems (stale token, missing dir) are re-checked at this slower cadence.
    public var configProblemInterval: TimeInterval = 600

    public init() {}

    public func interval(for provider: Provider) -> TimeInterval {
        provider == .claude ? claudeInterval : codexInterval
    }

    /// Returns the delay before the next poll and the new backoff level.
    public func nextDelay(for provider: Provider, after error: FetchError?, backoffLevel: Int) -> (delay: TimeInterval, level: Int) {
        guard let error else { return (interval(for: provider), 0) }
        if error.isRateLimited {
            let delay = min(backoffBase * pow(2, Double(backoffLevel)), backoffCap)
            if case .rateLimited(let retryAfter?) = error, retryAfter > delay {
                return (min(retryAfter, backoffCap), backoffLevel + 1)
            }
            return (delay, backoffLevel + 1)
        }
        if error.isConfigurationProblem { return (configProblemInterval, 0) }
        return (interval(for: provider), 0)
    }
}

public struct AccountState: Equatable {
    public enum Phase: Equatable {
        case idle
        case loading
        case ok
        case failed
    }

    public let account: Account
    public var phase: Phase = .idle
    public var usage: AccountUsage?
    public var lastSuccessAt: Date?
    public var lastAttemptAt: Date?
    public var lastError: FetchError?
    public var warnings: [String] = []
    public var backoffLevel: Int = 0
    public var nextPollAt: Date?
    /// Weekly burn-rate projection from local history, if enough samples exist.
    public var trend: BurnRateEstimate?
    /// Downsampled 7-day weekly series for the sparkline.
    public var series: [TrendSample] = []
    /// Last time the CLI for this account wrote to its config dir (see `ActivityProbe`).
    public var lastActivityAt: Date?

    public func isActive(now: Date = Date()) -> Bool { ActivityProbe.isActive(lastActivity: lastActivityAt, now: now) }

    public init(account: Account) { self.account = account }

    /// True when the displayed usage is from an earlier successful poll and the latest attempt failed.
    public var isShowingStaleData: Bool { phase == .failed && usage != nil }
}

/// Owns one polling loop per account. Main-actor so SwiftUI can observe it directly.
@Observable
@MainActor
public final class Poller {
    public private(set) var states: [String: AccountState] = [:]
    public private(set) var isRunning = false

    public let accounts: [Account]
    /// Mutable so the UI can change the cadence; loops pick it up on their next iteration.
    public var policy: PollPolicy
    private let fetcher: any UsageFetcher
    private let history: HistoryStore?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var activityTask: Task<Void, Never>?
    /// How often the local activity probe runs while the poller is running.
    public var activityInterval: TimeInterval = 60
    /// Bumped per attempt; a completion whose generation is no longer current is discarded.
    private var generations: [String: Int] = [:]
    /// Called on the main actor after every completed poll (success or failure).
    public var onUpdate: ((Poller) -> Void)?

    public init(accounts: [Account], fetcher: any UsageFetcher, history: HistoryStore? = nil, policy: PollPolicy = PollPolicy()) {
        self.accounts = accounts
        self.fetcher = fetcher
        self.history = history
        self.policy = policy
        for account in accounts {
            var state = AccountState(account: account)
            if let history {
                try? history.prune(accountID: account.id)
                if let points = try? history.load(accountID: account.id) {
                    let now = Date()
                    state.trend = BurnRate.estimate(points: points, now: now)
                    state.series = TrendSeries.series(from: points, now: now)
                }
            }
            states[account.id] = state
        }
    }

    public var orderedStates: [AccountState] {
        accounts.compactMap { states[$0.id] }
    }

    /// Highest utilisation across every account with data; drives the menu bar item.
    public var tightestPercent: Double? {
        orderedStates.compactMap { $0.usage?.tightestPercent }.max()
    }

    public var lastRefreshAt: Date? {
        orderedStates.compactMap(\.lastSuccessAt).max()
    }

    /// Sum of reported extra-usage spend across accounts, by currency.
    public var totalSpend: [String: Decimal] {
        var totals: [String: Decimal] = [:]
        for state in orderedStates {
            if let spend = state.usage?.spendUsed { totals[state.usage?.spendCurrency ?? "USD", default: 0] += spend }
        }
        return totals
    }


    public func start() {
        guard !isRunning else { return }
        isRunning = true
        for account in accounts { startLoop(account) }
        activityTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshActivity()
                do { try await Task.sleep(for: .seconds(self.activityInterval)) } catch { return }
            }
        }
    }

    public func stop() {
        isRunning = false
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        activityTask?.cancel()
        activityTask = nil
    }

    /// Stats the CLIs' files for every account (off the main actor) and records last-activity times.
    public func refreshActivity(now: Date = Date()) async {
        let accounts = self.accounts
        let store = ClaudeCredentialStore()
        let results: [String: Date?] = await Task.detached(priority: .utility) {
            var out: [String: Date?] = [:]
            for account in accounts {
                let dir = store.expandConfigDir(account.configDir)
                out[account.id] = ActivityProbe.lastActivity(provider: account.provider, configDir: dir, now: now)
            }
            return out
        }.value
        var changed = false
        for (id, date) in results {
            if states[id]?.lastActivityAt != date {
                states[id]?.lastActivityAt = date
                changed = true
            }
        }
        if changed { onUpdate?(self) }
    }

    /// Polls every account now and restarts the loops from this instant. Any poll already in flight
    /// is superseded: its result is discarded when it lands.
    public func refreshAll() async {
        let wasRunning = isRunning
        stop()
        await withTaskGroup(of: Void.self) { group in
            for account in accounts {
                group.addTask { await self.pollOnce(account.id) }
            }
        }
        if wasRunning { start() }
    }

    /// Applies a user-chosen cadence, floored at each provider's verified-safe minimum.
    public func setInterval(_ seconds: TimeInterval) {
        policy.claudeInterval = max(seconds, PollPolicy.minimumClaudeInterval)
        policy.codexInterval = max(seconds, PollPolicy.minimumCodexInterval)
        if isRunning {
            stop()
            start()
        }
    }

    private func startLoop(_ account: Account) {
        tasks[account.id]?.cancel()
        tasks[account.id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delay = await self.pollOnce(account.id)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    /// One fetch for one account. Returns the delay until the next poll per policy.
    @discardableResult
    public func pollOnce(_ accountID: String, now: Date = Date()) async -> TimeInterval {
        guard var state = states[accountID] else { return policy.claudeInterval }
        let generation = (generations[accountID] ?? 0) + 1
        generations[accountID] = generation
        state.phase = .loading
        state.lastAttemptAt = now
        states[accountID] = state

        let outcome: Result<FetchResult, FetchError>
        do {
            outcome = .success(try await fetcher.fetch(state.account))
        } catch let error as FetchError {
            outcome = .failure(error)
        } catch {
            outcome = .failure(.transport("\(error)"))
        }

        // A newer attempt started while we awaited: drop this result rather than overwrite it.
        guard generations[accountID] == generation, var latest = states[accountID] else { return policy.claudeInterval }
        let delay: TimeInterval
        switch outcome {
        case .success(let result):
            latest.phase = .ok
            latest.usage = result.usage
            latest.warnings = result.warnings
            latest.lastError = nil
            latest.lastSuccessAt = now
            (delay, latest.backoffLevel) = policy.nextDelay(for: state.account.provider, after: nil, backoffLevel: latest.backoffLevel)
            if let history {
                do {
                    try history.append(accountID: accountID, point: HistoryPoint(usage: result.usage, at: now))
                } catch {
                    latest.warnings.append("history not saved: \(error.localizedDescription)")
                }
                if let points = try? history.load(accountID: accountID, since: now.addingTimeInterval(-TrendSeries.span)) {
                    latest.trend = BurnRate.estimate(points: points, now: now)
                    latest.series = TrendSeries.series(from: points, now: now)
                }
            }
        case .failure(let error):
            latest.phase = .failed
            latest.lastError = error
            (delay, latest.backoffLevel) = policy.nextDelay(for: state.account.provider, after: error, backoffLevel: latest.backoffLevel)
        }
        latest.nextPollAt = now.addingTimeInterval(delay)
        states[accountID] = latest
        onUpdate?(self)
        return delay
    }
}
