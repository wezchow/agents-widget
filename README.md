# Agents Widget

**English** | [简体中文](README.zh-CN.md)

A macOS menu bar app that shows, at a glance, what **every kind of** AI agent on your machine is doing — who is online, who is working, who has unread messages for you, and who is asleep.

**Multi-agent support (v0.3+)** — four built-in data sources, toggleable in the panel:

| Source | Mechanism | Status semantics |
|---|---|---|
| **Claude Code** | reads `~/.claude/sessions/*.json` (one file per session) | pid alive = online; `status=busy` = working; `status=waiting` = needs you |
| **Codex** | scans `~/.codex/sessions/**/rollout-*.jsonl` (last 3 days) | last turn event in the rollout tail: `task_complete` = needs you (amber, decays after 2h), `task_started` = working, `turn_aborted` = never amber; mtime heat is the fallback |
| **Hermes** | reads `~/.hermes/profiles/*/state.db` (SQLite, read-only) + live TUI discovery (tty-attached ~/.hermes processes, attributed via lsof) | activity in the last 30 min, a held lease, or an open TUI = online; live `session_turn_leases` = working; detail line shows the activity description |
| **Custom HTTP** | any service exposing the `/api/state?compact=1` contract (off by default — enable it after configuring your endpoint) | four states defined server-side |

The three local sources are discovered automatically and default **on**; the HTTP source defaults **off** because it presumes you run a matching service. One such service is Virtual Office (a separate 3D web visualization experiment, not part of this repo) — see `server/compact-endpoint.patch.md` to adapt your own service to the contract.

All local sources are **read-only**, and the HTTP contract carries counts only — zero content-exposure surface. To plug in another agent runtime: implement the `Provider` protocol — a single `snapshot()` function (see `App/Providers.swift`).

## Features

