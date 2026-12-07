import Foundation

// MARK: - Model

/// One rate-limit window. `percent` is 0–100 (verified live: the flat `utilization` and the
/// `limits[].percent` fields carry the same 0–100 number for the same window).
public struct UsageWindow: Equatable {
    public let percent: Double
    public let resetsAt: Date?

    public init(percent: Double, resetsAt: Date?) {
        self.percent = percent
        self.resetsAt = resetsAt
    }
}

/// A window scoped to a model or surface (e.g. the weekly "Fable" cap). `label` is the human-facing
/// `scope.model.display_name`; `scope.model.id` is null in practice, so there is nothing better to key on.
public struct ScopedUsageWindow: Equatable {
    public let label: String
    public let kind: String
    public let window: UsageWindow
    public let isActive: Bool?

    public init(label: String, kind: String, window: UsageWindow, isActive: Bool?) {
        self.label = label
        self.kind = kind
        self.window = window
        self.isActive = isActive
    }
}

public struct Money: Equatable {
    public let amountMinor: Int
    public let currency: String
    public let exponent: Int

    public init(amountMinor: Int, currency: String, exponent: Int) {
        self.amountMinor = amountMinor
        self.currency = currency
        self.exponent = exponent
    }

    public var decimalValue: Decimal {
        Decimal(amountMinor) / pow(Decimal(10), exponent)
    }
}

/// The `spend` block: extra-usage credits actually consumed (this is the "spend" the panel header sums).
public struct SpendInfo: Equatable {
    public let used: Money?
    public let limit: Money?
    public let percent: Double?
    public let severity: String?
    public let enabled: Bool

    public init(used: Money?, limit: Money?, percent: Double?, severity: String?, enabled: Bool) {
        self.used = used
        self.limit = limit
        self.percent = percent
        self.severity = severity
        self.enabled = enabled
    }
}

public struct ExtraUsageInfo: Equatable {
    public let isEnabled: Bool
    public let utilization: Double?
    public let usedCredits: Double?
    public let monthlyLimit: Double?

    public init(isEnabled: Bool, utilization: Double?, usedCredits: Double?, monthlyLimit: Double?) {
        self.isEnabled = isEnabled
        self.utilization = utilization
        self.usedCredits = usedCredits
        self.monthlyLimit = monthlyLimit
    }
}

public enum ClaudeUsageShape: String, Equatable {
    /// Newer response: `limits[]` present and non-empty. This is where per-model (Fable) caps live.
    case limits
    /// Legacy response: only the flat `five_hour` / `seven_day` / `seven_day_<model>` fields.
    case flat
}

public struct ClaudeUsageSnapshot: Equatable {
    public let shape: ClaudeUsageShape
    /// 5-hour rolling window ("session").
    public let session: UsageWindow?
    /// 7-day all-models window.
    public let weekly: UsageWindow?
    /// Per-model / per-surface weekly windows, in response order (Fable, Opus, Sonnet, ... whatever appears).
    public let scoped: [ScopedUsageWindow]
    /// `limits[]` entries of a kind this parser does not know. Surfaced rather than dropped.
    public let otherLimits: [ScopedUsageWindow]
    public let extraUsage: ExtraUsageInfo?
    public let spend: SpendInfo?
    public let subscriptionType: String?
    public let rateLimitTier: String?
    public let fetchedAt: Date

    public init(shape: ClaudeUsageShape, session: UsageWindow?, weekly: UsageWindow?,
                scoped: [ScopedUsageWindow], otherLimits: [ScopedUsageWindow],
                extraUsage: ExtraUsageInfo?, spend: SpendInfo?,
                subscriptionType: String?, rateLimitTier: String?, fetchedAt: Date) {
        self.shape = shape
        self.session = session
        self.weekly = weekly
        self.scoped = scoped
        self.otherLimits = otherLimits
        self.extraUsage = extraUsage
        self.spend = spend
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
        self.fetchedAt = fetchedAt
    }

    /// Highest utilisation across every window in this snapshot; drives the menu bar tint.
    public var tightestPercent: Double? {
        let all = [session, weekly].compactMap { $0?.percent } + scoped.map { $0.window.percent }
        return all.max()
    }
}

