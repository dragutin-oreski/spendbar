import Foundation
import Testing
@testable import SpendBarCore

private func usage(weekly: Double, session: Double? = 10, resetsIn: TimeInterval = 48 * 3600, at: Date = Date()) -> AccountUsage {
    AccountUsage(session: session.map { UsageWindow(percent: $0, resetsAt: nil) },
                 weekly: UsageWindow(percent: weekly, resetsAt: at.addingTimeInterval(resetsIn)),
                 scoped: [ScopedUsageWindow(label: "Fable", kind: "weekly_scoped", window: UsageWindow(percent: weekly + 20, resetsAt: nil), isActive: true)],
                 planType: "max", spendUsed: 0, spendCurrency: "USD", fetchedAt: at,
                 detail: .codex(CodexUsageSnapshot(session: nil, weekly: nil, otherWindows: [], planType: nil, limitId: nil, credits: nil,
                                                   ordinaryUsageAllowed: nil, spendControlReached: nil, rateLimitReachedType: nil,
                                                   resetCreditsAvailable: nil, fetchedAt: at)))
}

/// Scripted fetcher: each call pops the next outcome for that account id.
private final class ScriptedFetcher: UsageFetcher, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [String: [Result<FetchResult, FetchError>]]
    private(set) var calls: [String] = []

    init(_ script: [String: [Result<FetchResult, FetchError>]]) { self.script = script }

    func fetch(_ account: Account) async throws -> FetchResult {
        try next(for: account.id).get()
    }

    private func next(for id: String) -> Result<FetchResult, FetchError> {
        lock.lock(); defer { lock.unlock() }
        calls.append(id)
        guard var queue = script[id], !queue.isEmpty else { return .failure(.transport("script exhausted")) }
        let next = queue.removeFirst()
        script[id] = queue
        return next
    }
}

@Suite struct PollPolicyTests {
    let policy = PollPolicy()

    @Test func successUsesProviderIntervalAndClearsBackoff() {
        #expect(policy.nextDelay(for: .claude, after: nil, backoffLevel: 3) == (180, 0))
        #expect(policy.nextDelay(for: .codex, after: nil, backoffLevel: 1) == (300, 0))
    }

    @Test func rateLimitBackoffDoublesToCap() {
        var level = 0
        var delays: [TimeInterval] = []
        for _ in 0..<5 {
            let r = policy.nextDelay(for: .claude, after: .rateLimited(retryAfter: nil), backoffLevel: level)
            delays.append(r.delay)
            level = r.level
        }
        #expect(delays == [180, 360, 720, 900, 900])
        #expect(level == 5)
    }

    @Test func retryAfterHeaderWinsWhenLongerButIsCapped() {
        #expect(policy.nextDelay(for: .claude, after: .rateLimited(retryAfter: 500), backoffLevel: 0).delay == 500)
        #expect(policy.nextDelay(for: .claude, after: .rateLimited(retryAfter: 5000), backoffLevel: 0).delay == 900)
        #expect(policy.nextDelay(for: .claude, after: .rateLimited(retryAfter: 10), backoffLevel: 1).delay == 360)
    }

    @Test func configurationProblemsPollSlowly() {
        #expect(policy.nextDelay(for: .claude, after: .staleCredential(expiresAt: Date()), backoffLevel: 0).delay == 600)
        #expect(policy.nextDelay(for: .codex, after: .codexNotInstalled, backoffLevel: 2) == (600, 0))
    }

    @Test func transientErrorsKeepNormalInterval() {
        #expect(policy.nextDelay(for: .claude, after: .transport("boom"), backoffLevel: 0) == (180, 0))
        #expect(policy.nextDelay(for: .codex, after: .http(status: 500), backoffLevel: 0) == (300, 0))
    }
}

@Suite struct PollerTests {
    let work = Account(alias: "work", provider: .claude, configDir: "~/.claude")
    let codex = Account(alias: "codex", provider: .codex, configDir: "~/.codex")

    @Test @MainActor func successPopulatesStateAndHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spendbar-poller-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = HistoryStore(directory: dir)
        let fetcher = ScriptedFetcher([work.id: [.success(FetchResult(usage: usage(weekly: 27), warnings: ["legacy entry"]))]])
        let poller = Poller(accounts: [work], fetcher: fetcher, history: history)

