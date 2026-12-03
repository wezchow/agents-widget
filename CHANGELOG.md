## [0.3.0] — 2026-12-01

### Added
- Side icon navigation: the panel is now a multi-page shell (Roster / Cost /
  Preferences) with a left rail — attention monitoring, money, and
  configuration each get their own home instead of stacking onto one view.
  Future pages (file tracking, budgets) have room to grow.
- Cost page: per-agent token spend ranking, daily trend sparkline, and
  Today / 7 days / 30 days periods. Dollars come from user-configured rates
  ($ per 1M tokens); without rates, token counts show. Aggregated locally
  from Hermes session DBs and Claude Code transcripts (read-only, cached,
  only while the page is visible).
- Refresh moved to the rail's foot — available from every page.
- Navigation icons from the Lucide set (ISC license, see NOTICE.md) —
  consistent line style matching the panel's visual language, rendered as
  template NSImages so they tint with state.
- Stuck detection: a rust "may be stuck" state between needs-you and working
  — the "is it stuck?" anxiety was the #1 unmet pain in the competitive
  research. Hermes: three lease-lifecycle signals (frozen turn — active
  lease with 4+ min of silence; crashed turn — active lease whose holder
  pid is gone; unclean end — a lease that expired within the last 15 min
  without a clean release). Codex: task_started with a stale rollout mtime.
  Rows sort above Working, exempt from active-only, one-shot notification
  on transition (on by default, "Stuck alerts" toggle).
- Cost page now aggregates Codex rollouts too (per-turn token_usage_record
  lines; cached reads excluded, cache writes billed — same convention as
  the claude parser). Names prefixed "codex/" to stay distinct from
  same-named hermes profiles.
- Needs-you notifications carry context: the body now includes the agent's
  detail line (live activity description) — "needs you · waiting for
  approval: git push" instead of a bare "waiting on a human" (the #2 pain
  in the competitive research: needs-input with no context).
- The menu-bar icon's right-click menu gains a stuck section (hourglass
  icon) between needs-you and done — same one-click jump to the terminal.
- Context water level per hermes row: a micro bar + percentage next to
  the status badge, fed by the live session's last api prompt size
  (model_config._usage_anchor.prompt_tokens) against the model's window
  (glm-5.3/5.4 = 1M, claude = 200K, gpt-5 = 400K, deepseek/qwen = 128K).
  Hidden below 50% (noise), amber from 70%, red from 90% — compaction is
  visible BEFORE it lands. Crossing 90% fires a one-shot notification
  ("context at 92% — compaction imminent", "Context near limit" toggle,
  on by default) so the user can checkpoint (export notes, split the
  session) before the agent's memory gets squashed.
- Roster row transitions: rows slide in from the leading edge (with a soft
  fade) when an agent appears, and slide back out when it disappears —
  data-driven (poller snapshots), group collapses/expansions, and the
  Active Only filter all use the same motion. The animation context is
  created only when the row structure actually changed (row set or
  attention-group membership) — an unconditional withAnimation on every
  2s poll kept Core Animation transactions hot; the guarded form measures
  identical idle CPU to the pre-animation build (A/B verified).
- Cost page loading skeleton: the first aggregation of a window takes a
  second or two (hundreds of session files); the page now shows a quiet
  shimmer of placeholder bars instead of a frozen panel. Subsequent
  refreshes keep the old data visible (no skeleton flash over known
  numbers).
- The working-state menu-bar icon switched from the SF Symbols brain to the
  Lucide "waypoints" (a node network — the several-agents-in-parallel
  metaphor), larger than the previous bot (15/16pt vs 13/14pt). Icon tinting moved
  to NSImage-level compositing (cached per name+color): SwiftUI
  foregroundStyle does not reliably tint template NSImages inside an
  NSStatusItem-hosted view (the bot rendered invisible — verified by
  zero-blue-pixel scans — while popover icons worked).

### Changed
- Preferences consolidated into the panel (nav → gear) instead of a
  standalone window; the icon's right-click "Preferences…" opens the panel
  directly on that page.
- Keyboard roster navigation (arrows / Return) now applies only on the
  Roster page.
- Unified panel size across all pages (460×560) — the popover no longer
  resizes when switching pages.

