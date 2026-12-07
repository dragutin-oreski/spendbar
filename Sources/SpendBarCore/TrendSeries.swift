import Foundation

public struct TrendSample: Equatable, Identifiable {
    public let ts: Date
    public let weekly: Double

    public var id: Date { ts }

    public init(ts: Date, weekly: Double) {
        self.ts = ts
        self.weekly = weekly
    }
}

/// Reduces raw history to a small, evenly bucketed series for the sparkline. At a 3-minute poll a
/// week holds ~3,400 samples; the chart only needs ~a hundred.
public enum TrendSeries {
    public static let span: TimeInterval = 7 * 24 * 3600
    public static let defaultBuckets = 112 // 90-minute buckets over 7 days

    /// Last weekly value per bucket, oldest first. Empty buckets are skipped so gaps show as gaps.
    public static func series(from points: [HistoryPoint], now: Date,
                              span: TimeInterval = TrendSeries.span, buckets: Int = defaultBuckets) -> [TrendSample] {
        guard buckets > 0, span > 0 else { return [] }
        let start = now.addingTimeInterval(-span)
        let width = span / Double(buckets)
        var last: [Int: TrendSample] = [:]
        for p in points {
            guard let weekly = p.weekly, p.ts >= start, p.ts <= now else { continue }
            let index = min(buckets - 1, Int(p.ts.timeIntervalSince(start) / width))
            if let existing = last[index], existing.ts > p.ts { continue }
            last[index] = TrendSample(ts: p.ts, weekly: weekly)
        }
        let bucketed = last.keys.sorted().map { last[$0]! }
        if bucketed.count >= 2 { return bucketed }
        // Fresh install: everything sits in one bucket. Draw the raw samples until history spans more.
        let raw = points.compactMap { p -> TrendSample? in
            guard let w = p.weekly, p.ts >= start, p.ts <= now else { return nil }
            return TrendSample(ts: p.ts, weekly: w)
        }.sorted { $0.ts < $1.ts }
        return Array(raw.suffix(buckets))
    }
}