        let now = Date()
        let delay = await poller.pollOnce(work.id, now: now)
        let state = try #require(poller.states[work.id])
        #expect(delay == 180)
        #expect(state.phase == .ok)
        #expect(state.usage?.weekly?.percent == 27)
        #expect(state.warnings == ["legacy entry"])
        #expect(state.lastError == nil)
        #expect(state.lastSuccessAt == now)
        #expect(state.nextPollAt == now.addingTimeInterval(180))
        #expect(poller.tightestPercent == 47) // the Fable scoped window
        let points = try history.load(accountID: work.id)
        #expect(points.count == 1)
        #expect(points.first?.weekly == 27)
        #expect(points.first?.scoped == ["Fable": 47])
    }

    @Test @MainActor func failureKeepsPreviousUsageAndBacksOff() async throws {
        let fetcher = ScriptedFetcher([work.id: [
            .success(FetchResult(usage: usage(weekly: 30), warnings: [])),
            .failure(.rateLimited(retryAfter: nil)),
            .failure(.rateLimited(retryAfter: nil)),
            .success(FetchResult(usage: usage(weekly: 31), warnings: [])),
        ]])
        let poller = Poller(accounts: [work], fetcher: fetcher)

        _ = await poller.pollOnce(work.id)
        let d1 = await poller.pollOnce(work.id)
        var state = try #require(poller.states[work.id])
        #expect(d1 == 180)
        #expect(state.phase == .failed)
        #expect(state.isShowingStaleData)
        #expect(state.usage?.weekly?.percent == 30)
        #expect(state.lastError == .rateLimited(retryAfter: nil))
        #expect(state.backoffLevel == 1)

        let d2 = await poller.pollOnce(work.id)
        #expect(d2 == 360)
        #expect(poller.states[work.id]?.backoffLevel == 2)

        let d3 = await poller.pollOnce(work.id)
        state = try #require(poller.states[work.id])
        #expect(d3 == 180)
        #expect(state.phase == .ok)
        #expect(state.backoffLevel == 0)
        #expect(state.usage?.weekly?.percent == 31)
        #expect(!state.isShowingStaleData)
    }

    /// An older in-flight poll must not overwrite the result of a newer one.
    @Test @MainActor func supersededPollIsDiscarded() async throws {
        final class Gate: UsageFetcher, @unchecked Sendable {
            let lock = NSLock()
            var continuations: [CheckedContinuation<FetchResult, Error>] = []
            func fetch(_ account: Account) async throws -> FetchResult {
                try await withCheckedThrowingContinuation { c in
                    lock.lock(); continuations.append(c); lock.unlock()
                }
            }
            func release(_ index: Int, with result: FetchResult) {
                lock.lock(); let c = continuations[index]; lock.unlock()
                c.resume(returning: result)
            }
        }
        let gate = Gate()
        let poller = Poller(accounts: [work], fetcher: gate)
        let first = Task { await poller.pollOnce(work.id) }
        let second = Task { await poller.pollOnce(work.id) }
        while gate.continuations.count < 2 { await Task.yield() }
        gate.release(1, with: FetchResult(usage: usage(weekly: 50), warnings: []))   // newer completes first
        _ = await second.value
        gate.release(0, with: FetchResult(usage: usage(weekly: 10), warnings: []))   // older lands late
        _ = await first.value
        #expect(poller.states[work.id]?.usage?.weekly?.percent == 50)
    }

    @Test @MainActor func intervalIsFlooredPerProvider() {
        let poller = Poller(accounts: [work, codex], fetcher: ScriptedFetcher([:]))
        poller.setInterval(60)
        #expect(poller.policy.claudeInterval == 180)
        #expect(poller.policy.codexInterval == 300)
        poller.setInterval(600)
        #expect(poller.policy.claudeInterval == 600)
        #expect(poller.policy.codexInterval == 600)
    }

    @Test @MainActor func nonFetchErrorBecomesTransport() async throws {
        struct Weird: Error {}
        final class Throwing: UsageFetcher, @unchecked Sendable {
            func fetch(_ account: Account) async throws -> FetchResult { throw Weird() }
        }
        let poller = Poller(accounts: [codex], fetcher: Throwing())
        let delay = await poller.pollOnce(codex.id)
        #expect(delay == 300)
        guard case .transport = poller.states[codex.id]?.lastError else { Issue.record("expected transport"); return }
    }

    @Test @MainActor func refreshAllPollsEveryAccountAndOrdersStates() async throws {
        let fetcher = ScriptedFetcher([
            work.id: [.success(FetchResult(usage: usage(weekly: 10), warnings: []))],
            codex.id: [.failure(.codexNotInstalled)],
        ])
        let poller = Poller(accounts: [work, codex], fetcher: fetcher)
        await poller.refreshAll()
        #expect(Set(fetcher.calls) == [work.id, codex.id])
        #expect(poller.orderedStates.map(\.account.alias) == ["work", "codex"])
        #expect(poller.states[codex.id]?.lastError == .codexNotInstalled)
        #expect(poller.tightestPercent == 30)
        #expect(!poller.isRunning)
    }
}