### Fixed
- Agent states were very inaccurate, two causes:
  1. An open TUI counted as "online" — but a terminal window left open
     for days is not an agent. 13 of 23 open TUIs belonged to profiles
     silent for 40-72 hours; they now show idle/offline based on actual
     session activity (the TUI only keeps the row visible and clickable).
  2. The 5-minute state.db mtime skip hid recently-active agents whose
     db was quiet for longer; the skip now matches the online window
     (30 min), so a profile that can be online is never filtered out.
- Detail lines no longer show paths: activity descriptions are stripped
  to readable verb phrases ("terminal command running (355s elapsed)",
  "receiving stream response"); titles read as the "what"; idle TUIs say
  "stale TUI · session quiet" instead of a cwd fragment.
- Green focus ring around the first nav icon (macOS draws keyboard focus
  rings in the system accent color; nav is mouse-only, effect disabled).
- Clicking a hermes row could focus the wrong terminal tab: TUI-to-profile
  attribution now prefers the strong signal (process working directory
  inside the profile) and only falls back to agent.log handles for
  profiles the strong pass cannot place. Single-pass first-wins let an
  unrelated process holding another profile's log steal the anchor.

# Changelog

All notable changes to this project are documented here.
Versioning: 0.1.x patch increments during early development;
minor/major bumps are reserved for real milestones.

## [0.1.21] — 2026-11-30

The panel is now fully keyboard-navigable — the interaction model's last
mouse-only gap. Open the panel, and arrow keys walk the roster, Return jumps
into the selected agent's terminal/web UI (same action as a row click), and
Escape closes the panel. The top visible row is preselected on open, so
"open panel, hit Return" always goes somewhere predictable.

- Arrow keys walk the visible roster in display order; the selected row is
  highlighted and auto-scrolled into view on long lists
- Return / Enter performs the row's click action (focus live TUI, resume in
  Terminal, or open the web UI); Escape closes the panel
- The top visible row is preselected whenever the panel opens
- Keys are routed through a local event monitor that only engages while the
  panel is the key window: text fields being edited (endpoint settings) and
  app shortcuts (Refresh r / Quit q) are never stolen
- Fixed: the amber menu-bar badge now counts the agents WAITING on you —
  it previously showed the working count, which read as "N agents need you"
  while actually meaning "N agents are working"

## [0.2.0] — 2026-12-01

First minor bump — the attention-first redesign series is complete and
stable. New in this version:

- Pin to Top: right-click any agent to pin it — pinned agents get their
  own leading group (white accent), a pin marker on the row, and stay
  visible even under the active-only filter. For rosters where a handful
  of agents matter most (planner/verify running dozens of events a day)
- Backlog from the needs-collection round (deferred by user decision):
  usage quotas (not applicable — API usage, not subscription), in-panel
  approvals (no current need), file-tracking sidebar (next version
  candidate)

## [0.1.29.1] — 2026-12-01

Layout breathing pass (user direction):

- Spacing rhythm widened throughout: rows 38pt with 4-5pt gutters,
  panel padding 14pt, header and group headers breathe
- Refresh moved out of the footer into the header as a compact icon at
  the far right; the active-only toggle sits second-from-right
- Footer reduced to a small monospaced version string

## [0.1.29] — 2026-12-01

Pixel-accuracy pass against the approved HTML mockup (vision-assisted
diff), flat style — gloss removed:

- Row cards: flat translucent fill, glossy top-seam gradient removed
- Left status bar inset (was clipped by the rounded corner)
- Keyboard-selection ring hidden until the user actually presses a
  navigation key (the preselected top row showed a stuck ring)
- Group header: duplicate orphan count removed; count capsule on a
  neutral fill
- Detail lines: embedded absolute paths collapsed to …/basename
- Active-only toggle muted gray (was saturated green, pulling attention)
- Panel height formula tightened — no dead void under short lists
- Vision tooling fixed this round (auxiliary.vision.provider must be
  "custom", not "openai_compatible" — root cause of the persistent 400s)

## [0.1.28] — 2026-12-01

Visual identity v3 — hybrid of the two winning sketch directions
(Linear stats × Raycast glow), user-selected:

