import Charts
import SpendBarCore
import SwiftUI

/// Weekly-utilisation sparkline. The line breaks at polling gaps and at weekly resets so a reset
/// reads as a cliff, not a slope; faint rules mark 50% and 100%.
struct SparklineView: View {
    let series: [TrendSample]
    let now: Date
    var tint: Color = .accentColor

    /// Consecutive samples further apart than this are not joined.
    static let gapThreshold: TimeInterval = 2 * TrendSeries.span / Double(TrendSeries.defaultBuckets)

    private struct Segment: Identifiable {
        let id: Int
        let samples: [TrendSample]
    }

    private var segments: [Segment] {
        var result: [[TrendSample]] = []
        for sample in series {
            if let last = result.last?.last,
               sample.ts.timeIntervalSince(last.ts) <= Self.gapThreshold,
               last.weekly - sample.weekly <= BurnRate.resetDropThreshold {
                result[result.count - 1].append(sample)
            } else {
                result.append([sample])
            }
        }
        return result.enumerated().map { Segment(id: $0.offset, samples: $0.element) }
    }

    /// Spans the data on hand: at least the last day, at most the last 7 days.
    private var xDomain: ClosedRange<Date> {
        let earliest = series.first?.ts ?? now
        let start = max(now.addingTimeInterval(-TrendSeries.span), min(earliest, now.addingTimeInterval(-24 * 3600)))
        return start...now
    }

    var body: some View {
        Group {
            if series.count >= 2 {
                Chart {
                    RuleMark(y: .value("half", 50)).foregroundStyle(Color.primary.opacity(0.08)).lineStyle(StrokeStyle(lineWidth: 0.5))
                    RuleMark(y: .value("full", 100)).foregroundStyle(Color.primary.opacity(0.12)).lineStyle(StrokeStyle(lineWidth: 0.5))
                    ForEach(segments) { segment in
                        ForEach(segment.samples) { sample in
                            LineMark(x: .value("time", sample.ts), y: .value("weekly", sample.weekly), series: .value("segment", segment.id))
                                .interpolationMethod(.linear)
                                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                                .foregroundStyle(tint)
                        }
                    }
                    if let last = series.last {
                        PointMark(x: .value("time", last.ts), y: .value("weekly", last.weekly))
                            .symbolSize(18)
                            .foregroundStyle(tint)
                    }
                }
                .chartXScale(domain: xDomain)
                .chartYScale(domain: 0...100)
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartLegend(.hidden)
            } else {
                Color.clear
            }
        }
        .help("Weekly utilisation; breaks in the line are polling gaps or weekly resets")
    }
}
