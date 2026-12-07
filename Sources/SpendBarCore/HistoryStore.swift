import CryptoKit
import Foundation

/// One sampled poll. Neither API returns history, so this is the only source for trend data.
public struct HistoryPoint: Codable, Equatable {
    public let ts: Date
    public let session: Double?
    public let weekly: Double?
    public let weeklyResetsAt: Date?
    /// Scoped weekly windows by label (e.g. "Fable": 46).
    public let scoped: [String: Double]
    public let spendUsed: Decimal?

    public init(ts: Date, session: Double?, weekly: Double?, weeklyResetsAt: Date?, scoped: [String: Double], spendUsed: Decimal?) {
        self.ts = ts
        self.session = session
        self.weekly = weekly
        self.weeklyResetsAt = weeklyResetsAt
        self.scoped = scoped
        self.spendUsed = spendUsed
    }

    public init(usage: AccountUsage, at ts: Date) {
        self.init(ts: ts, session: usage.session?.percent, weekly: usage.weekly?.percent,
                  weeklyResetsAt: usage.weekly?.resetsAt,
                  scoped: Dictionary(usage.scoped.map { ($0.label, $0.window.percent) }, uniquingKeysWith: { a, _ in a }),
                  spendUsed: usage.spendUsed)
    }
}

/// Append-only JSON Lines, one file per account under `<dir>/history/`. Small, greppable, no dependency.
public final class HistoryStore: @unchecked Sendable {
    public let directory: URL
    /// Samples older than this are dropped on prune (default 30 days).
    public let retention: TimeInterval
    private let queue = DispatchQueue(label: "SpendBar.HistoryStore")
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public static var defaultDirectory: URL { AccountsStore.directoryURL.appendingPathComponent("history", isDirectory: true) }

    public init(directory: URL = HistoryStore.defaultDirectory, retention: TimeInterval = 30 * 24 * 3600) {
        self.directory = directory
        self.retention = retention
    }

    /// Readable name plus a short hash so ids that sanitise to the same text never share a file.
    public func fileURL(accountID: String) -> URL {
        let safe = String(accountID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        let digest = SHA256.hash(data: Data(accountID.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(safe)-\(digest).jsonl")
    }

    /// Files written before the hash suffix existed are folded into the new file once.
    private func migrateLegacyFile(accountID: String) {
        let safe = String(accountID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        let legacy = directory.appendingPathComponent(safe + ".jsonl")
        let current = fileURL(accountID: accountID)
        guard let data = FileManager.default.contents(atPath: legacy.path) else { return }
        if let handle = try? FileHandle(forWritingTo: current) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: current, options: .atomic)
        }
        try? FileManager.default.removeItem(at: legacy)
    }

    public func append(accountID: String, point: HistoryPoint) throws {
        try queue.sync {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            migrateLegacyFile(accountID: accountID)
            var line = try encoder.encode(point)
            line.append(0x0A)
            let url = fileURL(accountID: accountID)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try line.write(to: url, options: .atomic)
            }
        }
    }

    /// All points, oldest first. Malformed lines are skipped rather than failing the whole read.
    public func load(accountID: String, since: Date? = nil) throws -> [HistoryPoint] {
        queue.sync {
            migrateLegacyFile(accountID: accountID)
            let url = fileURL(accountID: accountID)
            guard let data = FileManager.default.contents(atPath: url.path) else { return [] }
            var points: [HistoryPoint] = []
            for line in data.split(separator: 0x0A) where !line.isEmpty {
                if let p = try? decoder.decode(HistoryPoint.self, from: line) {
                    if let since, p.ts < since { continue }
                    points.append(p)
                }
            }
            return points.sorted { $0.ts < $1.ts }
        }
    }

    public func latest(accountID: String) throws -> HistoryPoint? {
        try load(accountID: accountID).last
    }

    /// Rewrites the file keeping only points within `retention`.
    public func prune(accountID: String, now: Date = Date()) throws {
        let keep = try load(accountID: accountID, since: now.addingTimeInterval(-retention))
        try queue.sync {
            var data = Data()
            for p in keep {
                data.append(try encoder.encode(p))
                data.append(0x0A)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL(accountID: accountID), options: .atomic)
        }
    }
}
