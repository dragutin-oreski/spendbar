import Foundation
import Testing
@testable import SpendBarCore

@Suite struct AccountDiscoveryTests {
    private func makeHome() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spendbar-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    private func touch(_ path: String) throws {
        try mkdir((path as NSString).deletingLastPathComponent)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: path))
    }

    private func env(_ home: String, _ vars: [String: String] = [:], keychain: Set<String> = []) -> AccountDiscovery.Environment {
        AccountDiscovery.Environment(home: home, variables: vars, hasKeychainItem: { keychain.contains($0) })
    }

    private func summary(_ config: AccountsConfig) -> [String] {
        config.accounts.map { "\($0.provider.rawValue) \($0.alias) \($0.configDir)" }
    }

    @Test func emptyHomeFindsNothing() throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(AccountDiscovery.discover(env(home)).accounts.isEmpty)
    }

    @Test func findsDefaultsAndSiblingsWithCredentials() throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(atPath: home) }
        try mkdir(home + "/.claude")
        try touch(home + "/.claude-work/.credentials.json")
        try mkdir(home + "/.claude-old")                     // no credential anywhere: skipped
        try mkdir(home + "/.claude-kc")                      // credential only in the Keychain
        try touch(home + "/.claude.json")                    // a file, not a config folder
        try mkdir(home + "/.codex")
        try touch(home + "/.codex-home/auth.json")
        try touch(home + "/.codex-keyring/config.toml")
        try mkdir(home + "/.codex-empty")                    // nothing in it: skipped
        let kcService = ClaudeCredentialStore.hashedService(forExpandedConfigDir: home + "/.claude-kc")

        let found = AccountDiscovery.discover(env(home, keychain: [kcService]))
        #expect(summary(found) == [
            "claude claude ~/.claude",
            "claude kc ~/.claude-kc",
            "claude work ~/.claude-work",
            "codex codex ~/.codex",
            "codex home ~/.codex-home",
            "codex keyring ~/.codex-keyring",
        ])
    }

    @Test func missingDefaultFoldersAreLeftOut() throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(atPath: home) }
        try touch(home + "/.codex-team/auth.json")
        #expect(summary(AccountDiscovery.discover(env(home))) == ["codex team ~/.codex-team"])
    }

    @Test func environmentFoldersAreAddedOnceAndNamesStayUnique() throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(atPath: home) }
        let elsewhere = try makeHome(); defer { try? FileManager.default.removeItem(atPath: elsewhere) }
        try mkdir(home + "/.claude")
        try touch(home + "/.claude-work/.credentials.json")
        try mkdir(elsewhere + "/.claude-work")
        try mkdir(home + "/.codex")

        // CLAUDE_CONFIG_DIR outside home with the same suffix gets a distinct name; CODEX_HOME equal to
        // ~/.codex (with a trailing slash) is not listed twice; a missing folder is ignored.
        let found = AccountDiscovery.discover(env(home, ["CLAUDE_CONFIG_DIR": elsewhere + "/.claude-work",
                                                         "CODEX_HOME": home + "/.codex/"]))
        #expect(summary(found) == [
            "claude claude ~/.claude",
            "claude work \(elsewhere)/.claude-work",
            "claude work-2 ~/.claude-work",
            "codex codex ~/.codex",
        ])
        #expect(AccountDiscovery.discover(env(home, ["CODEX_HOME": home + "/nope"])).accounts(for: .codex).count == 1)
    }

    @Test func aliasesComeFromTheFolderName() {
        #expect(AccountDiscovery.alias(forDirectory: "/h/.claude", provider: .claude) == "claude")
        #expect(AccountDiscovery.alias(forDirectory: "/h/.claude-work", provider: .claude) == "work")
        #expect(AccountDiscovery.alias(forDirectory: "/h/.codex-home", provider: .codex) == "home")
        #expect(AccountDiscovery.alias(forDirectory: "/x/claude-team", provider: .claude) == "team")
        #expect(AccountDiscovery.alias(forDirectory: "/x/configs/acme", provider: .claude) == "acme")
        #expect(AccountDiscovery.alias(forDirectory: "/x/.claude-", provider: .claude) == "claude-")
    }
}