- **Six-state menu bar icon** (Codex Micro color semantics, v0.1.3; SF Symbols since v0.1.4 — no emoji in the UI): `powersleep` gray (off — no agent) / `circle` white (online, idle) / `waypoints` blue (working, pulsing with count) / `checkmark.circle.fill` green (done — something to read) / `exclamationmark.circle.fill` amber (**needs you** — an agent finished its turn and is waiting for a human; top urgency, always notified solo) / `xmark.octagon.fill` red (a source is failing)
- **Context water level** (v0.3.1): each hermes row shows a micro bar with its live context usage (amber at 70%, red at 90%) — a compaction is visible before it lands, and crossing 90% fires a one-shot notification so you can checkpoint first
- **Stuck detection** (v0.3): a rust "may be stuck" state between needs-you and working — the "is it stuck?" anxiety was the #1 unmet pain in the competitive research. Hermes detects frozen turns (active lease, 4+ min of silence), crashed turns (active lease, holder pid gone), and unclean ends (a lease that expired within 15 min without release); codex flags task_started rollouts with a stale mtime. Stuck rows sort above Working, survive active-only, and notify once on transition (on by default)
- **Side navigation** (v0.3): Roster / Cost / Preferences pages behind a left icon rail — attention monitoring, money, and configuration are different tasks with different visiting frequencies, so each gets its own page instead of stacking onto one view; future pages (file tracking, budgets) have room to grow
- **Cost dashboard** (v0.3): per-agent token spend ranking across Hermes, Claude Code AND Codex, daily trend sparkline, Today / 7d / 30d periods, and configurable $-per-1M-token rates — the "where did the money go" answer for API-paying users (subscription-quota widgets do not cover this). Aggregated locally from Hermes session DBs and Claude Code transcripts, read-only, cached, only while the page is visible
- **Transition notifications**: macOS notifications on agent state changes — new messages (on by default) / work started / work finished / presence changes (last three off by default, toggle in panel)
- **Notification throttling & aggregation** (v0.6): events inside a 5-second window coalesce into one notice (`💭 3 agents started working: eva, planner, qa`); DMs always deliver solo; a 30-second quiet period after launch prevents the first snapshot from replaying as a notification flood. Measured motivation: 13 active agents produce 1400+ messages/hour — per-event notifications are unusable at that scale
- **In-panel settings**: data source URLs and notification toggles are edited in the panel — no `defaults write` required
- **Click-to-open panel**: agents grouped by team (collapsible, state remembered), sorted working > unread > idle > offline within each group; each row shows color · name · status · unread count · detail line
- **"What are they doing" (v0.5)**: the hermes detail line surfaces the live session activity description — `terminal command running (355s elapsed)` / `receiving stream response` / `context compression in progress` — from the sessions table's `last_activity_description`
- **Click-through actions** (v0.5, deepened in v0.8): HTTP-source rows open the web UI; hermes rows open Terminal, `cd` into the session's working directory and run `hermes chat --resume <sessionId>` — one click from "what is it doing" to watching the conversation live; claude-code rows run `claude --resume <sessionId>` (first click asks for Terminal Automation permission); codex rows run `codex resume <sessionId>` in the session's workspace (v0.1.12 — before that, codex rows were the only inert rows)
- **Keyboard navigation** (v0.1.21): arrow keys walk the roster in display order (selected row highlighted and scrolled into view), Return performs the row's click action, Escape closes the panel. The top visible row is preselected on open. The key monitor only engages while the panel is the key window — text fields and app shortcuts are never stolen
- **Notification click-through** (v0.8): clicking a notification performs the same action as clicking the row — open the web UI, or jump into the agent's session in Terminal. Notifications also show while the panel is frontmost
- **Test notification button** (v0.9): verify the whole notification pipeline on demand from Settings, instead of waiting for a real event
- **Menu bar tooltip** (v0.9): hover the menu bar icon for a per-source summary (`hermes: 6 online, 4 working · claude-code: 2 online, 1 working`) without opening the panel
- **Adaptive panel width** (v0.9): the panel sizes itself to the longest visible row (clamped 420–560pt) instead of a fixed width
- **Active-only filter** (v0.4, on by default): hides idle and offline agents — when 31 of 37 local hermes profiles are stale, zombie rows must not drown the six that actually work
- **Zombie governance** (v0.4): the hermes "online" definition tightened from "has an open session" to "activity within the last 30 minutes or holds a turn lease"
- **Launch at login** (v0.2): one-click SMAppService registration once packaged as .app
- **Offline indicator**: header shows a ⚠️ error when a source is unreachable
- - Iconography: [SF Symbols](https://developer.apple.com/sf-symbols/) — Apple's icon system, licensed for use in apps on Apple platforms. No emoji, no third-party icon assets
- Zero third-party dependencies — pure Swift + SwiftUI (macOS 14+)

## Screenshot

![Panel](docs/screenshot-panel.png)

*A six-agent demo (mock data): two working, one with unread messages, one asleep — grouped by team, sorted working-first. The header summarizes online/working/unread at a glance.*


## Install

### Build an .app (recommended — notifications and auto-launch require a bundle)

```bash
git clone https://github.com/wezchow/agents-widget.git
cd agents-widget
./scripts/build-app.sh        # produces build/AgentsWidget.app (ad-hoc signed)
cp -R build/AgentsWidget.app ~/Applications/
open ~/Applications/AgentsWidget.app
```

The app requests notification permission on first launch. Requirements: macOS 14+, Xcode Command Line Tools (`xcode-select --install`).

The build is ad-hoc signed (no Apple Developer account involved), so the first launch needs right-click → Open to bypass Gatekeeper.

### Run straight from source (no notifications / auto-launch; good for development)

```bash
swift build -c release
.build/release/AgentsWidget
```

## Configuration

Everything is editable in the panel's Settings section, or via `defaults`:

```bash
defaults write com.wezchow.agents-widget endpoint "http://127.0.0.1:8787/api/state?compact=1"
defaults write com.wezchow.agents-widget officeURL "http://127.0.0.1:8787"
# notification toggles
defaults write com.wezchow.agents-widget notifyDM -bool true              # new messages (default on)
defaults write com.wezchow.agents-widget notifyThinkingStart -bool false # work started (default off)
defaults write com.wezchow.agents-widget notifyThinkingEnd -bool false   # work finished (default off)
defaults write com.wezchow.agents-widget notifyPresence -bool false      # presence changes (default off)
```

## Data source contract

The widget consumes one lightweight JSON endpoint (`GET /api/state?compact=1`, polled every 2s):

```json
{
  "seats": [
    {
      "name": "verify",
      "team": "core",
      "color": "#3fb0ff",
      "online": true,
      "thinking": false,
      "unreadDM": 0
    }
  ],
  "ts": 1795767562.8
}
```

| Field | Type | Semantics |
|------|------|-----------|
| `name` | string | short seat name (unique) |
| `team` | string | grouping |
| `color` | hex string | seat accent color |
| `online` | bool | whether the seat's agent process is alive |
| `thinking` | bool | currently reasoning (within the recent assistant activity window) |
| `unreadDM` | int | unread message count within the time window |

**Design principle: the contract carries status counts only, never message content** — the widget has no content-leak surface by construction. Full content lives in the companion web UI.

## Virtual Office integration

The widget's HTTP source defaults to the companion Virtual Office service (a tool that renders a local AI agent organization as a 2.5D/3D office). If your server doesn't expose the compact endpoint yet, add a branch to the `/api/state` handler in `server.py`: project your existing snapshot's `seats` onto the fields above, and aggregate `speeches` per profile into the `unreadDM` count — see the reference implementation in this repo's `server/` directory.

## Project structure

```
AgentsWidget/
└── App/
    ├── AgentsWidgetApp.swift  # model, poller, views, app entry
    └── Providers.swift        # multi-agent data source adapters
Package.swift                   # SPM manifest, zero dependencies
server/
└── compact-endpoint.patch.md   # server-side compact endpoint reference
```

## Pitfalls we hit (SPM + MenuBarExtra) — so you don't have to

- **Timers stall**: when an SPM executable runs `MenuBarExtra`, both `Timer.publish().autoconnect().sink` (Combine) and `Timer + RunLoop.main` (Foundation) stop firing after the first tick. Use **recursive chained scheduling** for polling instead: schedule the next round with `DispatchQueue.main.asyncAfter` at the tail of the request callback, never depending on the RunLoop dispatching timers (control experiment: one-shot URLSession requests work fine in the same context).
- **Codable strict decoding fails silently**: one extra or missing field makes decode throw, and the UI just shows everyone offline with no error. Always `print` inside the catch during development, and use `decodeIfPresent` for non-critical fields in production.
- **Swift print is fully buffered when stdout is redirected to a file**: diagnostic logs in a file may lag. Validate the network layer against the server's access log instead.
- **UNUserNotificationCenter.current() crashes in a bundle-less process**: it throws `NSInternalInconsistencyException` (bundleProxyForCurrentProcess is nil). Create it lazily, only after confirming the process has a bundle identifier.

## Roadmap

- [x] ~~Transition notifications~~ (v0.2)
- [x] ~~In-panel settings~~ (v0.2)
- [x] ~~Launch at login (SMAppService)~~ (v0.2)
- [x] ~~.app packaging script~~ (v0.2)
- [x] ~~Multi-agent providers~~ (v0.3)
- [x] ~~Zombie governance + active-only filter~~ (v0.4)
- [x] ~~Activity descriptions + click-through actions~~ (v0.5)
- [x] ~~Notification throttling & aggregation~~ (v0.6)
- [ ] Thinking-text excerpts (server-side, configurable redaction length)
- [ ] Row click → jump to the exact session (Terminal/iTerm2 pane targeting)
- [ ] Prebuilt GitHub Releases + notarization (currently ad-hoc; first open needs right-click → Open)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) — zero-warning builds, English-only
repo, no proprietary names in test data, one CHANGELOG entry per version.
Bug reports and PR templates live under `.github/`.

## License

MIT — see [LICENSE](LICENSE).
