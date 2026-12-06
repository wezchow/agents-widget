# Agents Widget

**English** | [简体中文](README.zh-CN.md)

**A macOS menu bar app for watching every AI agent on your machine** — who is working, who finished and has something to read, who is stuck, and who is waiting on you. One glance answers the only question that matters: *"does anything need me?"*

| Roster — attention | Cost — spend | Preferences |
|---|---|---|
| ![Roster](docs/screenshot-panel.png) | ![Cost](docs/screenshot-cost.png) | ![Preferences](docs/screenshot-prefs.png) |

*Demo data (mock source). Real data sources are discovered automatically.*

## Why

You run several AI coding agents — Claude Code, Codex, Hermes — across a dozen terminal tabs. Two problems follow:

1. **A permission prompt sits unanswered for 40 minutes** while you work on something else. The amber state and its notification exist for exactly this.
2. **"Is it stuck, or is it thinking?"** — the rust *may be stuck* state answers it from real signals (dead process, silent lease), not guesswork.

Plus the question nobody's widget answers for API users: **where did the money go this week?**

## Quick start

```bash
git clone https://github.com/wezchow/agents-widget.git
cd agents-widget
./scripts/build-app.sh        # produces build/AgentsWidget.app
cp -R build/AgentsWidget.app ~/Applications/
open ~/Applications/AgentsWidget.app
```

Requires macOS 14+ and Xcode Command Line Tools (`xcode-select --install`). The build is ad-hoc signed — the first launch needs right-click → Open to bypass Gatekeeper. Claude Code, Codex and Hermes sessions are discovered automatically on first run; no configuration needed.

## What it does

**Attention-first roster.** Rows are grouped by what they need from you — Needs You (amber) → Done (green, unread result) → Working → Online → Offline — not by which CLI they run. The menu bar icon is itself a dashboard: an amber badge with the count of agents waiting on a human.

**Six-state menu bar icon** (Codex Micro color convention): gray = no agent · white = online idle · blue = working (pulsing, with count) · green = done, something to read · amber = **needs you** · red = a source is failing.

**Stuck detection.** An agent in *working* state that has gone silent or whose process died turns rust: frozen turns (active lease, 4+ min of silence), crashed turns (dead holder pid), unclean ends. One-shot notification on transition.

**Context water level.** Long hermes sessions show their live context usage per row (amber at 70%, red at 90%) — you see a compaction coming before it squashes the agent's memory, and crossing 90% fires a one-shot notification so you can checkpoint first.

**Cost dashboard** — for API-paying users (subscription-quota widgets don't cover this): per-agent token spend across Hermes, Claude Code and Codex, daily trend, Today / 7d / 30d periods, configurable $-per-1M-token rates. Aggregated locally, read-only, only while the page is visible.

**Click a row, land in its terminal.** A live TUI is focused in its existing iTerm2/Terminal tab; a dead session resumes in a new window. Stuck agents get the same one-click jump from the menu bar icon's right-click menu.

**Notifications with context.** "needs you · waiting for approval: git push" instead of a bare ping. Events coalesce inside a 5s window (13 agents can produce 1400+ messages/hour — per-event notifications are unusable). Every toggle is in the panel.

## Data sources

| Source | Mechanism | Status semantics |
|---|---|---|
| **Claude Code** | `~/.claude/sessions/*.json` | pid alive = online; `busy` = working; `waiting` = needs you |
| **Codex** | `~/.codex/sessions/**/rollout-*.jsonl` (last 3 days) | last turn event: `task_complete` = needs you (decays after 2h); `task_started` = working |
| **Hermes** | `~/.hermes/profiles/*/state.db` (SQLite, read-only) + live TUI discovery | held lease = working; recent activity = online; detail line = live activity description |
| **Custom HTTP** | any service exposing the compact contract (off by default) | four states defined server-side |

The three local sources default **on** and need no configuration. All reads are **strictly local and read-only**; the HTTP contract carries status counts only — zero content-exposure surface. To add a runtime: implement the `Provider` protocol (one `snapshot()` function, see `App/Providers.swift`).

The HTTP contract (`GET /api/state?compact=1`, polled every 2s):

```json
{
  "seats": [
    { "name": "verify", "team": "core", "color": "#3fb0ff",
      "online": true, "thinking": false, "unreadDM": 0 }
  ],
  "ts": 1795767562.8
}
```

A reference implementation for adapting an existing service is in `server/compact-endpoint.patch.md`; `scripts/mock-office.py` is a six-seat demo server (the screenshots above).

## Keyboard

↑/↓ walk the roster · Return opens the selected agent · Escape closes. Active Only filters idle/offline rows; pinned agents survive it.

## Pitfalls we hit (SPM + MenuBarExtra) — so you don't have to

- **Timers stall** under SPM `MenuBarExtra` (Combine and Foundation both, after the first tick). Poll with recursive chained `asyncAfter` from the tail of each callback.
- **Codable strict decoding fails silently** — the UI shows everyone offline with no error. `print` in the catch; `decodeIfPresent` for non-critical fields.
- **`UNUserNotificationCenter.current()` crashes in a bundle-less process** (`NSInternalInconsistencyException`). Create it lazily, only after confirming a bundle identifier exists.
- **Swift print is fully buffered when stdout is redirected** — file logs lag behind; validate against the server's access log instead.

## Roadmap

- [x] Multi-agent providers, stuck detection, context water level, cost dashboard, side navigation
- [ ] Needs-you re-nudge (30 min unanswered → one reminder)
- [ ] Quiet hours for notifications
- [ ] Developer ID signing + notarization (ad-hoc today; re-deploys reset TCC permissions)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) — zero-warning builds, English-only repo, one CHANGELOG entry per version. Issue/PR templates under `.github/`. Icons: [Lucide](https://lucide.dev) (ISC, see [NOTICE.md](NOTICE.md)).

## License

MIT — see [LICENSE](LICENSE).
