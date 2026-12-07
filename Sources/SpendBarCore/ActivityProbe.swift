import Foundation

/// When was an account last *used*, judged from files the CLI writes on every turn. Local, instant,
/// and independent of the usage API (which only moves every few minutes).
///
/// Claude Code: `history.jsonl` (every prompt) and `projects/**/*.jsonl` transcripts (every turn).
/// Codex: `history.jsonl` and `sessions/YYYY/MM/DD/*.jsonl` (today and yesterday only).
public enum ActivityProbe {
    /// An account is "active" if it was used within this window.
    public static let activeWindow: TimeInterval = 15 * 60
    /// Upper bound on transcript files stat'ed per probe, so a huge history cannot make polls slow.
    static let fileCap = 4000

    public static func lastActivity(provider: Provider, configDir: String, now: Date = Date(),
                                    fileManager: FileManager = .default) -> Date? {
        var newest: Date?
        func consider(_ date: Date?) {
            guard let date, date <= now.addingTimeInterval(60) else { return } // ignore clock-skewed future stamps
            if newest.map({ date > $0 }) ?? true { newest = date }
        }
        consider(modificationDate(configDir + "/history.jsonl", fileManager))

        switch provider {
        case .claude:
            consider(newestFile(under: configDir + "/projects", suffix: ".jsonl", maxDepth: 3, fileManager: fileManager))
        case .codex:
            let calendar = Calendar(identifier: .gregorian)
            for daysAgo in 0...1 {
                guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: now) else { continue }
                let c = calendar.dateComponents([.year, .month, .day], from: day)
                let dir = String(format: "%@/sessions/%04d/%02d/%02d", configDir, c.year ?? 0, c.month ?? 0, c.day ?? 0)
                consider(newestFile(under: dir, suffix: ".jsonl", maxDepth: 1, fileManager: fileManager))
            }
        }
        return newest
    }

    public static func isActive(lastActivity: Date?, now: Date = Date(), window: TimeInterval = activeWindow) -> Bool {
        guard let lastActivity else { return false }
        return now.timeIntervalSince(lastActivity) <= window
    }

    static func modificationDate(_ path: String, _ fileManager: FileManager) -> Date? {
        (try? fileManager.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Newest modification date among files with `suffix` under `root`, at most `maxDepth` levels down.
    static func newestFile(under root: String, suffix: String, maxDepth: Int, fileManager: FileManager) -> Date? {
        guard let enumerator = fileManager.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var newest: Date?
        var count = 0
        for case let url as URL in enumerator {
            // `level` is relative to the enumeration root, unaffected by /var -> /private/var resolution.
            if enumerator.level > maxDepth { enumerator.skipDescendants(); continue }
            guard url.path.hasSuffix(suffix) else { continue }
            count += 1
            if count > fileCap { break }
            if let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               newest.map({ date > $0 }) ?? true {
                newest = date
            }
        }
        return newest
    }
}
