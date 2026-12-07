# Contributing

## Build and test

```sh
swift build                 # everything: SpendBar, SpendBarWidget, spendbar-cli
swift test                  # the SpendBarCore tests; fixtures and fakes only, no network or Keychain
scripts/bundle.sh           # build/SpendBar.app, signed with "SpendBar Dev" if you have it, else ad-hoc
```

`.build/debug/SpendBar --snapshot out.png` polls once with your real accounts, renders the panel to
`out.png` (and the menu bar label to `out-label.png`) and exits. Those images show your real usage
and account aliases; check them before you share one.

## The rules

**Read-only towards credentials.** SpendBar reads Claude Code's and Codex's credentials and never
refreshes, rewrites or copies them: refresh tokens rotate, so a refresh here logs the CLI out. It
never writes a token to disk, logs or history.

**Unknown responses are errors, not zeros.** Both usage sources are undocumented. A response the
parser does not recognise must surface as an error on the card, never as 0%. Every parser change
comes with a fixture in `Tests/SpendBarCoreTests/Fixtures/` and a test over it.

**Fixtures carry no personal data.** When you capture a new one with `spendbar-cli usage --raw` or
`codex --raw`, replace account ids, emails and reset-credit ids with `redacted` before committing.

## Style

- Core logic goes in `SpendBarCore` with tests; the app, widget and CLI stay thin.
- No third-party dependencies.
- Comments say why, in plain sentences.
