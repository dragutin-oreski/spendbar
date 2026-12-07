import Foundation
import Testing
@testable import SpendBarCore

@Suite struct ActivityProbeTests {
    private func makeDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spendbar-activity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func touch(_ url: URL, at date: Date) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test func claudeUsesHistoryAndTranscripts() throws {
        let dir = try makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        try touch(dir.appendingPathComponent("history.jsonl"), at: now.addingTimeInterval(-3600))
        try touch(dir.appendingPathComponent("projects/p1/session.jsonl"), at: now.addingTimeInterval(-120))
        try touch(dir.appendingPathComponent("projects/p2/old.jsonl"), at: now.addingTimeInterval(-86_400))
        try touch(dir.appendingPathComponent("projects/p2/notes.txt"), at: now.addingTimeInterval(-10)) // wrong suffix
        let last = try #require(ActivityProbe.lastActivity(provider: .claude, configDir: dir.path, now: now))
        #expect(abs(last.timeIntervalSince(now.addingTimeInterval(-120))) < 1)
        #expect(ActivityProbe.isActive(lastActivity: last, now: now))
        #expect(!ActivityProbe.isActive(lastActivity: last, now: now.addingTimeInterval(20 * 60)))
    }

    @Test func codexUsesTodayAndYesterdaySessions() throws {
        let dir = try makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let cal = Calendar(identifier: .gregorian)
        func dayPath(_ d: Date) -> String {
            let c = cal.dateComponents([.year, .month, .day], from: d)
            return String(format: "sessions/%04d/%02d/%02d", c.year!, c.month!, c.day!)
        }
        try touch(dir.appendingPathComponent(dayPath(now) + "/rollout-a.jsonl"), at: now.addingTimeInterval(-300))
        try touch(dir.appendingPathComponent(dayPath(now.addingTimeInterval(-86_400)) + "/rollout-b.jsonl"), at: now.addingTimeInterval(-40_000))
        let last = try #require(ActivityProbe.lastActivity(provider: .codex, configDir: dir.path, now: now))
        #expect(abs(last.timeIntervalSince(now.addingTimeInterval(-300))) < 1)
    }

    @Test func nothingThereMeansNil() throws {
        let dir = try makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(ActivityProbe.lastActivity(provider: .claude, configDir: dir.path) == nil)
        #expect(ActivityProbe.lastActivity(provider: .codex, configDir: dir.path + "/missing") == nil)
        #expect(!ActivityProbe.isActive(lastActivity: nil))
    }

    @Test func futureTimestampsAreIgnored() throws {
        let dir = try makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        try touch(dir.appendingPathComponent("history.jsonl"), at: now.addingTimeInterval(3 * 3600))
        #expect(ActivityProbe.lastActivity(provider: .claude, configDir: dir.path, now: now) == nil)
    }
}