public enum ClaudeUsageParseError: Error, CustomStringConvertible {
    case invalidJSON(Error)
    /// Neither `limits[]` nor the flat windows were present. Deliberately loud: rendering zeros here
    /// would hide an API change (e.g. a rotated `anthropic-beta` header value).
    case unrecognizedShape(topLevelKeys: [String])

    public var description: String {
        switch self {
        case .invalidJSON(let e): return "usage response is not JSON: \(e)"
        case .unrecognizedShape(let keys): return "usage response has neither limits[] nor five_hour/seven_day; keys: \(keys.sorted())"
        }
    }
}

// MARK: - Parser

/// The single place that knows about both response shapes. Keep every shape-specific assumption here.
public enum ClaudeUsageParser {
    public static func parse(_ data: Data, fetchedAt: Date = Date()) throws -> ClaudeUsageSnapshot {
        let raw: RawUsageResponse
        do {
            raw = try JSONDecoder().decode(RawUsageResponse.self, from: data)
        } catch {
            throw ClaudeUsageParseError.invalidJSON(error)
        }

        let extra = raw.extraUsage.map {
            ExtraUsageInfo(isEnabled: $0.isEnabled ?? false, utilization: $0.utilization,
                           usedCredits: $0.usedCredits, monthlyLimit: $0.monthlyLimit)
        }
        let spend = raw.spend.map {
            SpendInfo(used: $0.used?.money, limit: $0.limit?.money, percent: $0.percent,
                      severity: $0.severity, enabled: $0.enabled ?? false)
        }

        func snapshot(shape: ClaudeUsageShape, session: UsageWindow?, weekly: UsageWindow?,
                      scoped: [ScopedUsageWindow], other: [ScopedUsageWindow]) -> ClaudeUsageSnapshot {
            ClaudeUsageSnapshot(shape: shape, session: session, weekly: weekly, scoped: scoped,
                                otherLimits: other, extraUsage: extra, spend: spend,
                                subscriptionType: raw.subscriptionType, rateLimitTier: raw.rateLimitTier,
                                fetchedAt: fetchedAt)
        }

        // Prefer limits[] when present and non-empty.
        if let limits = raw.limits, !limits.isEmpty {
            var session: UsageWindow?
            var weekly: UsageWindow?
            var scoped: [ScopedUsageWindow] = []
            var other: [ScopedUsageWindow] = []

            for limit in limits {
                // A recognised window without a usable number is dropped, never rendered as 0%.
                guard let percent = limit.percent, percent.isFinite, percent >= 0 else { continue }
                let window = UsageWindow(percent: percent, resetsAt: ISO8601.parse(limit.resetsAt))
                let kind = limit.kind ?? ""
                switch kind {
                case "session":
                    if session == nil { session = window }
                case "weekly_all":
                    if weekly == nil { weekly = window }
                case "weekly_scoped":
                    scoped.append(ScopedUsageWindow(label: limit.scopeLabel ?? kind, kind: kind,
                                                    window: window, isActive: limit.isActive))
                default:
                    // Group-based fallback for unknown kinds that still look like the two main windows.
                    if limit.scope == nil, session == nil, limit.group == "session" {
                        session = window
                    } else if limit.scope == nil, weekly == nil, limit.group == "weekly" {
                        weekly = window
                    } else {
                        other.append(ScopedUsageWindow(label: limit.scopeLabel ?? kind, kind: kind,
                                                       window: window, isActive: limit.isActive))
                    }
                }
            }

            if session != nil || weekly != nil || !scoped.isEmpty {
                return snapshot(shape: .limits, session: session, weekly: weekly, scoped: scoped, other: other)
            }
            // limits[] was present but carried nothing we can use; try the flat fields below.
        }

        // Legacy flat shape.
        let session = raw.fiveHour?.window
        let weekly = raw.sevenDay?.window
        if session != nil || weekly != nil {
            var scoped: [ScopedUsageWindow] = []
            if let opus = raw.sevenDayOpus?.window {
                scoped.append(ScopedUsageWindow(label: "Opus", kind: "seven_day_opus", window: opus, isActive: nil))
            }
            if let sonnet = raw.sevenDaySonnet?.window {
                scoped.append(ScopedUsageWindow(label: "Sonnet", kind: "seven_day_sonnet", window: sonnet, isActive: nil))
            }
            return snapshot(shape: .flat, session: session, weekly: weekly, scoped: scoped, other: [])
        }

        let keys = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.keys.map { $0 } ?? []
        throw ClaudeUsageParseError.unrecognizedShape(topLevelKeys: keys)
    }
}

