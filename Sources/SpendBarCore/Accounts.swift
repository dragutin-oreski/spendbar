import Foundation

public enum Provider: String, Codable, CaseIterable {
    case claude
    case codex
}

public struct Account: Codable, Equatable, Identifiable {
    /// Short display name: "work", "client", "personal".
    public var alias: String
    public var provider: Provider
    /// May contain a leading "~"; expanded at use.
    public var configDir: String

    public var id: String { "\(provider.rawValue):\(alias)" }

    public init(alias: String, provider: Provider, configDir: String) {
        self.alias = alias
        self.provider = provider
        self.configDir = configDir
    }
}

public struct AccountsConfig: Codable, Equatable {
    public var version: Int
    public var accounts: [Account]
    /// Optional full path to `claude`, for installs SpendBar does not find on its own. Only used
    /// for the version in the User-Agent.
    public var claudePath: String?
    /// Optional full path to `codex`, for installs SpendBar does not find on its own.
    public var codexPath: String?

    public init(version: Int = 1, accounts: [Account], claudePath: String? = nil, codexPath: String? = nil) {
        self.version = version
        self.accounts = accounts
        self.claudePath = claudePath
        self.codexPath = codexPath
    }

    public func accounts(for provider: Provider) -> [Account] {
        accounts.filter { $0.provider == provider }
    }
}

/// `~/Library/Application Support/SpendBar/accounts.json` is the single source of truth for which
/// directories are tracked. When it does not exist, the config folders found on this Mac are written
/// there once (see `AccountDiscovery`), so the file is discoverable and editable. An existing file is
/// never written to.
public enum AccountsStore {
    public static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpendBar", isDirectory: true)
    }

    public static var fileURL: URL { directoryURL.appendingPathComponent("accounts.json") }

    public struct DuplicateAccountError: Error, CustomStringConvertible {
        public let id: String
        public var description: String { "accounts.json has two accounts with id \(id); aliases must be unique per provider" }
    }

    public struct UnreadableFileError: Error, CustomStringConvertible {
        public let path: String
        public var description: String { "\(path) exists but cannot be read" }
    }

    /// Reads the config. If the file is missing, runs `discover` and, when that found at least one
    /// account and `seedIfMissing` is set, writes the result. Nothing found: nothing is written, so
    /// discovery runs again next time (after you log in to Claude Code or Codex, say).
    public static func load(fileURL: URL = AccountsStore.fileURL,
                            seedIfMissing: Bool = true,
                            discover: () -> AccountsConfig = { AccountDiscovery.discover() }) throws -> AccountsConfig {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return try read(fileURL)
        }
        let config = discover()
        if seedIfMissing && !config.accounts.isEmpty {
            do {
                try seed(config, to: fileURL)
            } catch where FileManager.default.fileExists(atPath: fileURL.path) {
                // Someone else (the CLI, another launch) wrote it first: theirs wins.
                return try read(fileURL)
            }
        }
        return config
    }

    static func read(_ fileURL: URL) throws -> AccountsConfig {
        guard let data = FileManager.default.contents(atPath: fileURL.path) else {
            throw UnreadableFileError(path: fileURL.path)
        }
        let config = try JSONDecoder().decode(AccountsConfig.self, from: data)
        var seen = Set<String>()
        for account in config.accounts where !seen.insert(account.id).inserted {
            throw DuplicateAccountError(id: account.id)
        }
        return config
    }

    /// Creates the file only if it does not exist; never replaces one.
    static func seed(_ config: AccountsConfig, to fileURL: URL) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(config).write(to: fileURL, options: .withoutOverwriting)
    }
}

/// Finds the Claude Code and Codex config folders on this Mac, for a first-run accounts.json.
///
/// Claude: `~/.claude`, `$CLAUDE_CONFIG_DIR`, and every `~/.claude-*` folder that holds a credential
/// (a `.credentials.json` or a Keychain item under that folder's hashed service name).
/// Codex: `~/.codex`, `$CODEX_HOME`, and every `~/.codex-*` folder with an `auth.json` or `config.toml`.
/// Each account is named after its folder: `~/.claude-work` is "work", `~/.claude` is "claude".
public enum AccountDiscovery {
    public struct Environment {
        public var home: String
        public var variables: [String: String]
        /// Whether the Keychain has an item for this service name. Checks existence only, never reads the secret.
        public var hasKeychainItem: (String) -> Bool

        public init(home: String, variables: [String: String], hasKeychainItem: @escaping (String) -> Bool) {
            self.home = home
            self.variables = variables
            self.hasKeychainItem = hasKeychainItem
        }

        public static var live: Environment {
            Environment(home: NSHomeDirectory(), variables: ProcessInfo.processInfo.environment,
                        hasKeychainItem: { SecurityToolKeychainReader.itemExists(service: $0, account: NSUserName()) })
        }
    }

    public static func discover(_ env: Environment = .live) -> AccountsConfig {
        let paths = ClaudeCredentialStore(homeDirectory: env.home)
        let fm = FileManager.default
        func isDirectory(_ path: String) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        func siblings(_ prefix: String) -> [String] {
            let names = (try? fm.contentsOfDirectory(atPath: env.home)) ?? []
            return names.filter { $0.hasPrefix(prefix) && $0.count > prefix.count }.sorted()
                .map { env.home + "/" + $0 }.filter(isDirectory)
        }

        var accounts: [Account] = []
        var seenDirs = Set<String>()
        func add(_ raw: String, _ provider: Provider) {
            let dir = paths.expandConfigDir(raw)
            guard isDirectory(dir), seenDirs.insert(provider.rawValue + ":" + dir).inserted else { return }
            let taken = Set(accounts.filter { $0.provider == provider }.map(\.alias))
            var name = alias(forDirectory: dir, provider: provider)
            var n = 2
            while taken.contains(name) { name = alias(forDirectory: dir, provider: provider) + "-\(n)"; n += 1 }
            accounts.append(Account(alias: name, provider: provider, configDir: displayPath(dir, home: env.home)))
        }

        add(paths.defaultConfigDir, .claude)
        if let dir = env.variables["CLAUDE_CONFIG_DIR"], !dir.isEmpty { add(dir, .claude) }
        for dir in siblings(".claude-") {
            let hasFile = fm.fileExists(atPath: dir + "/.credentials.json")
            if hasFile || env.hasKeychainItem(ClaudeCredentialStore.hashedService(forExpandedConfigDir: paths.expandConfigDir(dir))) {
                add(dir, .claude)
            }
        }

        add(env.home + "/.codex", .codex)
        if let dir = env.variables["CODEX_HOME"], !dir.isEmpty { add(dir, .codex) }
        for dir in siblings(".codex-") where fm.fileExists(atPath: dir + "/auth.json") || fm.fileExists(atPath: dir + "/config.toml") {
            add(dir, .codex)
        }
        return AccountsConfig(accounts: accounts)
    }

    /// `.claude-work` → "work", `.claude` → "claude", `claude-config` → "config", anything else → its name.
    public static func alias(forDirectory dir: String, provider: Provider) -> String {
        var name = (dir as NSString).lastPathComponent
        while name.hasPrefix(".") { name.removeFirst() }
        let prefix = provider.rawValue + "-"
        if name.hasPrefix(prefix), name.count > prefix.count { name.removeFirst(prefix.count) }
        return name.isEmpty ? provider.rawValue : name
    }

    static func displayPath(_ dir: String, home: String) -> String {
        dir.hasPrefix(home + "/") ? "~" + dir.dropFirst(home.count) : dir
    }
}
