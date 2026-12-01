# Contributing to Agents Widget

Thanks for your interest in improving Agents Widget.

## Getting started

```bash
git clone https://github.com/wezchow/agents-widget.git
cd agents-widget
swift build          # macOS 14+, Xcode Command Line Tools
```

The project has zero third-party dependencies — pure Swift + SwiftUI.

## Development workflow

1. **Explore the code first.** `AgentsWidget/App/Providers.swift` holds the
   data sources (Claude Code / Codex / Hermes / custom HTTP); everything
   else lives in `AgentsWidgetApp.swift`. Read the "Pitfalls" section of the
   README before touching polling, timers, or the notification center —
   this codebase has documented traps (Timer stalls in SPM MenuBarExtra,
   silent Codable failures, TCC-denied AppleScript).
2. **One deliverable per PR.** Small, focused changes review faster and
   ship faster.
3. **Verify before pushing** (CI enforces all of this, but run locally first):
   - `rm -rf .build && swift build` — zero errors AND zero warnings
   - `./scripts/build-app.sh` — packages and ad-hoc signs the .app
   - Run it locally; check the process stays under ~5% CPU idle and no
     new crash reports appear in `~/Library/Logs/DiagnosticReports`
4. **Repo language is English.** Code, comments, UI strings, docs, commit
   messages, and release notes. CI fails on CJK characters in tracked
   files (the Chinese README, `README.zh-CN.md`, is the single exception).
5. **No proprietary names.** Test data, screenshots, and examples must use
   generic agent names (`code-reviewer`, `test-runner`). A screenshot of
   your real working environment probably contains things that should not
   be public.
6. **Icons are SF Symbols** (Apple-licensed, no third-party icon assets,
   no emoji in the UI).
7. **Versioning:** 0.x.y patches during development; minor bumps for
   feature generations. `scripts/build-app.sh` derives the bundle version
   from the latest git tag — tag before packaging a release.
8. **CHANGELOG.md entry per version**, release notes in English.

## Adding a data source

Implement the `Provider` protocol in `Providers.swift` — a single
`snapshot()` function returning `[AgentSnapshot]`. Requirements:

- Strictly read-only; a failed snapshot returns an empty array plus an
  error string (never break the other sources)
- No content exposure: counts and status only, never message text
- Cache expensive scans (process enumeration, subprocess calls) — the
  poller runs every 2 seconds

## Pull requests

- CI must be green: zero-warning build, .app packaging checks, Info.plist
  assertions, English-only policy
- Describe what a user sees changing, not just what the code does
- Screenshots for visual changes

## Reporting bugs

Open an issue with: macOS version, Agents Widget version (panel footer),
data sources enabled, and what you expected vs. what happened. Crash
reports from `~/Library/Logs/DiagnosticReports` help enormously.
