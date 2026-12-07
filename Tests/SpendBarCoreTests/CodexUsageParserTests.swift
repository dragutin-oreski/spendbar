import Foundation
import Testing
@testable import SpendBarCore

private func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
                           "missing fixture \(name)")
    return try Data(contentsOf: url)
}

@Suite struct CodexUsageParserTests {

    @Test func teamAccountHasSessionAndWeekly() throws {
        let s = try CodexUsageParser.parse(resultData: try fixture("codex_ratelimits_team"))
        #expect(s.session?.percent == 20)
        #expect(s.session?.resetsAt == Date(timeIntervalSince1970: 1789132573))
        #expect(s.weekly?.percent == 64)
        #expect(s.weekly?.resetsAt == Date(timeIntervalSince1970: 1789456136))
        #expect(s.otherWindows.isEmpty)
        #expect(s.planType == "team")
        #expect(s.limitId == "codex")
        #expect(s.credits == CodexCredits(hasCredits: false, unlimited: false, balance: nil))
        #expect(s.ordinaryUsageAllowed == true)
        #expect(s.spendControlReached == false)
        #expect(s.rateLimitReachedType == nil)
        #expect(s.resetCreditsAvailable == 3)
        #expect(s.tightestPercent == 64)
    }

    /// Plus: the primary slot is the weekly window and secondary is null. Classification must be by duration.
    @Test func plusAccountPrimaryIsWeeklyAndSecondaryNull() throws {
        let s = try CodexUsageParser.parse(resultData: try fixture("codex_ratelimits_plus"))
        #expect(s.session == nil)
        #expect(s.weekly?.percent == 17)
        #expect(s.weekly?.resetsAt == Date(timeIntervalSince1970: 1789476789))
        #expect(s.planType == "plus")
        // balance arrives as the string "0"
        #expect(s.credits?.balance == 0)
        #expect(s.credits?.hasCredits == false)
        #expect(s.tightestPercent == 17)
    }

    /// The shape documented in earlier reports: credits and planType at top level, numeric balance.
    @Test func briefShapeWithTopLevelCreditsAndPlan() throws {
        let s = try CodexUsageParser.parse(resultData: try fixture("codex_ratelimits_brief"))
        #expect(s.session?.percent == 25)
        #expect(s.session?.resetsAt == Date(timeIntervalSince1970: 1779459394))
        #expect(s.weekly?.percent == 18)
        #expect(s.planType == "prolite")
        #expect(s.credits?.hasCredits == true)
        #expect(s.credits?.balance == Decimal(string: "766.76"))
        #expect(s.resetCreditsAvailable == nil)
    }

    @Test func missingDurationsFallBackToSlotMeaning() throws {
        let s = try CodexUsageParser.parse(resultData: try fixture("codex_ratelimits_nodurations"))
        #expect(s.session?.percent == 3)
        #expect(s.session?.resetsAt == nil)
        #expect(s.weekly?.percent == 4)
        #expect(s.credits == nil)
    }

    @Test func windowWithoutUsedPercentIsDroppedAndEmptyRateLimitsThrows() throws {
        let partial = #"{"rateLimits":{"primary":{"windowDurationMins":300},"secondary":{"usedPercent":4,"windowDurationMins":10080}}}"#
        let s = try CodexUsageParser.parse(resultData: Data(partial.utf8))
        #expect(s.session == nil)
        #expect(s.weekly?.percent == 4)
        #expect(throws: CodexUsageParseError.self) { try CodexUsageParser.parse(resultData: Data(#"{"rateLimits":{}}"#.utf8)) }
        #expect(throws: CodexUsageParseError.self) { try CodexUsageParser.parse(resultData: Data(#"{"rateLimits":{"primary":{"usedPercent":-1,"windowDurationMins":300}}}"#.utf8)) }
    }

    @Test func unrecognizedShapeThrows() throws {
        do {
            _ = try CodexUsageParser.parse(resultData: try fixture("codex_unrecognized"))
            Issue.record("expected unrecognizedShape")
        } catch CodexUsageParseError.unrecognizedShape(let keys) {
            #expect(Set(keys) == ["ordinaryUsageAllowed", "somethingElse"])
        }
    }

    @Test func invalidJSONThrows() {
        do {
            _ = try CodexUsageParser.parse(resultData: Data("nope".utf8))
            Issue.record("expected invalidJSON")
        } catch CodexUsageParseError.invalidJSON {
        } catch {
            Issue.record("unexpected \(error)")
        }
    }
}

@Suite struct JSONRPCFramingTests {
    private func line(_ s: String) -> Data { Data(s.utf8) }

    @Test func responseWithResult() {
        let m = JSONRPCMessage.classify(line(#"{"id":2,"result":{"rateLimits":{"planType":"team"}}}"#))
        guard case .response(let id, let result) = m else { Issue.record("\(m)"); return }
        #expect(id == 2)
        let obj = try? JSONSerialization.jsonObject(with: result) as? [String: Any]
        #expect((obj?["rateLimits"] as? [String: Any])?["planType"] as? String == "team")
    }

    @Test func notificationIsSkippable() {
        let m = JSONRPCMessage.classify(line(#"{"method":"remoteControl/status/changed","params":{"status":"disabled"},"emittedAtMs":1}"#))
        #expect(m == .notification(method: "remoteControl/status/changed"))
    }

    @Test func serverRequestLooksLikeNotification() {
        // Has both id and method: a server→client request. We never answer those; treat as skippable.
        let m = JSONRPCMessage.classify(line(#"{"id":9,"method":"item/tool/call","params":{}}"#))
        #expect(m == .notification(method: "item/tool/call"))
    }

    @Test func errorResponse() {
        let m = JSONRPCMessage.classify(line(#"{"id":2,"error":{"code":-32601,"message":"Method not found"}}"#))
        #expect(m == .error(id: 2, code: -32601, message: "Method not found"))
    }

    @Test func garbageIsUnparseable() {
        guard case .unparseable = JSONRPCMessage.classify(line("not json")) else { Issue.record("expected unparseable"); return }
        guard case .unparseable = JSONRPCMessage.classify(line(#"{"jsonrpc":"2.0"}"#)) else { Issue.record("expected unparseable"); return }
    }
}
