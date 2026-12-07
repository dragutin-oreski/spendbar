import Foundation

/// The compact, Codable view of poller state the widget extension renders. The app writes it after
/// every poll; the widget only ever reads it. Kept free of provider-specific types so it stays stable.
public struct WidgetSnapshot: Codable, Equatable {
    public struct Window: Codable, Equatable {
        public let percent: Double
        public let resetsAt: Date?
        public init(percent: Double, resetsAt: Date?) { self.percent = percent; self.resetsAt = resetsAt }
    }

    public struct Scoped: Codable, Equatable {
        public let label: String
        public let window: Window
        public init(label: String, window: Window) { self.label = label; self.window = window }
    }

    public struct Account: Codable, Equatable, Identifiable {
        public let id: String
        public let alias: String
        public let provider: Provider
        public let planType: String?
        public let session: Window?
        public let weekly: Window?
        public let scoped: [Scoped]
        /// Which limit is binding ("5h", "7d", "Fable") and how full it is.
        public let tightestLabel: String?
        public let tightestPercent: Double?
        public let tightestIsScoped: Bool
        public let error: String?
        public let stale: Bool
        public var lastActivityAt: Date?

        public init(id: String, alias: String, provider: Provider, planType: String?, session: Window?, weekly: Window?,
                    scoped: [Scoped], tightestLabel: String?, tightestPercent: Double?, tightestIsScoped: Bool,
                    error: String?, stale: Bool, lastActivityAt: Date? = nil) {
            self.id = id; self.alias = alias; self.provider = provider; self.planType = planType
            self.session = session; self.weekly = weekly; self.scoped = scoped
            self.tightestLabel = tightestLabel; self.tightestPercent = tightestPercent; self.tightestIsScoped = tightestIsScoped
            self.error = error; self.stale = stale; self.lastActivityAt = lastActivityAt
        }

        public func isActive(now: Date) -> Bool { ActivityProbe.isActive(lastActivity: lastActivityAt, now: now) }
    }

    public let updatedAt: Date
    public let accounts: [Account]

    public init(updatedAt: Date, accounts: [Account]) {
        self.updatedAt = updatedAt
        self.accounts = accounts
    }

    /// Highest utilisation across accounts, with the account and limit it belongs to.
    public var tightest: (account: Account, label: String, percent: Double)? {
        accounts.compactMap { a in a.tightestPercent.map { (a, a.tightestLabel ?? "", $0) } }.max { $0.2 < $1.2 }
    }

    public static func make(from states: [AccountState], at now: Date) -> WidgetSnapshot {
        WidgetSnapshot(updatedAt: now, accounts: states.map { state in
            let u = state.usage
            func window(_ w: UsageWindow?) -> Window? { w.map { Window(percent: $0.percent, resetsAt: $0.resetsAt) } }
            var candidates: [(String, Double, Bool)] = []
            if let s = u?.session { candidates.append(("5h", s.percent, false)) }
            if let w = u?.weekly { candidates.append(("7d", w.percent, false)) }
            for sc in u?.scoped ?? [] { candidates.append((sc.label, sc.window.percent, true)) }
            let tightest = candidates.max { $0.1 < $1.1 }
            return Account(
                id: state.account.id, alias: state.account.alias, provider: state.account.provider,
                planType: u?.planType, session: window(u?.session), weekly: window(u?.weekly),
                scoped: (u?.scoped ?? []).map { Scoped(label: $0.label, window: Window(percent: $0.window.percent, resetsAt: $0.window.resetsAt)) },
                tightestLabel: tightest?.0, tightestPercent: tightest?.1, tightestIsScoped: tightest?.2 ?? false,
                error: state.lastError.map { "\($0)" }, stale: state.isShowingStaleData, lastActivityAt: state.lastActivityAt)
        })
    }
}

/// Where the snapshot lives. The widget is sandboxed; rather than an App Group (which needs a
/// team-prefixed identifier under a real signing identity), the app writes straight into the
/// widget's own container, which the sandbox lets the widget read as its Application Support.
public enum WidgetSnapshotStore {
    public static let defaultWidgetBundleID = "com.datasurfers.SpendBar.Widget"
    /// The widget's id is the app's id + ".Widget" (scripts/bundle.sh signs them that way, including
    /// with SPENDBAR_BUNDLE_ID); a bare binary with no bundle id falls back to the default.
    public static var widgetBundleID: String {
        Bundle.main.bundleIdentifier.map { $0 + ".Widget" } ?? defaultWidgetBundleID
    }
    public static let fileName = "snapshot.json"

    /// Path as seen by the (unsandboxed) app.
    public static func appSideURL(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Containers/\(widgetBundleID)/Data/Library/Application Support/SpendBar", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    /// Path as seen from inside the widget's sandbox.
    public static func widgetSideURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpendBar", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    public static func write(_ snapshot: WidgetSnapshot, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snapshot).write(to: url, options: .atomic)
    }

    public static func read(from url: URL) -> WidgetSnapshot? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }
}
