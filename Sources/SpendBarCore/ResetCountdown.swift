import Foundation

/// Human-readable time until a window resets ("recharges").
public enum ResetCountdown {
    /// Compact form for gauges: "2h 05m", "3d 4h", "12m", "now". Nil when no reset time is known.
    public static func compact(until resetsAt: Date?, now: Date = Date()) -> String? {
        guard let resetsAt else { return nil }
        let seconds = Int(resetsAt.timeIntervalSince(now).rounded())
        if seconds <= 0 { return "now" }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3600
        let minutes = (seconds % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return String(format: "%dh %02dm", hours, minutes) }
        return "\(max(minutes, 1))m"
    }

    /// Sentence form for tooltips and the CLI: "resets in 2h 05m (at 14:20)". Nil when unknown.
    public static func sentence(until resetsAt: Date?, now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let resetsAt, let compact = compact(until: resetsAt, now: now) else { return nil }
        if compact == "now" { return "resets now" }
        let time = DateFormatter()
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = calendar.isDate(resetsAt, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return "resets in \(compact) (\(time.string(from: resetsAt)))"
    }
}
