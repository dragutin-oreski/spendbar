import CryptoKit
import Foundation

/// The `claudeAiOauth` blob Claude Code stores (Keychain on macOS, `.credentials.json` elsewhere).
public struct ClaudeOAuthCredential: Equatable {
    public let accessToken: String
    public let refreshToken: String?
    /// Access-token expiry. Stored as epoch milliseconds in the blob.
    public let expiresAt: Date
    public let scopes: [String]
    public let subscriptionType: String?
    public let rateLimitTier: String?

    public init(accessToken: String, refreshToken: String?, expiresAt: Date, scopes: [String],
                subscriptionType: String?, rateLimitTier: String?) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scopes = scopes
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
    }

    public func isExpired(at now: Date = Date()) -> Bool { expiresAt <= now }

    /// First 14 chars + length, for logs. Never log the whole token.
    public var redactedAccessToken: String {
        "\(accessToken.prefix(14))…(\(accessToken.count) chars)"
    }
}

public enum ClaudeCredentialSource: Equatable, CustomStringConvertible {
    case keychainHashed(service: String)
    case keychainLegacy(service: String)
    case file(path: String)

    public var description: String {
        switch self {
        case .keychainHashed(let s): return "keychain:\(s)"
        case .keychainLegacy(let s): return "keychain-legacy:\(s)"
        case .file(let p): return "file:\(p)"
        }
    }
}

public struct ClaudeCredentialLookup: Equatable {
    public let configDir: String
    public let credential: ClaudeOAuthCredential
    public let source: ClaudeCredentialSource
    /// Non-fatal observations worth showing in the UI, e.g. "resolved via legacy entry".
    public let warnings: [String]
}

public enum ClaudeCredentialError: Error, CustomStringConvertible {
    case notFound(configDir: String, tried: [String])
    case accessDenied(service: String, status: Int32)
    case keychainFailure(service: String, underlying: Error)
    case malformed(source: ClaudeCredentialSource, underlying: Error)

    public var description: String {
        switch self {
        case .notFound(let dir, let tried):
            return "no Claude credential for \(dir); tried: \(tried.joined(separator: ", "))"
        case .accessDenied(let service, let status):
            return "Keychain access denied for \(service) (status \(status)); not falling back"
        case .keychainFailure(let service, let underlying):
            return "Keychain error for \(service): \(underlying)"
        case .malformed(let source, let underlying):
            return "credential at \(source) is not the expected JSON: \(underlying)"
        }
    }
}

/// Resolves a Claude Code credential for a config directory using the 3-step chain:
///   1. Keychain `Claude Code-credentials-<sha256(dir)[0..<8]>`   (CLAUDE_CONFIG_DIR set)
///   2. Keychain `Claude Code-credentials`                          (default dir / legacy)
///   3. `<dir>/.credentials.json`                                   (non-macOS layout / stragglers)
///
/// Read-only by design. Tokens are never refreshed here: refresh tokens rotate and refreshing
/// out-of-band would log the CLI session out.
public struct ClaudeCredentialStore: Sendable {
    public static let legacyService = "Claude Code-credentials"

    public let reader: KeychainReader
    public let account: String
    public let homeDirectory: String

    /// Default reader is the `security` tool: it is already on the ACL of every item Claude Code writes
    /// (no prompts) and measured ~0.1s per read, versus ~4s per read through SecItemCopyMatching from a
    /// self-signed binary on macOS 26.
    public init(reader: KeychainReader = SecurityToolKeychainReader(),
                account: String = NSUserName(),
                homeDirectory: String = NSHomeDirectory()) {
        self.reader = reader
        self.account = account
        self.homeDirectory = homeDirectory
    }

    /// The directory Claude Code uses when CLAUDE_CONFIG_DIR is unset.
    public var defaultConfigDir: String { homeDirectory + "/.claude" }

    /// Tilde-expanded, absolute (relative paths resolve against home), `.`/`..`/`//` collapsed,
    /// symlinks left alone, no trailing slash. This exact string is what gets hashed.
    public func expandConfigDir(_ raw: String) -> String {
        var path = raw
        if path == "~" {
            path = homeDirectory
        } else if path.hasPrefix("~/") {
            path = homeDirectory + String(path.dropFirst(1))
        } else if !path.hasPrefix("/") {
            path = homeDirectory + "/" + path
        }
        path = URL(fileURLWithPath: path).standardizedFileURL.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    public static func hashedService(forExpandedConfigDir dir: String) -> String {
        let digest = SHA256.hash(data: Data(dir.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return legacyService + "-" + String(hex.prefix(8))
    }

    public func lookup(configDir raw: String) throws -> ClaudeCredentialLookup {
        let dir = expandConfigDir(raw)
        let hashed = Self.hashedService(forExpandedConfigDir: dir)
        var tried: [String] = []
        var warnings: [String] = []

        // 1. hashed service name
        tried.append("keychain \(hashed)")
        if let data = try read(service: hashed) {
            return try decode(data, dir: dir, source: .keychainHashed(service: hashed), warnings: warnings)
        }

        // 2. legacy unhashed service name
        tried.append("keychain \(Self.legacyService)")
        if let data = try read(service: Self.legacyService) {
            if dir != defaultConfigDir {
                warnings.append("resolved via the unhashed Keychain entry, which belongs to the default config dir (\(defaultConfigDir)); this may be a different account than \(dir)")
            }
            return try decode(data, dir: dir, source: .keychainLegacy(service: Self.legacyService), warnings: warnings)
        }

        // 3. plain file
        let filePath = dir + "/.credentials.json"
        tried.append("file \(filePath)")
        if let data = FileManager.default.contents(atPath: filePath) {
            return try decode(data, dir: dir, source: .file(path: filePath), warnings: warnings)
        }

        throw ClaudeCredentialError.notFound(configDir: dir, tried: tried)
    }

    // MARK: - internals

    private func read(service: String) throws -> Data? {
        do {
            return try reader.readGenericPassword(service: service, account: account)
        } catch KeychainError.itemNotFound {
            return nil
        } catch KeychainError.accessDenied(let status) {
            throw ClaudeCredentialError.accessDenied(service: service, status: status)
        } catch {
            throw ClaudeCredentialError.keychainFailure(service: service, underlying: error)
        }
    }

    private func decode(_ data: Data, dir: String, source: ClaudeCredentialSource,
                        warnings: [String]) throws -> ClaudeCredentialLookup {
        do {
            let blob = try JSONDecoder().decode(RawCredentialBlob.self, from: data)
            let o = blob.claudeAiOauth
            guard let expiresMs = o.expiresAt, expiresMs > 0, !o.accessToken.isEmpty else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "claudeAiOauth needs accessToken and expiresAt"))
            }
            let credential = ClaudeOAuthCredential(
                accessToken: o.accessToken,
                refreshToken: o.refreshToken,
                expiresAt: Date(timeIntervalSince1970: expiresMs / 1000),
                scopes: o.scopes ?? [],
                subscriptionType: o.subscriptionType,
                rateLimitTier: o.rateLimitTier)
            return ClaudeCredentialLookup(configDir: dir, credential: credential, source: source, warnings: warnings)
        } catch {
            throw ClaudeCredentialError.malformed(source: source, underlying: error)
        }
    }
}

private struct RawCredentialBlob: Decodable {
    let claudeAiOauth: RawOAuth
}

private struct RawOAuth: Decodable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Double?
    let scopes: [String]?
    let subscriptionType: String?
    let rateLimitTier: String?
}
