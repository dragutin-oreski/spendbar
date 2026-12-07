# SpendBar

A menu bar app that shows the usage limits of several Claude Code and Codex accounts at once, with
a projection of when each weekly limit runs out.

If you keep more than one Claude Code or Codex login (work and personal, say, each in its own config
folder), each one has its own 5-hour and weekly limits, and the CLIs only show the account you are
in. SpendBar polls all of them and puts them side by side.

- **Menu bar:** one ring and one number, the tightest limit across all accounts, green, amber or red
  at 70% and 90%.
- **Panel:** a header with extra-usage spend and the last refresh, then one card per account, Claude
  above Codex. Each card shows the 5-hour and weekly gauges
  with the time until they reset, per-model weekly limits where the plan has them (such as Fable),
  a 7-day sparkline of the weekly limit, and the burn rate: at the current pace, whether the weekly
  limit runs out before it resets, and when. Accounts used in the last 15 minutes are highlighted.
- **Errors per account:** an expired token, a 429, a missing config folder or a plan with no numeric
  limit shows on that account's card; the others keep working.
- **Widget:** a Notification Center widget with the same numbers.

## Install

You need macOS 14 or later, Xcode 16 (or the Swift 6 command line tools), and at least one of
[Claude Code](https://docs.claude.com/en/docs/claude-code) or the
[Codex CLI](https://github.com/openai/codex), logged in.

```sh
git clone https://github.com/dragutin-oreski/spendbar.git && cd spendbar
scripts/bundle.sh release
open build/SpendBar.app
```

The ring appears in the menu bar. To keep it, run `INSTALL_TO=/Applications scripts/bundle.sh release`
(it copies the app there, re-signs it and registers the widget) and add it to your login items. The
widget is then under **Edit Widgets** in Notification Center.

### Signing

Without any setup `scripts/bundle.sh` signs ad-hoc, which is enough for the app. The widget is
happier with a stable signature, and so is anything that remembers the app across rebuilds:

```sh
scripts/make-signing-identity.sh   # once: a self-signed "SpendBar Dev" identity in your login keychain
```

It may ask for your login password to trust the certificate. From then on `scripts/bundle.sh` signs
with it, or with the identity named in `SPENDBAR_SIGN_IDENTITY`. The bundle id is
`com.datasurfers.SpendBar` (the widget adds `.Widget`); set `SPENDBAR_BUNDLE_ID` to use your own.

## Accounts

On first start SpendBar looks for your config folders and writes what it found to
`~/Library/Application Support/SpendBar/accounts.json`:

- Claude Code: `~/.claude`, `$CLAUDE_CONFIG_DIR`, and every `~/.claude-*` folder that holds a login
  (a `.credentials.json`, or a Keychain item for that folder).
- Codex: `~/.codex`, `$CODEX_HOME`, and every `~/.codex-*` folder with an `auth.json` or `config.toml`.

Each account is named after its folder: `~/.claude-work` becomes "work", `~/.claude` "claude". Run
`spendbar-cli discover` to see what it would find. If it finds nothing it writes nothing, the panel
explains what to do, and it looks again at the next start. Once the file exists SpendBar never writes
to it again; edit it to rename, add or drop accounts (aliases must be unique per provider), then quit
and reopen SpendBar.

```json
{
  "version": 1,
  "accounts": [
    { "alias": "work",     "provider": "claude", "configDir": "~/.claude" },
    { "alias": "home",     "provider": "claude", "configDir": "~/.claude-home" },
    { "alias": "codex",    "provider": "codex",  "configDir": "~/.codex" }
  ]
}
```

- `configDir` is what you set as `CLAUDE_CONFIG_DIR` (Claude Code) or `CODEX_HOME` (Codex) for that
  account; `~/.claude` and `~/.codex` are the defaults.
- `alias` is the name on the card.
- An account whose folder does not exist shows an error on its card; the others keep working.

SpendBar finds `claude` and `codex` in the usual places (Homebrew, `~/.local/bin`, npm, Volta, bun,
pnpm, nvm, then `PATH`); an app started from Finder does not get your shell's `PATH`. If yours is
elsewhere, add its full path as `"claudePath"` or `"codexPath"` at the top level of the file.
`spendbar-cli config` prints which ones it uses.

Claude accounts are polled every 3 minutes and Codex accounts every 5, with backoff on 429s; the
refresh menu in the panel can only make that slower.

## The CLI

`spendbar-cli` does the same work from the terminal, which helps when a card shows an error:

```sh
swift build
.build/debug/spendbar-cli config      # where accounts.json is, what it lists, which claude/codex it uses
.build/debug/spendbar-cli discover    # what a first start would find; writes nothing
.build/debug/spendbar-cli creds       # which credential each Claude account resolves to (tokens redacted)
.build/debug/spendbar-cli usage       # live Claude usage, parsed; --raw prints the JSON
.build/debug/spendbar-cli codex       # live Codex limits, one app-server per account; --raw too
.build/debug/spendbar-cli poll        # one poll cycle over all accounts; appends to history
.build/debug/spendbar-cli history     # stored samples and the weekly projection; add an alias to filter
```

`creds --reveal` prints full tokens and `codex` prints the account's email; keep that output to
yourself.

## Privacy: what it reads, sends and writes

SpendBar has no server of its own, no analytics and no accounts. It is read-only towards your
credentials: it never refreshes or rewrites a token, because refresh tokens rotate and refreshing
out of band would log the CLI out.

**It reads, locally:**

- On first start only, the names of the folders in your home folder, to find `.claude-*` and
  `.codex-*`, and whether the Keychain has a Claude Code item for each (without reading it).

- For each Claude account, the OAuth credential Claude Code stores: the Keychain item
  `Claude Code-credentials` (or `Claude Code-credentials-<hash>` for a non-default config folder),
  read through `/usr/bin/security`, or else `<configDir>/.credentials.json`.
- The modification times (not the contents) of `history.jsonl`, `projects/**/*.jsonl` (Claude) and
  today's and yesterday's `sessions/` files (Codex), to tell whether an account is in use right now.
- The installed Claude Code version (it runs `claude --version`), for the request's User-Agent.

**It sends:**

- For each Claude account, `GET https://api.anthropic.com/api/oauth/usage` with that account's
  access token. The response is usage percentages, reset times and extra-usage spend.
- For each Codex account, nothing itself: it starts `codex app-server` with that account's
  `CODEX_HOME` and asks it for its rate limits over stdin/stdout. Codex talks to OpenAI with its own
  credentials, as it does when you use it. `OPENAI_API_KEY`, `CODEX_API_KEY` and
  `CODEX_ACCESS_TOKEN` are removed from the environment it gets, so it uses the login in that folder.

**It writes:**

- `~/Library/Application Support/SpendBar/accounts.json` (your account list) and `history/`, one
  JSON Lines file of usage percentages and extra-usage spend per account, kept for 30 days. No tokens.
- A snapshot of the latest numbers for the widget, in the widget's own sandbox container.

## Caveats

Neither usage source is a documented, stable API. The Claude endpoint, its response shape and the
Keychain naming scheme were worked out from live responses and from other open source tools; the
parser refuses shapes it does not recognise rather than showing 0%, so a change shows up as an
error on the card. If that happens, `spendbar-cli usage --raw` or `codex --raw` shows what came
back.

## More

- [CONTRIBUTING.md](CONTRIBUTING.md): build, test, and the rules.

MIT licensed; see [LICENSE](LICENSE).
