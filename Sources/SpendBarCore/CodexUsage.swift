import Foundation

// MARK: - Model

public struct CodexCredits: Equatable {
    public let hasCredits: Bool
    public let unlimited: Bool
    /// Arrives as a number, a string ("0"), or null. Normalised to Decimal.
    public let balance: Decimal?

    public init(hasCredits: Bool, unlimited: Bool, balance: Decimal?) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.balance = balance
    }
}

/// A window that is neither the 5h nor the weekly one (none seen live yet; kept so nothing is dropped).
public struct CodexOtherWindow: Equatable {
    public let slot: String
    public let windowMinutes: Int?
    public let window: UsageWindow

    public init(slot: String, windowMinutes: Int?, window: UsageWindow) {
        self.slot = slot
        self.windowMinutes = windowMinutes
        self.window = window
    }
}

public struct CodexUsageSnapshot: Equatable {
    /// 5-hour window (`windowDurationMins` 300).
    public let session: UsageWindow?
    /// Weekly window (`windowDurationMins` 10080). On Plus this is the *primary* slot and there is no 5h window.
    public let weekly: UsageWindow?
    public let otherWindows: [CodexOtherWindow]
    public let planType: String?
    public let limitId: String?
    public let credits: CodexCredits?
    public let ordinaryUsageAllowed: Bool?
    public let spendControlReached: Bool?
    public let rateLimitReachedType: String?
    /// Free "rate limit reset" grants currently available (`rateLimitResetCredits.availableCount`).
    public let resetCreditsAvailable: Int?
    public let fetchedAt: Date

    public init(session: UsageWindow?, weekly: UsageWindow?, otherWindows: [CodexOtherWindow],
                planType: String?, limitId: String?, credits: CodexCredits?, ordinaryUsageAllowed: Bool?,
                spendControlReached: Bool?, rateLimitReachedType: String?, resetCreditsAvailable: Int?,
                fetchedAt: Date) {
        self.session = session
        self.weekly = weekly
        self.otherWindows = otherWindows
        self.planType = planType
        self.limitId = limitId
        self.credits = credits
        self.ordinaryUsageAllowed = ordinaryUsageAllowed
        self.spendControlReached = spendControlReached
        self.rateLimitReachedType = rateLimitReachedType
        self.resetCreditsAvailable = resetCreditsAvailable
        self.fetchedAt = fetchedAt
    }

    public var tightestPercent: Double? {
        ([session, weekly].compactMap { $0?.percent } + otherWindows.map { $0.window.percent }).max()
    }
}

public enum CodexUsageParseError: Error, CustomStringConvertible {
    case invalidJSON(Error)
    /// No `rateLimits` object at all. Loud on purpose: a renamed field must not render as zeros.
    case unrecognizedShape(topLevelKeys: [String])

    public var description: String {
        switch self {
        case .invalidJSON(let e): return "account/rateLimits/read result is not JSON: \(e)"
        case .unrecognizedShape(let keys): return "account/rateLimits/read result has no rateLimits; keys: \(keys.sorted())"
        }
    }
}

// MARK: - Parser

/// Parses the `result` object of `account/rateLimits/read`. Windows are classified by
/// `windowDurationMins`, never by the primary/secondary slot: on a Plus account the primary slot
/// *is* the weekly window and secondary is null.
public enum CodexUsageParser {
    /// Anything at or under this many minutes is the "session" (5h) window.
    static let sessionMaxMinutes = 360
    /// Anything at or over this many minutes is the weekly window.
    static let weeklyMinMinutes = 5 * 24 * 60

