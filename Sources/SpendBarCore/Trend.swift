import Foundation

public struct BurnRateEstimate: Equatable {
    /// Weekly percentage points consumed per hour over the sampled segment.
    public let percentPerHour: Double
    /// Hours the estimate is based on.
    public let spanHours: Double
    public let current: Double
    public let resetsAt: Date?
    /// `current + rate × hours_to_reset`, or nil without a reset time.
    public let projectedAtReset: Double?

    public var willExhaustBeforeReset: Bool { (projectedAtReset ?? 0) >= 100 }

    /// When, at the current rate, the weekly window hits 100%. Nil if the rate is not positive; never in the past.
    public func exhaustionDate(from now: Date) -> Date? {
        guard percentPerHour > 0 else { return nil }
        return now.addingTimeInterval(max(0, (100 - current) / percentPerHour * 3600))
    }
}

/// Burn rate from 7-day deltas. The 5h series is a sawtooth and deliberately ignored.
public enum BurnRate {
    /// Only samples within this window are considered.
    public static let lookback: TimeInterval = 24 * 3600
    /// Minimum span between first and last sample for an estimate.
    public static let minimumSpan: TimeInterval = 30 * 60
    /// A weekly drop larger than this means the window reset; only samples after it are used.
    public static let resetDropThreshold = 5.0
    /// The newest sample must be at most this old, or the estimate is stale and withheld.
    public static let maximumStaleness: TimeInterval = 45 * 60

    public static func estimate(points: [HistoryPoint], now: Date) -> BurnRateEstimate? {
        let recent = points
            .filter { $0.ts >= now.addingTimeInterval(-lookback) && $0.weekly != nil }
            .sorted { $0.ts < $1.ts }
        guard let last = recent.last, let current = last.weekly,
              now.timeIntervalSince(last.ts) <= maximumStaleness else { return nil }

        // Walk back from the newest sample until a reset (a drop) is seen.
        var segment: [HistoryPoint] = [last]
        var previous = current
        for p in recent.dropLast().reversed() {
            guard let w = p.weekly else { continue }
            if w - previous > resetDropThreshold { break }
            segment.insert(p, at: 0)
            previous = w
        }
        guard let first = segment.first, let start = first.weekly else { return nil }
        let span = last.ts.timeIntervalSince(first.ts)
        guard span >= minimumSpan else { return nil }

        // Small downward corrections (quota adjustments) are not a negative burn; clamp at zero.
        let rate = max(0, (current - start) / (span / 3600))
        let resetsAt = last.weeklyResetsAt
        let projected: Double? = resetsAt.map { reset in
            let hours = max(0, reset.timeIntervalSince(now) / 3600)
            return current + rate * hours
        }
        return BurnRateEstimate(percentPerHour: rate, spanHours: span / 3600, current: current,
                                resetsAt: resetsAt, projectedAtReset: projected)
    }
}
