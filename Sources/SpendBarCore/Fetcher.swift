import Foundation

/// Every way a poll can fail, flattened to something Equatable the UI can render per row.
public enum FetchError: Error, Equatable, CustomStringConvertible {
    /// The config dir does not exist at all.
    case missingConfigDir(String)
    /// No credential could be resolved (all three chain steps failed).
    case noCredential(String)
    /// Keychain refused access; not retried with another entry.
    case keychainDenied(String)
    /// Credential exists but its access token has expired; the CLI in that dir must refresh it.
    case staleCredential(expiresAt: Date)
    /// 401 from the API: token revoked or expired server-side.
    case unauthorized
    /// 403: token lacks scope.
    case forbidden
    case rateLimited(retryAfter: TimeInterval?)
    case http(status: Int)
    case transport(String)
    /// Response did not match any known shape. Loud on purpose.
    case parse(String)
    case codexNotInstalled
    case codex(String)

    public var description: String {
        switch self {
        case .missingConfigDir(let p): return "config dir missing: \(p)"
        case .noCredential(let m): return "no credential: \(m)"
        case .keychainDenied(let m): return "keychain access denied: \(m)"
        case .staleCredential(let at): return "token expired \(at); run the CLI in that dir to refresh"
        case .unauthorized: return "401 unauthorized"
        case .forbidden: return "403 forbidden (scope)"
        case .rateLimited(let r): return "429 rate limited\(r.map { " (retry after \(Int($0))s)" } ?? "")"
        case .http(let s): return "HTTP \(s)"
        case .transport(let m): return "network: \(m)"
        case .parse(let m): return "unrecognised response: \(m)"
        case .codexNotInstalled: return "codex executable not found"
        case .codex(let m): return "codex: \(m)"
        }
    }

    public var isRateLimited: Bool {
        if case .rateLimited = self { return true }
        return false
    }

    /// Errors that describe the account's state rather than a transient failure. Retrying sooner does not help.
    public var isConfigurationProblem: Bool {
        switch self {
        case .missingConfigDir, .noCredential, .keychainDenied, .staleCredential, .unauthorized, .forbidden, .codexNotInstalled:
            return true
        default:
            return false
        }
    }
}

public struct FetchResult: Equatable {
    public let usage: AccountUsage
    public let warnings: [String]

    public init(usage: AccountUsage, warnings: [String]) {
        self.usage = usage
        self.warnings = warnings
    }
}

public protocol UsageFetcher: Sendable {
    func fetch(_ account: Account) async throws -> FetchResult
}

/// Production fetcher: credential chain + usage client for Claude, app-server driver for Codex.
public struct LiveUsageFetcher: UsageFetcher {
    public let credentialStore: ClaudeCredentialStore
    public let claudeClient: ClaudeUsageClient
    public let codexExecutable: String?

    public init(credentialStore: ClaudeCredentialStore = ClaudeCredentialStore(),
                claudeClient: ClaudeUsageClient = ClaudeUsageClient(claudeCodeVersion: ClaudeCodeVersion.detect()),
                codexExecutable: String? = CodexAppServerClient.locateExecutable()) {
        self.credentialStore = credentialStore
        self.claudeClient = claudeClient
        self.codexExecutable = codexExecutable
    }

    /// Honours `claudePath` / `codexPath` from accounts.json.
    public init(config: AccountsConfig, credentialStore: ClaudeCredentialStore = ClaudeCredentialStore()) {
        self.init(credentialStore: credentialStore,
                  claudeClient: ClaudeUsageClient(claudeCodeVersion: ClaudeCodeVersion.detect(override: config.claudePath)),
                  codexExecutable: CodexAppServerClient.locateExecutable(override: config.codexPath))
    }

    public func fetch(_ account: Account) async throws -> FetchResult {
        let dir = credentialStore.expandConfigDir(account.configDir)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            throw FetchError.missingConfigDir(dir)
        }
        switch account.provider {
        case .claude: return try await fetchClaude(configDir: dir)
        case .codex: return try await fetchCodex(codexHome: dir)
        }
    }

    private func fetchClaude(configDir: String) async throws -> FetchResult {
        let lookup: ClaudeCredentialLookup
        do {
            lookup = try credentialStore.lookup(configDir: configDir)
        } catch ClaudeCredentialError.notFound(_, let tried) {
            throw FetchError.noCredential(tried.joined(separator: "; "))
        } catch ClaudeCredentialError.accessDenied(let service, let status) {
            throw FetchError.keychainDenied("\(service) status \(status)")
        } catch {
            throw FetchError.noCredential("\(error)")
        }
        if lookup.credential.isExpired() {
            throw FetchError.staleCredential(expiresAt: lookup.credential.expiresAt)
        }
        do {
            let snapshot = try await claudeClient.fetch(accessToken: lookup.credential.accessToken)
            var usage = snapshot.unified
            if usage.planType == nil, let plan = lookup.credential.subscriptionType {
                usage = AccountUsage(session: usage.session, weekly: usage.weekly, scoped: usage.scoped, planType: plan,
                                     spendUsed: usage.spendUsed, spendCurrency: usage.spendCurrency,
                                     fetchedAt: usage.fetchedAt, detail: usage.detail)
            }
            return FetchResult(usage: usage, warnings: lookup.warnings)
        } catch let failure as ClaudeUsageClient.Failure {
            switch failure {
            case .unauthorized: throw FetchError.unauthorized
            case .forbidden: throw FetchError.forbidden
            case .rateLimited(let retryAfter): throw FetchError.rateLimited(retryAfter: retryAfter)
            case .http(let status, _): throw FetchError.http(status: status)
            case .transport(let e): throw FetchError.transport(e.localizedDescription)
            case .parse(let e): throw FetchError.parse("\(e)")
            }
        }
    }

    private func fetchCodex(codexHome: String) async throws -> FetchResult {
        guard let executable = codexExecutable else { throw FetchError.codexNotInstalled }
        do {
            let result = try await CodexAppServerClient(executable: executable, codexHome: codexHome).fetch(includeAccount: false)
            return FetchResult(usage: result.snapshot.unified, warnings: [])
        } catch let error as CodexAppServerError {
            if case .parse(let e) = error { throw FetchError.parse("\(e)") }
            throw FetchError.codex("\(error)")
        }
    }
}