- Palette shift: working is now Raycast violet (#8e95ff), done green
  (#4ade80), needs-you amber (#ffb224) — one color gene running from
  header numbers through group titles to row dots
- Header: Linear-style bare tabular numbers + micro uppercase labels,
  no boxes or icons; the amber stat carries a soft glow halo
- Row status: Raycast-style glowing dots (halo + pulse when urgent or
  working, static glow when done) replacing icon badges
- Panel backdrop: deep near-black gradient (#141519 → #0f1014)
  replacing the material blur; row glass fills darkened to match

## [0.1.27] — 2026-11-30

- Scroll bar no longer overlaps content: the roster's right edge now
  reserves 10pt for the overlay indicator
- Density dialed back: row min-height 34pt with tighter vertical
  rhythm (3pt spacing), panel width clamp 600pt and scroll-area clamp
  660pt — the panel breathes instead of feeling stuffed

## [0.1.26] — 2026-11-30

Visual refresh toward the 2026 design direction (macOS Tahoe Liquid
Glass, the language the new Raycast also adopted):

- Panel backdrop: .ultraThinMaterial frosted glass (wallpaper shows
  through) replacing the flat vibrantDark fill; forced dark appearance
  removed so colors adapt for contrast
- Rows: glass cards — subtle white fill, a top light-seam gradient
  (liquid gloss), hover/selected states brighten the glass instead of
  painting gray
- Group headers: count in a translucent semantic-color capsule fill
  (was outline stroke); rounded-design numerals
- Header numbers in rounded design; more breathing room overall
  (row height 34pt, panel padding up)

## [0.1.25] — 2026-11-30

Animation + indicator fixes (user report):

- "Dots running back and forth" fixed: the old .animation(value: phase)
  form restarts from scratch on every row rebuild — and the roster
  rebuilds every poll tick (2s). ThinkingDots and the menu-bar brain
  now use stateless TimelineView (sine-driven), immune to rebuilds
- Indicator single-track: the per-row source color dot removed — the
  status edge bar is the one color signal (source info rides in the
  detail line); two competing indicators read as noise

## [0.1.24] — 2026-11-30

Visual-generation upgrade ("Command Center" design language):

- Design tokens (DS): one semantic palette — needsYou amber / done
  green / working blue — and one typography scale; no more scattered
  literal styles (65 call sites consolidated)
- Rows: 2.5pt status edge bar (urgency reads from color alone), hover
  highlight with corner radius, monospaced detail line, bold weight
  reserved for needs-you
- Group headers: semantic color per group, count in a capsule outline,
  heavy tracking micro-caps
- Panel header: numeric attention dashboard (amber/green/blue counts
  with icons) replacing the prose summary
- Popover: vibrantDark appearance (command-center look on any wallpaper)
- Keyboard selection gets a working-blue focus ring

## [0.1.23] — 2026-11-30

Interaction redesign — attention-first architecture:

- The menu bar icon IS the dashboard: an amber capsule with the
  needs-you count (the one number that matters), falling back to
  green-done count / blue-working count. The highest-frequency
  question — "does anything need me?" — now needs ZERO clicks
- The icon's right-click menu gains a dynamic head: every needs-you
  agent listed at the top (amber mark), top done agents (green mark),
  one click each straight to its terminal — the most common action
  never opens the panel
- The panel regroups attention-first: Needs You → Done → Working →
  Online → Offline, replacing source-based grouping (source stays
  visible as the row's color dot)

## [0.1.22] — 2026-11-30

Coherence pass (user review): the panel still carried the old inline
Settings section after Preferences became its own window in 0.1.18 —
two competing settings surfaces.

- Panel's inline Settings disclosure removed; the panel is now purely
  the read-only roster + active-only filter + version/refresh footer
- Panel-whitespace context menu removed (duplicate of the icon's
  right-click menu) — one entry point per action
- Footer simplified: version (click → releases) + Refresh; Open Web UI,
  Check for Updates, Quit live in the icon's right-click menu only
- Orphaned state and dead save() cleaned up

## [0.1.20] — 2026-11-30

- Fix: the status icon could vanish entirely. Its creation hung off a
  Settings-scene onAppear, which macOS does not guarantee at launch —
  when no Settings window ever opened, no icon was ever built. The
  status item is now created in the app init (main-queue async) with the
  scene onAppear kept only as an idempotent fallback

## [0.1.19] — 2026-11-30

Codex rows now show the amber "needs you" state. Until now codex was the
only source without a waiting-on-you signal: a finished codex turn looked
identical to an idle one, so the busiest source never lit the menu bar's
highest-urgency color.

- The provider reads the last turn-lifecycle event from the rollout tail
  (256KB window, cached by file mtime so the 2s poll never re-reads idle
  sessions): `task_complete` = the turn ended with the ball in your court
  (amber + "waiting for you · Nm" in the detail line); `task_started` =
  running; `turn_aborted` = you interrupted it, deliberately never amber
- A `task_complete` also suppresses the mtime-heat "working" approximation
  for that session — a turn that just finished no longer shows as running
  for the remainder of the 2-minute heat window
- Amber decays after 2 hours: an old finished task you have not touched is
  idle, not urgent
- Amber drives the existing machinery end-to-end: row badge, menu bar
  icon, and the always-notify-solo transition notification

## [0.1.15] — 2026-11-30

- Fixed a crash class where two agent rows sharing a display name killed the
  app: row identity was derived from the project name (cwd tail), so two
  codex sessions in the same directory — or two claude-code processes in
  same-named directories — collided inside the transition detector and
  trapped in Dictionary(uniqueKeysWithValues:). This was not hypothetical:
  the deployed 0.1.10 died exactly this way (crash report 2026-11-30), and
  the unfixed 0.1.14 reproduced it live within seconds of two same-cwd
  rollouts appearing
- Rows are now identified by session identity: claude-code by session UUID
  (file-name fallback), codex by rollout session UUID (file-name fallback),
  hermes by profile directory, HTTP seats by seat name. Same-named
  directories now render as distinct rows instead of crashing the poller
- The transition detector merges duplicate ids defensively instead of
  trapping, so a future provider bug degrades to one merged row rather
  than a dead menu bar app

## [0.1.15] — 2026-11-30

- Agent rows identified by session, not display name — two agents with
  the same workspace name no longer crash the panel (duplicate
  SwiftUI ForEach id). Found and fixed by the iteration loop

## [0.1.18] — 2026-11-30

Native menu-bar semantics (user request) — replaced SwiftUI's MenuBarExtra
with a manual NSStatusItem so the icon can distinguish mouse buttons:

- LEFT-click on the icon: the agent panel (NSPopover, same UI)
- RIGHT-click on the icon: traditional NSMenu — Open Web UI / Refresh Now
  / Preferences… / Check for Updates… / Quit Agents Widget
- Preferences moved OUT of the panel into a standalone window (opened
  from the right-click menu; Sources / Endpoints / Notifications / General
  incl. test notification, hidden-agent management, launch-at-login)
- The panel is now read-only roster + per-row context menus — cleaner
  separation of glance vs configure

## [0.1.17] — 2026-11-30

- Footer 'Check for Updates': GitHub API latest-release lookup with
  dotted-version comparison, result as a notification (click-through to
  the release page when an update exists)
- Panel-whitespace context menu: Open Web UI / Refresh Now /
  Check for Updates… / Quit Agents Widget — the customary tail items

## [0.1.16] — 2026-11-30

- Right-click context menu on every agent row:
  - Focus Terminal (when a live TUI exists)
  - Resume in New Window (the old left-click fallback, explicit)
  - Open Working Directory (Finder)
  - Copy Session ID
  - Hide This Agent (per-agent visibility, persisted; managed under
    Settings → Hidden agents, click to unhide)
- AgentSnapshot carries sessionId and workingDir for the menu actions
- AppleScript errors from terminal focus are now printed instead of
  silently swallowed (TCC permission denials were invisible)

## [0.1.14] — 2026-11-30

- Clicking an agent with a live TUI now focuses its EXISTING terminal tab
  (iTerm2 first, then Terminal.app) instead of opening a new window —
  the Codex Micro 'bring the window front' behavior. Falls back to the
  resume-in-new-window action when the TUI has no terminal (or the tab
  was closed)
- TUI discovery now records each profile's tty (devname of the kernel
  controlling-device); claude-code rows get their tty from the session
  pid the same way

## [0.1.13] — 2026-11-30

- Codex sandbox filter catches the symlink-resolved form of temp paths:
  probe harnesses resolve Darwin's /tmp and /var symlinks before launching
  codex, so rollouts with a session cwd of /private/tmp/... or
  /private/var/folders/... slipped past the literal /tmp/ and
  /var/folders/ prefix match and showed up as phantom agents once their
  mtime entered the 3-day display window
- Path normalization is lexical (no filesystem resolution), so sandboxes
  deleted while their rollout is still within the window stay filtered

## [0.1.12] — 2026-11-30

- Codex rows are clickable: every source's rows now resume their session —
  codex rows open Terminal in the session's workspace and run
  `codex resume <sessionId>` (the real session_meta UUID, not the rollout
  filename, which only embeds it). Before this, codex was the only source
  whose rows did nothing on click
- Codex detail line shows the actual session id tail; it previously showed
  the rollout filename's first 8 chars, which is always a date ("2026-11-")

## [0.1.11] — 2026-11-30

- Codex source filters test sandboxes: rollouts whose session cwd sits in
  /tmp, /var/folders (temp), or swift-test pools are integration-test
  artifacts, not user sessions — a security agent probing codex with fake
  app-servers lit the panel up with phantom agents
- Codex rows now show the workspace name (from session cwd) instead of a
  bare session-uuid tail; detail includes the originator
- Rollout metadata read uses the full first line (4096-byte truncation
  broke JSON parsing on long session_meta records)
- Codex source defaults off? No — kept on, but only 6h-window sessions
  show, and sandbox ones never do

## [0.1.10] — 2026-11-30

- Panel enlarged to fit the roster: the scroll area grows with visible
  rows (up to 720pt) and the width follows the longest row (up to 640pt)
  — 24 open TUIs no longer sit behind a 7-row viewport
- Panel metrics computed once per panel-open (onAppear), not per poll
  tick — recomputing frame sizes from @Published data drove a DisplayList
  update storm
- TUI scan cached for 30s: the sysctl+lsof sweep costs ~50ms of subprocess
  work; at the 2s poll cadence that averaged 12% CPU for data that changes
  at human (terminal open/close) speed

## [0.1.9] — 2026-11-29

Open TUIs are visible agents — idle no longer hides them:

- New TUI discovery for the Hermes source: sysctl KERN_PROC enumerates
  tty-attached processes running from ~/.hermes; one batched `lsof -Fn`
  attributes each to its profile via cwd or its own `logs/agent.log`
  handle (state.db handles are NOT attributable — the gateway shares
  them across profiles; PROC_PIDVNODEPATHINFO returns ENOMEM under SIP,
  hence lsof)
- An open TUI now counts as online even when its state.db has been idle
  for hours (previously zombie-governance hid open-but-idle TUIs)
- Detail line shows 'TUI open, idle' for that case
- activeOnly defaults to false again: an idle agent you left open is
  still 'an agent I'm running'; the filter stays available as a toggle

## [0.1.8] — 2026-11-29

- Reverted the agents:<org> workspace classification from v0.1.6:
  Claude Code and Hermes are two independent agent harnesses — a claude
  TUI session belongs to the claude-code group regardless of its working
  directory. The waiting→needs-you mapping stays
- Bundle version now derives from the latest git tag (the v0.1.7 zip
  shipped a stale 0.1.6 Info.plist — hand-edited versions rot)
- Agent row horizontal padding (from v0.1.7) is genuinely in this build

## [0.1.7] — 2026-11-29

(release asset was mis-versioned — superseded by 0.1.8)

- Agent rows got their missing horizontal padding

## [0.1.6] — 2026-11-29

Agent identity is WHO it works for, not which CLI it runs:

- Claude Code sessions spawned inside an agent workspace
  (…/agents/<org>/<seat>/…) are now classified under `agents:<org>` as
  `<seat> (claude)` instead of the claude-code group — a seat's claude
  instance showed up as a "stranger" under the wrong team
- Claude Code `status=waiting` now maps to the amber needs-you state
  (sessions.json exposes a real wait signal; previously assumed absent)
- Agent rows got their missing horizontal padding — content sat flush
  against the panel's left edge while group headers were inset 10pt

## [0.1.5] — 2026-11-29

Agent identity is WHO it works for, not which CLI it runs:

- Claude Code sessions spawned inside an agent workspace
  (…/agents/<org>/<seat>/…) are now classified under `agents:<org>` as
  `<seat> (claude)` instead of the claude-code group — a seat's claude
  instance showed up as a "stranger" under the wrong team
- Claude Code `status=waiting` now maps to the amber needs-you state
  (sessions.json exposes a real wait signal; previously assumed absent)

## [0.1.5] — 2026-11-29

Product-boundary fix: the HTTP source is opt-in, not default.

- The custom HTTP source (Virtual Office-compatible compact contract) now
  defaults OFF. The three local sources (Claude Code, Codex, Hermes) are
  auto-discovered and default on — an external HTTP source presumes the
  user runs a matching service and configures its endpoint, which is an
  opt-in action
- Settings label renamed to 'Custom HTTP source (compact)'; the footer
  button is now the neutral 'Open Web UI' — Virtual Office is one
  instance of the contract, not part of this project
- README clarifies the source table and no longer links the separate
  Virtual Office experiment

## [0.1.4] — 2026-11-29

Iconography: replaced every emoji with SF Symbols (Apple's icon system,
licensed for apps on Apple platforms). No third-party icon assets:

- Menu bar: powersleep / circle / brain / checkmark.circle.fill /
  exclamationmark.circle.fill / xmark.octagon.fill
- Rows: same set at small size, plus label-style error header
- Notification titles are now plain text (agent name + plain-language
  description); no emoji anywhere in the UI

## [0.1.3] — 2026-11-29

Status color semantics aligned with the Codex Micro convention (off / white
idle / blue working / green done / amber needs-you / red error):

- New amber **needs-you** state: hermes agent finished its turn within the
  last 60s (or its activity description signals waiting) — sorted first,
  always notified solo, icon shows ⚠️
- Done (green) now separated from unread: 'something to read' vs 'a decision
  is expected'
- Error (red) elevated to its own menu bar state when a source fails
- Row rendering, group ordering, active-only filter, and notifications all
  follow the new priority: needs-you > done > working > idle > offline

## [0.1.2] — 2026-11-29

- Panel footer shows the running version; clicking it opens the releases
  page (self-serve upgrade path)

## [0.1.1] — 2026-11-29

Polish, reliability, and packaging round.

- Test notification button in Settings — verify the banner + click-through
  pipeline on demand instead of waiting for a real agent event
- Menu bar tooltip: per-source summary on hover (cached, refreshed at most
  every 30s)
- Adaptive panel width (clamped 420–560pt)
- Notification click-through: clicking a notification performs the same
  action as clicking the row; banners also show while the panel is frontmost
- Hermes rows resume the live session on click (`cd <cwd> &&
  hermes chat --resume <sessionId>`)
- Performance: tooltip caching fixed a 20% sustained CPU regression
  (DisplayList update storm), never shipped
- Source toggles persist across restarts (seeded from UserDefaults at init)
- Dead-code cleanup caught by the first CI cold build (unused closure,
  write-only variables)
- CI on push/PR: zero-warning builds, .app packaging checks, Info.plist
  assertions, English-only policy
- Repository fully English (code, comments, UI strings, docs)
- README screenshot with clean mock data; build artifacts untracked

## [0.1.0] — 2026-11-28

Initial public release.

- Four data sources: Claude Code (session files), Codex (rollout files),
  Hermes (state.db read-only), Virtual Office (HTTP compact contract)
- Four-state menu bar icon: all-asleep / online / working (pulsing, with
  count) / unread (badge)
- Transition notifications with throttling: 5s-window aggregation
  ("💭 3 agents started: eva, planner, qa"), DMs always solo, 30s post-launch
  quiet period
- In-panel settings: endpoint URLs, per-source toggles, notification toggles,
  launch-at-login (SMAppService)
- Zombie governance: hermes "online" = recent activity or held lease, not
  merely an open session; active-only filter defaults on
- Activity descriptions: detail line shows what an agent is literally doing
  (e.g. "terminal command running (355s elapsed)")
- Click-through actions per source (web UI / Terminal / claude --resume)
- Recursive chained polling (Timers stall in SPM MenuBarExtra — see README)
- Zero third-party dependencies, macOS 14+