@Suite struct AccountsStoreTests {
    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("spendbar-store-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("accounts.json")
    }

    private let discovered = AccountsConfig(accounts: [Account(alias: "claude", provider: .claude, configDir: "~/.claude")])

    @Test func missingFileIsSeededFromDiscovery() throws {
        let url = tempFile(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let config = try AccountsStore.load(fileURL: url, discover: { discovered })
        #expect(config == discovered)
        let written = try JSONDecoder().decode(AccountsConfig.self, from: Data(contentsOf: url))
        #expect(written == discovered)
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("claudePath"))
    }

    @Test func existingFileIsNeverRewritten() throws {
        let url = tempFile(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Hand-written, unsorted keys and odd spacing: any rewrite would change these bytes.
        let original = Data(#"{"accounts":[ {"provider":"claude","alias":"mine","configDir":"~/.claude-mine"} ],"version":1}"#.utf8)
        try original.write(to: url)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date

        var discoverCalled = false
        let config = try AccountsStore.load(fileURL: url, discover: { discoverCalled = true; return discovered })
        #expect(!discoverCalled)
        #expect(config.accounts.map(\.alias) == ["mine"])
        #expect(config.claudePath == nil && config.codexPath == nil)
        #expect(try Data(contentsOf: url) == original)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == before)
    }

    @Test func brokenFileThrowsAndStaysAsIs() throws {
        let url = tempFile(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("{ not json".utf8)
        try original.write(to: url)
        #expect(throws: (any Error).self) { try AccountsStore.load(fileURL: url, discover: { discovered }) }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func nothingFoundWritesNothing() throws {
        let url = tempFile(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let config = try AccountsStore.load(fileURL: url, discover: { AccountsConfig(accounts: []) })
        #expect(config.accounts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func toolPathsAreRead() throws {
        let url = tempFile(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"accounts":[],"codexPath":"~/bin/codex","claudePath":"/opt/claude"}"#.utf8).write(to: url)
        let config = try AccountsStore.load(fileURL: url, discover: { discovered })
        #expect(config.codexPath == "~/bin/codex")
        #expect(config.claudePath == "/opt/claude")
    }
}

@Suite struct ExecutableLocatorTests {
    private func makeExecutable(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    @Test func searchOrderIsPreferredThenUsualPlacesThenNvmThenPath() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("spendbar-loc-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/.nvm/versions/node/v9.1.0/bin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/.nvm/versions/node/v20.3.1/bin", withIntermediateDirectories: true)
        let list = ExecutableLocator.candidates(name: "codex", preferred: ["/pref"], home: home,
                                                environment: ["PATH": "/usr/bin:/opt/homebrew/bin"])
        #expect(list.first == "/pref/codex")
        #expect(list[1] == "/opt/homebrew/bin/codex")
        #expect(list.contains(home + "/.local/bin/codex"))
        let v20 = try #require(list.firstIndex(of: home + "/.nvm/versions/node/v20.3.1/bin/codex"))
        let v9 = try #require(list.firstIndex(of: home + "/.nvm/versions/node/v9.1.0/bin/codex"))
        #expect(v20 < v9)
        #expect(list.last == "/usr/bin/codex")
        #expect(list.filter { $0 == "/opt/homebrew/bin/codex" }.count == 1)
    }

    @Test func overrideWinsAndExpandsTilde() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("spendbar-loc-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        try makeExecutable(home + "/tools/codex")
        try makeExecutable(home + "/.local/bin/codex")
        #expect(ExecutableLocator.locate(name: "codex", override: "~/tools/codex", home: home, environment: [:]) == home + "/tools/codex")
        // An override that is not executable falls back to the search.
        let found = ExecutableLocator.locate(name: "codex", override: home + "/missing", home: home, environment: [:])
        #expect(found == home + "/.local/bin/codex" || found?.hasPrefix("/opt/homebrew") == true || found?.hasPrefix("/usr/local") == true)
    }
}
