import Foundation
import SpendBarCore

/// Headless tool: inspect the account config, credentials, live usage, a poll cycle and stored history from the terminal.
@main
struct CLI {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        let command = args.isEmpty ? "help" : args.removeFirst()
        let reveal = args.contains("--reveal")
        let raw = args.contains("--raw")
        let viaSecItem = args.contains("--via") && args.contains("secitem")

        let reader: KeychainReader = viaSecItem ? SecItemKeychainReader() : SecurityToolKeychainReader()
        let store = ClaudeCredentialStore(reader: reader)

        switch command {
        case "config":
            do {
                let config = try AccountsStore.load()
                print("config: \(AccountsStore.fileURL.path)")
                printAccounts(config.accounts)
                if config.accounts.isEmpty { print("  (no accounts: nothing found to seed; edit the file to add some)") }
                print("claude: \(ExecutableLocator.locate(name: "claude", override: config.claudePath, preferred: [NSHomeDirectory() + "/.local/bin", NSHomeDirectory() + "/.claude/local"]) ?? "not found")\(config.claudePath.map { "  (claudePath: \($0))" } ?? "")")
                print("codex:  \(CodexAppServerClient.locateExecutable(override: config.codexPath) ?? "not found")\(config.codexPath.map { "  (codexPath: \($0))" } ?? "")")
            } catch {
                fail("could not load accounts config: \(error)")
            }

        case "discover":
            // What a first run would seed. Reads nothing secret and writes nothing.
            let found = AccountDiscovery.discover()
            print("first run would seed \(found.accounts.count) account(s):")
            printAccounts(found.accounts)


        case "creds":
            let accounts = loadClaudeAccounts()
            var failures = 0
            for account in accounts {
                print("=== \(account.alias)  (\(account.configDir))")
                do {
                    let lookup = try store.lookup(configDir: account.configDir)
                    printCredential(lookup, reveal: reveal)
                } catch {
                    failures += 1
                    print("  ERROR: \(error)")
                }
            }
            if failures > 0 { exit(2) }

        case "usage":
            let accounts = loadClaudeAccounts()
            let version = ClaudeCodeVersion.detect(override: (try? AccountsStore.load())?.claudePath)
            let client = ClaudeUsageClient(claudeCodeVersion: version)
            print("user-agent: \(client.userAgent)   beta: \(ClaudeUsageClient.betaHeader)")
            var failures = 0
            for account in accounts {
                print("=== \(account.alias)  (\(account.configDir))")
                let lookup: ClaudeCredentialLookup
                do {
                    lookup = try store.lookup(configDir: account.configDir)
                } catch {
                    failures += 1
                    print("  ERROR credential: \(error)")
                    continue
                }
                if lookup.credential.isExpired() {
                    print("  note: access token expired at \(iso(lookup.credential.expiresAt)); expecting 401 until the CLI refreshes it")
                }
                do {
                    if raw {
                        let (data, http) = try await client.fetchRaw(accessToken: lookup.credential.accessToken)
                        print("  HTTP \(http.statusCode)")
                        print(String(decoding: data, as: UTF8.self))
                    } else {
                        let snapshot = try await client.fetch(accessToken: lookup.credential.accessToken)
                        printSnapshot(snapshot)
                    }
                } catch {
                    failures += 1
                    print("  ERROR usage: \(error)")
                }
            }
            if failures > 0 { exit(2) }

        case "codex":
            let accounts = loadAccounts(.codex)
            guard let executable = CodexAppServerClient.locateExecutable(override: (try? AccountsStore.load())?.codexPath) else {
                fail("codex executable not found; set codexPath in \(AccountsStore.fileURL.path)")
            }
            print("codex: \(executable)")
            var failures = 0
            for account in accounts {
                let home = store.expandConfigDir(account.configDir)
                print("=== \(account.alias)  (\(account.configDir))")
                let client = CodexAppServerClient(executable: executable, codexHome: home)
                do {
                    let result = try await client.fetch()
                    if raw {
                        print(String(decoding: result.rawRateLimits, as: UTF8.self))
                    } else {
                        printCodexSnapshot(result)
                    }
                } catch {
                    failures += 1
                    print("  ERROR codex: \(error)")
                }
            }
            if failures > 0 { exit(2) }

        case "poll":
            // One full cycle over every account through the real poller, writing history.
            let config: AccountsConfig
            do { config = try AccountsStore.load() } catch { fail("could not load accounts config: \(error)") }
            let history = HistoryStore()
            let poller = Poller(accounts: config.accounts, fetcher: LiveUsageFetcher(config: config, credentialStore: store), history: history)
            await poller.refreshAll()
            await poller.refreshActivity()
            print("history dir: \(history.directory.path)")
            for state in poller.orderedStates { printState(state) }
            let tightest = poller.tightestPercent
            print("tightest across accounts: \(tightest.map(pct) ?? "-")")

        case "history":
            let filter = args.first { !$0.hasPrefix("--") }
            let config: AccountsConfig
            do { config = try AccountsStore.load() } catch { fail("could not load accounts config: \(error)") }
            let history = HistoryStore()
            for account in config.accounts where filter == nil || account.alias == filter {
                let points = (try? history.load(accountID: account.id)) ?? []
                print("=== \(account.alias)  \(points.count) samples  \(history.fileURL(accountID: account.id).lastPathComponent)")
                for p in points.suffix(raw ? points.count : 5) {
                    print("  \(iso(p.ts))  5h \(p.session.map(pct) ?? "   -  ")  7d \(p.weekly.map(pct) ?? "   -  ")  \(p.scoped.map { "\($0.key) \(pct($0.value))" }.sorted().joined(separator: "  "))")
                }
                if let t = BurnRate.estimate(points: points, now: Date()) { printTrend(t) } else { print("  trend: not enough samples yet (need ≥30 min span)") }
            }

        default:
            print("""
            usage: spendbar-cli <command> [--via secitem] [--reveal] [--raw]
              config   show the accounts config (seeding it from discovery if missing) and the claude/codex paths in use
              discover show what a first run would find on this Mac, without writing anything
              creds    resolve Claude credentials for every Claude account via the 3-step chain
              usage    fetch and parse /api/oauth/usage for every Claude account
              codex    spawn codex app-server per Codex account and read account/rateLimits/read
              poll     one poller cycle over all accounts (writes history)
              history  [alias] show stored samples and the weekly burn-rate projection
            options:
              --via secitem  read Keychain through SecItemCopyMatching instead of /usr/bin/security (slow, prompts once per item)
              --reveal    print full tokens (creds)
              --raw       print the raw JSON body instead of the parsed snapshot (usage)
            """)
        }
    }

    static func loadClaudeAccounts() -> [Account] { loadAccounts(.claude) }

    static func printAccounts(_ accounts: [Account]) {
        for a in accounts {
            print("  \(a.provider.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)) \(a.alias.padding(toLength: 10, withPad: " ", startingAt: 0)) \(a.configDir)")
        }
    }

    static func loadAccounts(_ provider: Provider) -> [Account] {
        do {
            let accounts = try AccountsStore.load().accounts(for: provider)
            if accounts.isEmpty { fail("no \(provider.rawValue) accounts in \(AccountsStore.fileURL.path)") }
            return accounts
        } catch {
            fail("could not load accounts config: \(error)")
        }
    }

    static func printCodexSnapshot(_ r: CodexFetchResult) {
        let s = r.snapshot
        if let a = r.account { print("  account: \(a.type ?? "-")  \(a.email ?? "-")  plan \(a.planType ?? "-")") }
        print("  plan: \(s.planType ?? "-")   limitId: \(s.limitId ?? "-")   ordinaryUsageAllowed: \(s.ordinaryUsageAllowed.map(String.init) ?? "-")")
        if let w = s.session { print("  5h   \(pct(w.percent))  resets \(w.resetsAt.map(iso) ?? "-")") } else { print("  5h   (no 5h window on this plan)") }
        if let w = s.weekly { print("  7d   \(pct(w.percent))  resets \(w.resetsAt.map(iso) ?? "-")") }
        for o in s.otherWindows { print("  other[\(o.slot), \(o.windowMinutes.map(String.init) ?? "?")m] \(pct(o.window.percent))") }
        if let c = s.credits { print("  credits: has=\(c.hasCredits) unlimited=\(c.unlimited) balance=\(c.balance.map { "\($0)" } ?? "-")") }
        print("  reset credits available: \(s.resetCreditsAvailable.map(String.init) ?? "-")   spendControlReached: \(s.spendControlReached.map(String.init) ?? "-")")
        print("  tightest: \(s.tightestPercent.map(pct) ?? "-")")
    }

    static func printCredential(_ lookup: ClaudeCredentialLookup, reveal: Bool) {
        let c = lookup.credential
        print("  source:           \(lookup.source)")
        print("  accessToken:      \(reveal ? c.accessToken : c.redactedAccessToken)")
        print("  refreshToken:     \(reveal ? (c.refreshToken ?? "-") : (c.refreshToken.map { "\($0.prefix(14))…" } ?? "-"))")
        print("  expiresAt:        \(iso(c.expiresAt))  \(c.isExpired() ? "EXPIRED" : "valid for \(Int(c.expiresAt.timeIntervalSinceNow / 60)) min")")
        print("  scopes:           \(c.scopes.joined(separator: ", "))")
        print("  subscriptionType: \(c.subscriptionType ?? "-")   rateLimitTier: \(c.rateLimitTier ?? "-")")
        for w in lookup.warnings { print("  WARNING: \(w)") }
    }

    static func printSnapshot(_ s: ClaudeUsageSnapshot) {
        print("  shape: \(s.shape.rawValue)   subscription: \(s.subscriptionType ?? "-")")
        if let w = s.session { print("  5h   \(pct(w.percent))  resets \(w.resetsAt.map(iso) ?? "-")") }
        if let w = s.weekly { print("  7d   \(pct(w.percent))  resets \(w.resetsAt.map(iso) ?? "-")") }
        for sc in s.scoped {
            print("  7d \(sc.label.padding(toLength: 8, withPad: " ", startingAt: 0)) \(pct(sc.window.percent))  resets \(sc.window.resetsAt.map(iso) ?? "-")\(sc.isActive == true ? "  (active)" : "")")
        }
        for o in s.otherLimits { print("  other[\(o.kind)] \(o.label) \(pct(o.window.percent))") }
        if let x = s.extraUsage { print("  extra usage: \(x.isEnabled ? "enabled" : "off")  utilization \(x.utilization.map(pct) ?? "-")") }
        if let sp = s.spend, let used = sp.used { print("  spend: \(used.decimalValue) \(used.currency)  (\(sp.enabled ? "enabled" : "off"), \(sp.severity ?? "-"))") }
        print("  tightest: \(s.tightestPercent.map(pct) ?? "-")")
    }

    static func pct(_ v: Double) -> String { String(format: "%5.1f%%", v) }

    static func printState(_ s: AccountState) {
        let a = s.account
        let activity = s.lastActivityAt.map { "last used \(ResetCountdown.compact(until: Date(), now: $0) ?? "now") ago" } ?? "never used"
        print("=== \(a.alias)  [\(a.provider.rawValue)]  \(s.phase)\(s.isShowingStaleData ? " (showing stale data)" : "")  \(s.isActive() ? "ACTIVE" : "idle") (\(activity))")
        if let e = s.lastError { print("  error: \(e)   backoff level \(s.backoffLevel)") }
        for w in s.warnings { print("  warning: \(w)") }
        if let u = s.usage {
            print("  plan \(u.planType ?? "-")")
            if let w = u.session { print("  5h   \(pct(w.percent))   \(ResetCountdown.sentence(until: w.resetsAt) ?? "reset time unknown")") } else { print("  5h     -     (no 5h window on this plan)") }
            if let w = u.weekly { print("  7d   \(pct(w.percent))   \(ResetCountdown.sentence(until: w.resetsAt) ?? "reset time unknown")") }
            for sc in u.scoped { print("  7d \(sc.label.padding(toLength: 6, withPad: " ", startingAt: 0)) \(pct(sc.window.percent))   \(ResetCountdown.sentence(until: sc.window.resetsAt) ?? "")") }
            if let spend = u.spendUsed, spend > 0 { print("  spend \(spend) \(u.spendCurrency ?? "")") }
        }
        if let t = s.trend { printTrend(t) }
        if let next = s.nextPollAt { print("  next poll in \(Int(next.timeIntervalSinceNow))s") }
    }

    static func printTrend(_ t: BurnRateEstimate) {
        let proj = t.projectedAtReset.map(pct) ?? "-"
        print("  trend: \(String(format: "%+.2f", t.percentPerHour)) pts/h over \(String(format: "%.1f", t.spanHours))h → \(proj) at reset\(t.willExhaustBeforeReset ? "  ⚠︎ exhausts before reset" : "")")
    }

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}
