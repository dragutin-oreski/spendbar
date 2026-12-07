import Foundation

/// Severity bands shared by the menu bar tint and the panel gauges.
public enum UsageLevel: Equatable {
    case ok
    case warning
    case critical

    public struct Thresholds: Equatable, Sendable {
        public let warning: Double
        public let critical: Double

        public init(warning: Double, critical: Double) {
            self.warning = warning
            self.critical = critical
        }

        /// 5h / 7d windows: green < 70 ≤ amber < 90 ≤ red.
        public static let standard = Thresholds(warning: 70, critical: 90)
        /// Per-model caps (Fable): green < 50 ≤ amber < 80 ≤ red. They fill faster and are the real constraint.
        public static let scoped = Thresholds(warning: 50, critical: 80)
    }

    public init(percent: Double, thresholds: Thresholds = .standard) {
        if percent >= thresholds.critical { self = .critical }
        else if percent >= thresholds.warning { self = .warning }
        else { self = .ok }
    }
}
