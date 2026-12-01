# 0.5.4 — public release polish (preview)

- New public README: features, requirements, install, build, privacy and uninstall.
- About window now shows "© 2026 Marb Dev. Released under the MIT License." and a View License button.
- LICENSE lists Marb Dev first; the original MIT copyright line is kept as "Portions copyright", as the
  license requires. NOTICE is now a short third-party notice.
- Core source file renamed to `Sources/Core.swift`. Removed the internal review notes (VALIDATION.txt) and
  outdated 0.3.x preview images.
- No feature changes. The five-hour session restart is unchanged.

# 0.5.3 — menu bar cleanup (preview)

- **Menu bar, Rings style:** removed the extra "W80%" text that appeared once weekly usage reached 80 %.
  Weekly stays in the inner ring, which still turns orange (70 %+) and red (90 %+). "Both" style unchanged.
- Removed the Swift "Sendable" compiler warnings in the reset-alert cleanup (no behaviour change).
- Includes all 0.5.2 safety fixes (0.5.2 passed `./test.sh` and installed on macOS 27.2). The five-hour
  session restart is unchanged.

# 0.5.2 — safety update (preview)

- **Local session sync:** a folder that can't be read is now treated as unknown, not empty. The whole sync
  round stops before anything is moved, copied or deleted, so healthy sessions in other accounts stay put.
  An existing task/scheduled-task list that can't be read is also left unchanged.
- **Settings backup:** restore checks the file's app name and format first and rejects other files or
  unsupported formats without changing anything. Existing Claude Duo backups still restore. Exports are
  written owner-only (0600) and the save message says the file holds prompts and account emails.
- **Copy & Open Claude:** with Separate desktops, the ⋯ menu lists each account ("Copy & Open in …") and
  opens that account's own desktop; any call without a clear account asks which one first. Unchanged when
  Separate desktops is off.
- **Reset alerts:** removing an account cancels its pending and delivered alerts, stale alerts for missing
  accounts are cleared on each refresh, and tapping an old alert for a removed account does nothing.
- **Installer:** the new app is staged and verified (signature, bundle ID, executable) before the running
  app is stopped; the previous app is kept aside and restored automatically if the swap fails.
- **Claude status dot:** a request still in flight when the setting is turned off can no longer bring the
  dot back.
- New `Tests/SafetyTests.swift` (run by `./test.sh`). The five-hour session restart is unchanged.

# 0.5.1 — Claude Code sign-in fix (stable)

- Marked stable by the maintainer on 29 Nov 2026 after a live check started a fresh five-hour window.
- `Brand.build` aligned with `Info.plist` (11).

- Preserve the macOS username when Duo launches Claude Code so it can locate the signed-in user’s subscription.

# 0.5.0 build 11 — Start from 0% (preview)

- Send once on a freshly confirmed idle five-hour window, including when Duo has never seen the prior reset.

# 0.5.0 build 10 — Scheduled five-hour restart (preview)

- Schedule a restart check one minute after the reported reset, regardless of usage percentage.

# 0.5.0 build 9 — Five-hour session restart (preview)

- Added optional one-message startup of a new usage window for a selected profile after Duo confirms an exhausted five-hour window has reset. Uses the matching Claude Code subscription login.

# 0.5.0 build 8 — Claude status light, prompt library, settings backup (preview)

- **Claude status light:** Claude Duo checks status.claude.com every 3 minutes (claude.ai and Claude Code
  components). When either is degraded or down, a red dot blinks in the middle of the menu bar ring, a
  banner with a Details button appears at the top of the panel, and the tooltip shows the incident.
  Settings → Menu bar → Claude status dot (default on). Reduce Motion keeps the dot steady.
- **Prompt library:** new quote button in the header. Save prompts with a title, click one to copy it,
  "⋯" for Copy & Open Claude, Edit and Delete. Stored in `prompts.json` (0600).