// MARK: - ISO 8601 with variable fractional seconds

/// `resets_at` arrives as `2026-09-11T12:20:00.408258+00:00` (6 fractional digits) in the flat fields and
/// as `2026-07-08T09:00:00Z` (none) in `limits[]`. ISO8601DateFormatter only copes with exactly three
/// fractional digits, so normalise before parsing.
public enum ISO8601 {
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func parse(_ string: String?) -> Date? {
        guard let s = string, !s.isEmpty else { return nil }
        if let d = plain.date(from: s) { return d }
        if let d = fractional.date(from: s) { return d }
        // Normalise fractional part to exactly 3 digits.
        guard let dot = s.firstIndex(of: ".") else { return nil }
        var end = s.index(after: dot)
        while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
        var digits = String(s[s.index(after: dot)..<end])
        if digits.count > 3 { digits = String(digits.prefix(3)) }
        while digits.count < 3 { digits += "0" }
        let normalised = String(s[..<dot]) + "." + digits + String(s[end...])
        return fractional.date(from: normalised)
    }
}

// MARK: - Raw wire types (private; both shapes, everything optional)

private struct RawUsageResponse: Decodable {
    let limits: [RawLimit]?
    let fiveHour: RawWindow?
    let sevenDay: RawWindow?
    let sevenDayOpus: RawWindow?
    let sevenDaySonnet: RawWindow?
    let extraUsage: RawExtraUsage?
    let spend: RawSpend?
    let subscriptionType: String?
    let rateLimitTier: String?

    enum CodingKeys: String, CodingKey {
        case limits
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case sevenDayOpus = "seven_day_opus"
        case sevenDaySonnet = "seven_day_sonnet"
        case extraUsage = "extra_usage"
        case spend
        case subscriptionType
        case rateLimitTier = "rate_limit_tier"
    }
}

private struct RawWindow: Decodable {
    let utilization: Double?
    let resetsAt: String?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }

    /// Nil when the object is present but carries no usable number (never a fake 0%).
    var window: UsageWindow? {
        guard let utilization, utilization.isFinite, utilization >= 0 else { return nil }
        return UsageWindow(percent: utilization, resetsAt: ISO8601.parse(resetsAt))
    }
}

private struct RawLimit: Decodable {
    let kind: String?
    let group: String?
    let percent: Double?
    let resetsAt: String?
    let isActive: Bool?
    let scope: RawScope?

    enum CodingKeys: String, CodingKey {
        case kind, group, percent, scope
        case resetsAt = "resets_at"
        case isActive = "is_active"
    }

    var scopeLabel: String? {
        scope?.model?.displayName ?? scope?.model?.id ?? scope?.surface
    }
}

private struct RawScope: Decodable {
    let model: RawModel?
    /// `surface` has only ever been observed as null; accept a string or an object with a display name.
    let surface: String?

    enum CodingKeys: String, CodingKey { case model, surface }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decodeIfPresent(RawModel.self, forKey: .model)
        if let s = try? c.decodeIfPresent(String.self, forKey: .surface) {
            surface = s
        } else if let m = try? c.decodeIfPresent(RawModel.self, forKey: .surface) {
            surface = m.displayName ?? m.id
        } else {
            surface = nil
        }
    }
}

private struct RawModel: Decodable {
    let id: String?
    let displayName: String?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
    }
}

private struct RawExtraUsage: Decodable {
    let isEnabled: Bool?
    let monthlyLimit: Double?
    let usedCredits: Double?
    let utilization: Double?

    enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case monthlyLimit = "monthly_limit"
        case usedCredits = "used_credits"
        case utilization
    }
}

private struct RawSpend: Decodable {
    let used: RawMoney?
    let limit: RawMoney?
    let percent: Double?
    let severity: String?
    let enabled: Bool?
}

private struct RawMoney: Decodable {
    let amountMinor: Int?
    let currency: String?
    let exponent: Int?

    enum CodingKeys: String, CodingKey {
        case amountMinor = "amount_minor"
        case currency, exponent
    }

    var money: Money? {
        guard let amount = amountMinor else { return nil }
        return Money(amountMinor: amount, currency: currency ?? "USD", exponent: exponent ?? 2)
    }
}
