import Foundation
import Testing
@testable import SpendBarCore

/// In-memory Keychain: service -> blob. Records every lookup so tests can assert on the chain order.
private final class FakeKeychain: KeychainReader, @unchecked Sendable {
    var items: [String: Data] = [:]
    var denied: Set<String> = []
    var lookups: [String] = []
    let expectedAccount: String

    init(expectedAccount: String) { self.expectedAccount = expectedAccount }

    func readGenericPassword(service: String, account: String) throws -> Data {
        #expect(account == expectedAccount)
        lookups.append(service)
        if denied.contains(service) { throw KeychainError.accessDenied(status: -128) }
        guard let data = items[service] else { throw KeychainError.itemNotFound }
        return data
    }
}

private func blob(token: String, expiresAtMs: Int64 = 1789135168020, subscription: String? = "max") -> Data {
    var oauth: [String: Any] = [
        "accessToken": token,
        "refreshToken": "sk-ant-ort01-refresh",
        "expiresAt": expiresAtMs,
        "scopes": ["user:inference", "user:profile"],
    ]
    if let subscription { oauth["subscriptionType"] = subscription }
    return try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth, "mcpOAuth": [:]])
}

/// One instance per test (Swift Testing semantics), so the temp dir is private to each test.
@Suite final class ClaudeCredentialStoreTests {
    private let home = "/Users/alice"
    private let keychain: FakeKeychain
    private let store: ClaudeCredentialStore
    private let tempDir: URL

