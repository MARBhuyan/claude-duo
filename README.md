# Claude Duo

**Multiple Claude accounts, one Mac.** Claude Duo is a native macOS menu bar app for people who use more than one Claude account. It shows your usage at a glance, switches accounts in one click and can run each account in its own Claude Desktop window side by side.

Designed and developed by **[Marb Dev](https://marb.dev/)**.

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black) ![Swift](https://img.shields.io/badge/Swift-SwiftUI%20%2B%20AppKit-orange) ![License: MIT](https://img.shields.io/badge/license-MIT-blue)

---

## Features

**Usage at a glance**
- Menu bar ring with the active account's 5-hour usage, plus an inner ring for weekly usage. Turns orange at 70 % and red at 90 %.
- A compact Liquid Glass panel with 5-hour and weekly usage for every account and their reset times.
- Optional alert when an account's 5-hour limit resets.
- Claude status light: a red dot in the menu bar when claude.ai or Claude Code reports a problem.

**Accounts**
- One-click switching between saved Claude Desktop logins. Claude is closed gracefully and your login is backed up before every switch.
- **Separate desktops:** run every account in its own Claude window at the same time, each with its own Dock icon, colour, light/dark look and Chrome profile.
- Optional auto-switch to the least-used account when a limit is close.
- Shared local Claude Code and Cowork sessions across accounts.

**Sync and tools**
- Copy skills, plugins and selected preferences from one account to another, with a preview before anything is written.
- Memory sync between accounts, with a review step for every import.
- Prompt library: save prompts, copy them or open them in the account you choose.
- Settings backup and restore. Logins are never included in a backup.
- Optional five-hour session restart through Claude Code (off by default).

## Requirements

- macOS 13 Ventura or later (Liquid Glass look on macOS 26 and later)
- Tested on Apple Silicon
- Xcode Command Line Tools to build: `xcode-select --install`
- Claude Desktop

## Install

```bash
git clone https://github.com/MARBhuyan/claude-duo.git
cd claude-duo
./install.sh
```

The installer builds the app, checks it, installs it to `~/Applications/ClaudeDuo.app` and keeps your previous version until the new one is confirmed working. To update, pull the latest code and run `./install.sh` again (or double-click **Install Update.command**).

Claude Duo is built and ad-hoc signed on your own Mac, so no notarized download is needed.

## Getting started

1. Open Claude Duo from the menu bar.
2. Sign in to Claude Desktop with your first account, then choose **Add Account**. Repeat for each account.
3. Open **Settings** (gear icon) to choose the menu bar style, turn on separate desktops, alerts, sync and more.

macOS may ask for Keychain access (to read your saved Claude login) and, for some features, Full Disk Access. Claude Duo explains each request when it is needed.

## Build and test

```bash
./build.sh     # builds build/ClaudeDuo.app
./test.sh      # runs the automated test suites with temporary test data
```

Set `DUO_SIGNING_IDENTITY` to sign with your own developer certificate instead of ad-hoc signing.

## Privacy

- Everything stays on your Mac, in `~/Library/Application Support/ClaudeDuo`. Saved logins and backups are private (owner-only).
- No analytics and no tracking. The app talks only to claude.ai and status.claude.com, and runs Claude Code only if you turn on the five-hour restart.
- Claude.app is never modified, patched or re-signed.

See [PRIVACY.md](PRIVACY.md) for details and [SECURITY.md](SECURITY.md) to report a problem.

## Uninstall

```bash
./uninstall.sh          # removes the app, keeps your data
./uninstall.sh --purge  # also removes saved accounts and settings
```

## Good to know

Usage and sync features use claude.ai web endpoints that are not officially documented and may change. Use Claude Duo only with accounts you are allowed to use, and within your plan's terms. It is not a way to get around usage limits or account restrictions.

## License

Released under the [MIT License](LICENSE). See [NOTICE](NOTICE) for third-party notices.

Claude is a trademark of Anthropic, PBC. Claude Duo is independent software and is not affiliated with or endorsed by Anthropic.

---

Made by **[Marb Dev](https://marb.dev/)** · [Changelog](CHANGELOG.md)