@Suite struct HistoryStoreTests {
    private func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("spendbar-history-\(UUID().uuidString)")
    }

    @Test func appendLoadRoundTripKeepsOrderAndSkipsGarbage() throws {
        let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_789_000_000)
        try store.append(accountID: "claude:work", point: HistoryPoint(ts: t0, session: 1, weekly: 2, weeklyResetsAt: nil, scoped: ["Fable": 3], spendUsed: Decimal(string: "1.25")))
        try store.append(accountID: "claude:work", point: HistoryPoint(ts: t0.addingTimeInterval(60), session: nil, weekly: 2.5, weeklyResetsAt: t0.addingTimeInterval(3600), scoped: [:], spendUsed: nil))
        // corrupt line in the middle
        let url = store.fileURL(accountID: "claude:work")
        let h = try FileHandle(forWritingTo: url); try h.seekToEnd(); try h.write(contentsOf: Data("{not json\n".utf8)); try h.close()
        try store.append(accountID: "claude:work", point: HistoryPoint(ts: t0.addingTimeInterval(120), session: 5, weekly: 6, weeklyResetsAt: nil, scoped: [:], spendUsed: nil))

        let points = try store.load(accountID: "claude:work")
        #expect(points.count == 3)
        #expect(points.map(\.weekly) == [2, 2.5, 6])
        #expect(points[0].scoped == ["Fable": 3])
        #expect(points[0].spendUsed == Decimal(string: "1.25"))
        #expect(points[1].weeklyResetsAt == t0.addingTimeInterval(3600))
        #expect(try store.latest(accountID: "claude:work")?.weekly == 6)
        #expect(try store.load(accountID: "claude:work", since: t0.addingTimeInterval(90)).count == 1)
        #expect(try store.load(accountID: "nobody").isEmpty)
        #expect(url.lastPathComponent.hasPrefix("claude_work-"))
        #expect(url.lastPathComponent.hasSuffix(".jsonl"))
        #expect(store.fileURL(accountID: "claude:work") != store.fileURL(accountID: "claude_work"), "sanitised twins must not share a file")
    }

    @Test func pruneDropsOldSamples() throws {
        let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, retention: 3600)
        let now = Date()
        for hours in [-5.0, -2.0, -0.5] {
            try store.append(accountID: "a", point: HistoryPoint(ts: now.addingTimeInterval(hours * 3600), session: nil, weekly: 1, weeklyResetsAt: nil, scoped: [:], spendUsed: nil))
        }
        try store.prune(accountID: "a", now: now)
        let kept = try store.load(accountID: "a")
        #expect(kept.count == 1)
        #expect(abs(kept[0].ts.timeIntervalSince(now.addingTimeInterval(-1800))) < 1) // ISO 8601 storage is whole seconds
    }

    @Test func historyPointFromUsage() {
        let at = Date(timeIntervalSince1970: 1_789_000_000)
        let p = HistoryPoint(usage: usage(weekly: 40, session: 5, resetsIn: 7200, at: at), at: at)
        #expect(p.session == 5)
        #expect(p.weekly == 40)
        #expect(p.weeklyResetsAt == at.addingTimeInterval(7200))
        #expect(p.scoped == ["Fable": 60])
        #expect(p.spendUsed == 0)
    }
}