    init() throws {
        keychain = FakeKeychain(expectedAccount: "alice")
        store = ClaudeCredentialStore(reader: keychain, account: "alice", homeDirectory: home)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("spendbar-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: service naming

    @Test func hashedServiceNameMatchesClaudeCodeScheme() {
        // sha256("/Users/alice/.claude-client")[0..<8] computed independently with `shasum -a 256`.
        #expect(ClaudeCredentialStore.hashedService(forExpandedConfigDir: "/Users/alice/.claude-client")
                == "Claude Code-credentials-a90ccfe6")
    }

    @Test func configDirExpansion() {
        #expect(store.expandConfigDir("~/.claude-client") == "/Users/alice/.claude-client")
        #expect(store.expandConfigDir("~/.claude-client/") == "/Users/alice/.claude-client")
        #expect(store.expandConfigDir("/opt/cfg//") == "/opt/cfg")
        #expect(store.expandConfigDir("~") == "/Users/alice")
        #expect(store.defaultConfigDir == "/Users/alice/.claude")
        #expect(store.expandConfigDir(".claude-client") == "/Users/alice/.claude-client")
        #expect(store.expandConfigDir("~/x/../.claude-client/./") == "/Users/alice/.claude-client")
        #expect(store.expandConfigDir("/Users//alice/.claude") == "/Users/alice/.claude")
    }

    @Test func trailingSlashDoesNotChangeHash() {
        let a = ClaudeCredentialStore.hashedService(forExpandedConfigDir: store.expandConfigDir("~/.claude-client"))
        let b = ClaudeCredentialStore.hashedService(forExpandedConfigDir: store.expandConfigDir("~/.claude-client/"))
        #expect(a == b)
    }

    // MARK: chain

    @Test func step1HashedEntryWins() throws {
        let hashed = ClaudeCredentialStore.hashedService(forExpandedConfigDir: "/Users/alice/.claude-client")
        keychain.items[hashed] = blob(token: "sk-ant-oat01-hashed")
        keychain.items[ClaudeCredentialStore.legacyService] = blob(token: "sk-ant-oat01-legacy")

        let lookup = try store.lookup(configDir: "~/.claude-client")
        #expect(lookup.credential.accessToken == "sk-ant-oat01-hashed")
        #expect(lookup.source == .keychainHashed(service: hashed))
        #expect(keychain.lookups == [hashed])
        #expect(lookup.warnings.isEmpty)
    }

    @Test func step2LegacyForDefaultDirHasNoWarning() throws {
        keychain.items[ClaudeCredentialStore.legacyService] = blob(token: "sk-ant-oat01-legacy")
        let lookup = try store.lookup(configDir: "~/.claude")
        #expect(lookup.credential.accessToken == "sk-ant-oat01-legacy")
        #expect(lookup.source == .keychainLegacy(service: "Claude Code-credentials"))
        #expect(lookup.warnings.isEmpty)
        #expect(keychain.lookups.count == 2)
    }

    @Test func step2LegacyForNonDefaultDirWarns() throws {
        keychain.items[ClaudeCredentialStore.legacyService] = blob(token: "sk-ant-oat01-legacy")
        let lookup = try store.lookup(configDir: "~/.claude-other")
        #expect(lookup.source == .keychainLegacy(service: "Claude Code-credentials"))
        #expect(lookup.warnings.count == 1)
        #expect(lookup.warnings.first?.contains("/Users/alice/.claude") == true)
    }

    @Test func step3FileFallback() throws {
        try blob(token: "sk-ant-oat01-file").write(to: tempDir.appendingPathComponent(".credentials.json"))
        let lookup = try store.lookup(configDir: tempDir.path)
        #expect(lookup.credential.accessToken == "sk-ant-oat01-file")
        #expect(lookup.source == .file(path: tempDir.path + "/.credentials.json"))
        #expect(keychain.lookups.count == 2)
    }

    @Test func nothingFoundListsEverythingTried() {
        do {
            _ = try store.lookup(configDir: tempDir.path)
            Issue.record("expected notFound")
        } catch ClaudeCredentialError.notFound(let dir, let tried) {
            #expect(dir == tempDir.path)
            #expect(tried.count == 3)
            #expect(tried[0].hasPrefix("keychain Claude Code-credentials-"))
            #expect(tried[1] == "keychain Claude Code-credentials")
            #expect(tried[2].hasSuffix("/.credentials.json"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func accessDeniedStopsTheChain() {
        let hashed = ClaudeCredentialStore.hashedService(forExpandedConfigDir: "/Users/alice/.claude-client")
        keychain.denied.insert(hashed)
        keychain.items[ClaudeCredentialStore.legacyService] = blob(token: "sk-ant-oat01-legacy")
        do {
            _ = try store.lookup(configDir: "~/.claude-client")
            Issue.record("expected accessDenied")
        } catch ClaudeCredentialError.accessDenied(let service, _) {
            #expect(service == hashed)
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(keychain.lookups == [hashed], "must not fall through to another account's entry")
    }

    // MARK: blob decoding

    @Test func blobFieldsAndMillisecondExpiry() throws {
        keychain.items[ClaudeCredentialStore.legacyService] = blob(token: "sk-ant-oat01-x", expiresAtMs: 1789135168020)
        let c = try store.lookup(configDir: "~/.claude").credential
        #expect(abs(c.expiresAt.timeIntervalSince1970 - 1789135168.020) < 0.001)
        #expect(c.scopes == ["user:inference", "user:profile"])
        #expect(c.subscriptionType == "max")
        #expect(c.refreshToken == "sk-ant-ort01-refresh")
        #expect(c.isExpired(at: Date(timeIntervalSince1970: 1789135169)))
        #expect(!c.isExpired(at: Date(timeIntervalSince1970: 1789135167)))
        #expect(c.redactedAccessToken == "sk-ant-oat01-x…(14 chars)")
    }

    @Test func optionalSubscriptionType() throws {
        keychain.items[ClaudeCredentialStore.legacyService] = blob(token: "sk-ant-oat01-x", subscription: nil)
        #expect(try store.lookup(configDir: "~/.claude").credential.subscriptionType == nil)
    }

    @Test func missingExpiryIsMalformedNotEpochZero() {
        keychain.items[ClaudeCredentialStore.legacyService] = Data(#"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-x"}}"#.utf8)
        do {
            _ = try store.lookup(configDir: "~/.claude")
            Issue.record("expected malformed")
        } catch ClaudeCredentialError.malformed { } catch { Issue.record("unexpected \(error)") }
    }

    @Test func malformedBlobIsReportedWithSource() {
        keychain.items[ClaudeCredentialStore.legacyService] = Data("{\"claudeAiOauth\":{}}".utf8)
        do {
            _ = try store.lookup(configDir: "~/.claude")
            Issue.record("expected malformed")
        } catch ClaudeCredentialError.malformed(let source, _) {
            #expect(source == .keychainLegacy(service: "Claude Code-credentials"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }
}