- **Settings backup:** Settings → General → Back up settings (Export…) / Restore settings (Import…). A JSON
  file with settings, prompts and account names/desktop looks. Logins are never included. Restore keeps
  this Mac's Separate desktops and Chrome profile choices.

# 0.4.2 — calmer native Liquid Glass look (stable)

- Clear neutral glass buttons and switches (no teal tint everywhere); the active account card is no
  longer colour-tinted and the Active badge is a quiet dot + label. Colour stays only where it means
  something (usage bars, 70 %/90 % warnings).
- Fixed the grey square corners behind the account card (the list only scrolls when taller than the screen).
- The "Chrome data" / Full Disk Access check runs only while Switch extension account is on.
- Built, installed and UI approved on macOS 26 (MacBook Pro 16-inch). Marked stable.

# 0.4.1 — warning colours in the menu bar

- Menu bar rings turn orange from 70 % and red from 90 %, each ring on its own (outer = 5-hour,
  inner = weekly). The weekly % text (W82% / "5-hour and weekly %" mode) uses the same colour.
- While a ring is coloured the item draws its own white (dark menu bar) or near-black (light) ink;
  otherwise it stays a template image tinted by macOS like system icons.
- Includes the 0.4.0 "Claude is ready again" reset notification (Settings → Notifications).

# 0.4.0 — MARB DEV panel redesign, weekly ring, reset alerts

- New Meterly/Glowly-style panel: NSStatusItem + NSPopover (replaces MenuBarExtra), 340 pt wide,
  app glyph + live status dot header, glass refresh/settings buttons, measured height (no clipped cards).
- Account cards with two Meterly value tiles (5-hour teal, weekly violet; orange at 70 %, red at 90 %).
- Settings moved into the same panel (gear in, back out, Esc goes back), grouped glass rows with real
  macOS pop-up menus; version line pinned at the bottom. Footer: Add Account, Open All, Quit (⌘Q).
- Menu bar: choose 5-hour only, 5-hour + weekly ring (default: outer ring 5-hour, inner ring weekly),
  or 5-hour and weekly %. In ring mode the weekly % appears automatically from 80 %. Stable width
  (grows at once, shrinks after 8 s). Template image follows light/dark like system icons.
- New "Limit reset alert" notification (Off / After heavy use ≥70 % / Every reset): a local macOS
  notification at the exact 5-hour reset time, with an Open Claude action.
- Fixed: generated account shortcuts now use the app version/build (were hard-coded 0.3.0 / 3).
- Fixed: SECURITY.md no longer calls the release "preview" while README says stable.
- Not built or run yet: needs a Mac build (./test.sh, ./install.sh) and real light/dark checks.

# 0.3.1 — stable channel, sync reliability

- Isolate selected sync categories from unrelated APIs.
- Preflight plugin availability; explicitly report inaccessible/shared items.
- Treat asynchronous memory imports as unverified; save directional pending receipts, block duplicate submissions, and require destination review before advancing history.
- Retain ambiguous/rejected memory attempts and offer deliberate retry controls.
- Preserve failure-report links and attempted skill archives privately.
- Add focused failure regressions and a read-only diagnostic command.
- Stable channel designated by the maintainer on 2026-11-24. Known issue: historical upload HTTP 400 is unresolved; real two-account imports remain unverified.

# Changelog

## 0.3.0 — Claude Duo by Marb Dev

- New independent identity dev.marb.claudeduo and non-destructive migration.
- Original linked-circle icon, developer/website branding and About window.
- Compact settings sections, explicit screen-aware viewport and smaller footer.
- Default-on reversible native Claude menu-bar preference with restart guidance.
- MIT license bundled in the app and generated shortcuts.
- Preference locking, restoration/malformed-file tests and migration tests.

Tests: 62 account/preference fixture assertions, two migration tests and the
existing settings/memory sync fixtures passed. Real two-account and Chrome
pairing acceptance checks remain pending. No public GitHub release was made.

## 0.2.0 — first Claude Duo release

Separate desktops, account colors/themes/badges, Chrome profile assignments,
Accounts/Settings views and optional native glass appearance.
