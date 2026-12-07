import Foundation
import Testing
@testable import SpendBarCore

// Swift Testing rather than XCTest: XCTest is not shipped with the Command Line Tools, and this
// package must build without Xcode.

private func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
                           "missing fixture \(name)")
    return try Data(contentsOf: url)
}

private func epoch(_ iso: String) -> Date {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: iso)!
}

private func close(_ a: TimeInterval?, _ b: TimeInterval, _ accuracy: TimeInterval = 0.002) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= accuracy
}

@Suite struct ClaudeUsageParserTests {

    // MARK: limits[] shape (live capture)

    @Test func liveLimitsShapePreferredOverFlatFields() throws {
        let s = try ClaudeUsageParser.parse(try fixture("usage_limits_live"))
        #expect(s.shape == .limits)
        #expect(s.session?.percent == 38)
        #expect(s.weekly?.percent == 31)
        #expect(s.scoped.map(\.label) == ["Fable"])
        #expect(s.scoped.first?.window.percent == 52)
        #expect(s.scoped.first?.isActive == true)
        #expect(s.otherLimits.isEmpty)
        #expect(s.tightestPercent == 52)
    }

    @Test func liveMicrosecondTimestampsParse() throws {
        let s = try ClaudeUsageParser.parse(try fixture("usage_limits_live"))
        // "2026-09-11T12:20:00.408258+00:00"
        #expect(close(s.session?.resetsAt?.timeIntervalSince1970, epoch("2026-09-11T12:20:00Z").timeIntervalSince1970 + 0.408))
        // "2026-09-16T11:00:00.408280+00:00"
        #expect(close(s.weekly?.resetsAt?.timeIntervalSince1970, epoch("2026-09-16T11:00:00Z").timeIntervalSince1970 + 0.408))
    }

    @Test func liveSpendAndExtraUsageBlocks() throws {
        let s = try ClaudeUsageParser.parse(try fixture("usage_limits_live"))
        let spend = try #require(s.spend)
        #expect(spend.used == Money(amountMinor: 0, currency: "USD", exponent: 2))
        #expect(spend.used?.decimalValue == 0)
        #expect(spend.limit == nil)
        #expect(!spend.enabled)
        #expect(spend.severity == "normal")
        let extra = try #require(s.extraUsage)
        #expect(!extra.isEnabled)
        #expect(extra.utilization == nil)
    }

    @Test func briefLimitsShapeWithZuluTimestampsAndUnknownKind() throws {
        let s = try ClaudeUsageParser.parse(try fixture("usage_limits_brief"))
        #expect(s.shape == .limits)
        #expect(s.session?.percent == 5)
        #expect(s.weekly?.percent == 6)
        #expect(s.scoped.count == 1)
        #expect(s.scoped.first?.label == "Fable")
        #expect(s.scoped.first?.kind == "weekly_scoped")
        #expect(s.scoped.first?.window.percent == 7)
        #expect(s.scoped.first?.window.resetsAt == epoch("2026-07-08T09:00:00Z"))
        // Unknown kind is kept, not dropped.
        #expect(s.otherLimits.map(\.kind) == ["monthly_mystery"])
        #expect(s.otherLimits.first?.window.percent == 8)
        #expect(s.otherLimits.first?.window.resetsAt == nil)
    }

    // MARK: flat shape

    @Test func flatLegacyShape() throws {
        let s = try ClaudeUsageParser.parse(try fixture("usage_flat_legacy"))
        #expect(s.shape == .flat)
        #expect(s.session?.percent == 33)
        #expect(s.weekly?.percent == 13)
        #expect(close(s.session?.resetsAt?.timeIntervalSince1970, epoch("2026-04-11T07:00:00Z").timeIntervalSince1970 + 0.528))
        // opus is null and must not appear; sonnet does.
        #expect(s.scoped.map(\.label) == ["Sonnet"])
        #expect(s.scoped.first?.window.percent == 1)
        #expect(s.spend == nil)
        #expect(s.extraUsage?.isEnabled == false)
        #expect(s.tightestPercent == 33)
    }

    @Test func emptyLimitsArrayFallsBackToFlat() throws {
        let s = try ClaudeUsageParser.parse(try fixture("usage_limits_empty"))
        #expect(s.shape == .flat)
        #expect(s.session?.percent == 12)
        #expect(s.weekly?.percent == 34)
        #expect(s.session?.resetsAt != nil)
        #expect(s.weekly?.resetsAt == epoch("2026-07-08T09:00:00Z"))
    }

    // MARK: fail loud

    @Test func missingPercentIsDroppedNotZero() throws {
        let json = #"{"limits":[{"kind":"session","group":"session","resets_at":"2026-07-04T09:00:00Z"},{"kind":"weekly_all","group":"weekly","percent":6}]}"#
        let s = try ClaudeUsageParser.parse(Data(json.utf8))
        #expect(s.session == nil)
        #expect(s.weekly?.percent == 6)
    }

    @Test func limitsWithoutAnyNumbersFallsBackToFlatOrThrows() throws {
        let withFlat = #"{"limits":[{"kind":"session"}],"five_hour":{"utilization":3.0,"resets_at":null}}"#
        #expect(try ClaudeUsageParser.parse(Data(withFlat.utf8)).session?.percent == 3)
        let nothing = #"{"limits":[{"kind":"session"}],"five_hour":{"utilization":null},"seven_day":null}"#
        #expect(throws: ClaudeUsageParseError.self) { try ClaudeUsageParser.parse(Data(nothing.utf8)) }
    }

    @Test func unrecognizedShapeThrows() throws {
        do {
            _ = try ClaudeUsageParser.parse(try fixture("usage_unrecognized"))
            Issue.record("expected unrecognizedShape")
        } catch ClaudeUsageParseError.unrecognizedShape(let keys) {
            #expect(Set(keys) == ["unrelated", "amber_ladder"])
        }
    }

    @Test func invalidJSONThrows() {
        do {
            _ = try ClaudeUsageParser.parse(Data("not json".utf8))
            Issue.record("expected invalidJSON")
        } catch ClaudeUsageParseError.invalidJSON {
            // expected
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    // MARK: ISO 8601 helper

    @Test func iso8601VariableFractionalDigits() {
        let base = epoch("2026-01-02T03:04:05Z").timeIntervalSince1970
        #expect(ISO8601.parse("2026-01-02T03:04:05Z")?.timeIntervalSince1970 == base)
        #expect(ISO8601.parse("2026-01-02T03:04:05+00:00")?.timeIntervalSince1970 == base)
        #expect(close(ISO8601.parse("2026-01-02T03:04:05.5Z")?.timeIntervalSince1970, base + 0.5, 0.001))
        #expect(close(ISO8601.parse("2026-01-02T03:04:05.123Z")?.timeIntervalSince1970, base + 0.123, 0.001))
        #expect(close(ISO8601.parse("2026-01-02T03:04:05.123456+00:00")?.timeIntervalSince1970, base + 0.123, 0.001))
        #expect(close(ISO8601.parse("2026-01-02T04:04:05.123456+01:00")?.timeIntervalSince1970, base + 0.123, 0.001))
        #expect(ISO8601.parse(nil) == nil)
        #expect(ISO8601.parse("") == nil)
        #expect(ISO8601.parse("yesterday") == nil)
    }
}