    public static func parse(resultData data: Data, fetchedAt: Date = Date()) throws -> CodexUsageSnapshot {
        let raw: RawResult
        do {
            raw = try JSONDecoder().decode(RawResult.self, from: data)
        } catch {
            throw CodexUsageParseError.invalidJSON(error)
        }
        guard let limits = raw.rateLimits else {
            let keys = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.keys.map { $0 } ?? []
            throw CodexUsageParseError.unrecognizedShape(topLevelKeys: keys)
        }

        var session: UsageWindow?
        var weekly: UsageWindow?
        var other: [CodexOtherWindow] = []

        for (slot, rawWindow) in [("primary", limits.primary), ("secondary", limits.secondary)] {
            // A window without a usable number is dropped, never rendered as 0%.
            guard let w = rawWindow, let used = w.usedPercent, used.isFinite, used >= 0 else { continue }
            let window = UsageWindow(percent: used,
                                     resetsAt: w.resetsAt.map { Date(timeIntervalSince1970: $0) })
            switch w.windowDurationMins {
            case .some(let m) where m <= sessionMaxMinutes:
                if session == nil { session = window } else { other.append(CodexOtherWindow(slot: slot, windowMinutes: m, window: window)) }
            case .some(let m) where m >= weeklyMinMinutes:
                if weekly == nil { weekly = window } else { other.append(CodexOtherWindow(slot: slot, windowMinutes: m, window: window)) }
            case .some(let m):
                other.append(CodexOtherWindow(slot: slot, windowMinutes: m, window: window))
            case .none:
                // No duration: fall back to the documented slot meaning.
                if slot == "primary", session == nil { session = window }
                else if slot == "secondary", weekly == nil { weekly = window }
                else { other.append(CodexOtherWindow(slot: slot, windowMinutes: nil, window: window)) }
            }
        }

        if session == nil, weekly == nil, other.isEmpty {
            let keys = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.keys.map { $0 } ?? []
            throw CodexUsageParseError.unrecognizedShape(topLevelKeys: keys + ["rateLimits(no numeric window)"])
        }

        // `credits` / `planType` arrive inside `rateLimits` live; older reports put them top-level. Accept both.
        let rawCredits = limits.credits ?? raw.credits
        let credits = rawCredits.map {
            CodexCredits(hasCredits: $0.hasCredits ?? false, unlimited: $0.unlimited ?? false, balance: $0.balance?.value)
        }

        return CodexUsageSnapshot(
            session: session, weekly: weekly, otherWindows: other,
            planType: limits.planType ?? raw.planType,
            limitId: limits.limitId,
            credits: credits,
            ordinaryUsageAllowed: raw.ordinaryUsageAllowed,
            spendControlReached: limits.spendControlReached,
            rateLimitReachedType: limits.rateLimitReachedType,
            resetCreditsAvailable: raw.rateLimitResetCredits?.availableCount,
            fetchedAt: fetchedAt)
    }
}

// MARK: - Raw wire types (camelCase; the app-server surface, not the snake_case exec/JSONL one)

private struct RawResult: Decodable {
    let rateLimits: RawRateLimits?
    let credits: RawCredits?
    let planType: String?
    let ordinaryUsageAllowed: Bool?
    let rateLimitResetCredits: RawResetCredits?
}

private struct RawRateLimits: Decodable {
    let primary: RawWindow?
    let secondary: RawWindow?
    let credits: RawCredits?
    let planType: String?
    let limitId: String?
    let spendControlReached: Bool?
    let rateLimitReachedType: String?
}

private struct RawWindow: Decodable {
    let usedPercent: Double?
    let windowDurationMins: Int?
    /// Unix seconds.
    let resetsAt: Double?
}

private struct RawCredits: Decodable {
    let hasCredits: Bool?
    let unlimited: Bool?
    let balance: LenientDecimal?
}

private struct RawResetCredits: Decodable {
    let availableCount: Int?
}

/// Decodes a number or a numeric string into a Decimal; anything else becomes nil.
struct LenientDecimal: Decodable {
    let value: Decimal?

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = nil }
        else if let d = try? c.decode(Double.self) { value = Decimal(d) }
        else if let s = try? c.decode(String.self) { value = Decimal(string: s) }
        else { value = nil }
    }
}