@Suite struct BurnRateTests {
    private func point(hoursAgo: Double, weekly: Double?, resetIn: TimeInterval = 48 * 3600, now: Date) -> HistoryPoint {
        HistoryPoint(ts: now.addingTimeInterval(-hoursAgo * 3600), session: nil, weekly: weekly,
                     weeklyResetsAt: now.addingTimeInterval(resetIn), scoped: [:], spendUsed: nil)
    }

    @Test func steadyBurnProjectsLinearly() throws {
        let now = Date()
        let pts = [point(hoursAgo: 6, weekly: 40, now: now), point(hoursAgo: 3, weekly: 46, now: now), point(hoursAgo: 0, weekly: 52, now: now)]
        let e = try #require(BurnRate.estimate(points: pts, now: now))
        #expect(abs(e.percentPerHour - 2) < 1e-9)
        #expect(abs(e.spanHours - 6) < 1e-9)
        #expect(e.current == 52)
        let expectedProjection: Double = 52 + 2 * 48
        let projected: Double = e.projectedAtReset ?? 0
        #expect(abs(projected - expectedProjection) < 1e-6)
        #expect(e.willExhaustBeforeReset)
        let exhaust = try #require(e.exhaustionDate(from: now))
        #expect(abs(exhaust.timeIntervalSince(now) - 24 * 3600) < 1)
    }

    @Test func slowBurnDoesNotExhaust() throws {
        let now = Date()
        let pts = [point(hoursAgo: 10, weekly: 10, now: now), point(hoursAgo: 0, weekly: 12, now: now)]
        let e = try #require(BurnRate.estimate(points: pts, now: now))
        #expect(abs(e.percentPerHour - 0.2) < 1e-9)
        #expect(!e.willExhaustBeforeReset)
    }

    @Test func resetSplitsTheSegment() throws {
        let now = Date()
        // 80 → 90, then the week resets to 3, then 3 → 5 over the last two hours.
        let pts = [point(hoursAgo: 8, weekly: 80, now: now), point(hoursAgo: 6, weekly: 90, now: now),
                   point(hoursAgo: 2, weekly: 3, now: now), point(hoursAgo: 0, weekly: 5, now: now)]
        let e = try #require(BurnRate.estimate(points: pts, now: now))
        #expect(abs(e.percentPerHour - 1) < 1e-9)
        #expect(abs(e.spanHours - 2) < 1e-9)
    }

    @Test func staleLatestSampleWithholdsEstimate() {
        let now = Date()
        let pts = [point(hoursAgo: 6, weekly: 10, now: now), point(hoursAgo: 2, weekly: 20, now: now)]
        #expect(BurnRate.estimate(points: pts, now: now) == nil)
    }

    @Test func downwardCorrectionClampsRateAtZero() throws {
        let now = Date()
        let pts = [point(hoursAgo: 3, weekly: 22, now: now), point(hoursAgo: 0, weekly: 20, now: now)]
        let e = try #require(BurnRate.estimate(points: pts, now: now))
        #expect(e.percentPerHour == 0)
        #expect(e.exhaustionDate(from: now) == nil)
        #expect(!e.willExhaustBeforeReset)
    }

    @Test func alreadyExhaustedNeverProjectsIntoThePast() throws {
        let now = Date()
        let pts = [point(hoursAgo: 2, weekly: 96, now: now), point(hoursAgo: 0, weekly: 100, now: now)]
        let e = try #require(BurnRate.estimate(points: pts, now: now))
        #expect(e.exhaustionDate(from: now) == now)
    }

