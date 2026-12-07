import Foundation
import Testing
@testable import SpendBarCore

@Suite struct ResetCountdownTests {
    let now = Date(timeIntervalSince1970: 1_789_120_000) // 2026-09-11 09:46:40 UTC

    private func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    @Test func compactForms() {
        #expect(ResetCountdown.compact(until: nil, now: now) == nil)
        #expect(ResetCountdown.compact(until: at(-5), now: now) == "now")
        #expect(ResetCountdown.compact(until: at(0), now: now) == "now")
        #expect(ResetCountdown.compact(until: at(20), now: now) == "1m")
        #expect(ResetCountdown.compact(until: at(12 * 60), now: now) == "12m")
        #expect(ResetCountdown.compact(until: at(2 * 3600 + 5 * 60), now: now) == "2h 05m")
        #expect(ResetCountdown.compact(until: at(3 * 86_400 + 4 * 3600 + 59 * 60), now: now) == "3d 4h")
        #expect(ResetCountdown.compact(until: at(86_400), now: now) == "1d 0h")
    }

    @Test func sentenceUsesClockTimeSameDayAndWeekdayOtherwise() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        #expect(ResetCountdown.sentence(until: nil, now: now, calendar: utc) == nil)
        #expect(ResetCountdown.sentence(until: at(-1), now: now, calendar: utc) == "resets now")
        #expect(ResetCountdown.sentence(until: at(2 * 3600 + 5 * 60), now: now, calendar: utc) == "resets in 2h 05m (11:51)")
        #expect(ResetCountdown.sentence(until: at(2 * 86_400 + 3600), now: now, calendar: utc) == "resets in 2d 1h (Sun 10:46)")
    }
}