    @Test func tooShortOrTooOldReturnsNil() {
        let now = Date()
        #expect(BurnRate.estimate(points: [], now: now) == nil)
        #expect(BurnRate.estimate(points: [point(hoursAgo: 0.1, weekly: 5, now: now), point(hoursAgo: 0, weekly: 6, now: now)], now: now) == nil)
        #expect(BurnRate.estimate(points: [point(hoursAgo: 30, weekly: 5, now: now), point(hoursAgo: 26, weekly: 6, now: now)], now: now) == nil)
        #expect(BurnRate.estimate(points: [point(hoursAgo: 3, weekly: nil, now: now), point(hoursAgo: 0, weekly: nil, now: now)], now: now) == nil)
    }

    @Test func noResetTimeMeansNoProjection() throws {
        let now = Date()
        var pts = [point(hoursAgo: 2, weekly: 10, now: now), point(hoursAgo: 0, weekly: 14, now: now)]
        pts = pts.map { HistoryPoint(ts: $0.ts, session: nil, weekly: $0.weekly, weeklyResetsAt: nil, scoped: [:], spendUsed: nil) }
        let e = try #require(BurnRate.estimate(points: pts, now: now))
        #expect(e.projectedAtReset == nil)
        #expect(!e.willExhaustBeforeReset)
    }
}

@Suite struct UsageLevelTests {
    @Test func bands() {
        #expect(UsageLevel(percent: 0) == .ok)
        #expect(UsageLevel(percent: 69.9) == .ok)
        #expect(UsageLevel(percent: 70) == .warning)
        #expect(UsageLevel(percent: 89.9) == .warning)
        #expect(UsageLevel(percent: 90) == .critical)
        #expect(UsageLevel(percent: 100) == .critical)
        #expect(UsageLevel(percent: 49.9, thresholds: .scoped) == .ok)
        #expect(UsageLevel(percent: 50, thresholds: .scoped) == .warning)
        #expect(UsageLevel(percent: 80, thresholds: .scoped) == .critical)
    }
}

@Suite struct TrendSeriesTests {
    private func point(hoursAgo: Double, weekly: Double?, now: Date) -> HistoryPoint {
        HistoryPoint(ts: now.addingTimeInterval(-hoursAgo * 3600), session: nil, weekly: weekly, weeklyResetsAt: nil, scoped: [:], spendUsed: nil)
    }

    @Test func keepsLastValuePerBucketAndSkipsEmptyOnes() {
        let now = Date()
        // 4 buckets of 1h over a 4h span.
        let pts = [point(hoursAgo: 3.9, weekly: 10, now: now), point(hoursAgo: 3.2, weekly: 12, now: now),
                   point(hoursAgo: 0.5, weekly: 30, now: now), point(hoursAgo: 0.1, weekly: 31, now: now),
                   point(hoursAgo: 1.5, weekly: nil, now: now)]
        let s = TrendSeries.series(from: pts, now: now, span: 4 * 3600, buckets: 4)
        #expect(s.map(\.weekly) == [12, 31])
        #expect(s[0].ts == now.addingTimeInterval(-3.2 * 3600))
    }

    @Test func ignoresOutOfRangeAndOrdersOldestFirst() {
        let now = Date()
        let pts = [point(hoursAgo: 0.2, weekly: 5, now: now), point(hoursAgo: 9, weekly: 99, now: now),
                   point(hoursAgo: -1, weekly: 99, now: now), point(hoursAgo: 2.5, weekly: 3, now: now)]
        let s = TrendSeries.series(from: pts, now: now, span: 4 * 3600, buckets: 4)
        #expect(s.map(\.weekly) == [3, 5])
        #expect(TrendSeries.series(from: pts, now: now, span: 0).isEmpty)
        #expect(TrendSeries.series(from: [], now: now).isEmpty)
    }

    @Test func singleBucketFallsBackToRawSamples() {
        let now = Date()
        let pts = [point(hoursAgo: 0.3, weekly: 5, now: now), point(hoursAgo: 0.2, weekly: 6, now: now), point(hoursAgo: 0.1, weekly: 7, now: now)]
        let s = TrendSeries.series(from: pts, now: now, span: 4 * 3600, buckets: 4)
        #expect(s.map(\.weekly) == [5, 6, 7])
        #expect(TrendSeries.series(from: [pts[0]], now: now, span: 4 * 3600, buckets: 4).count == 1)
    }
}
