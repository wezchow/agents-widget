# Agents Widget — Loop Retrospective

Closed: 2026-11-30. Protocol v1 (see PROTOCOL.md) set a budget of 10 versions,
0.1.12 → 0.1.21. The loop actually shipped 16 versions, 0.1.12 → 0.1.27, because
user-steered requests legitimately extended past the boundary. This document is
the honest close-out.

## What shipped, in arc order

The loop's center of gravity moved in four phases, and each phase answered a
question the previous one exposed:

1. **Reliability (0.1.12–0.1.15)** — can I trust every row, and can the app die?
   Codex click-through (the only inert rows), symlink-resolved sandbox filtering
   (phantom agents), focus-existing-TUI instead of duplicate sessions, and the
   crash class where two agents sharing a display name SIGTRAPped the whole menu
   bar — found by mining real crash reports, fixed with session-scoped row
   identity, and validated by reproducing the crash on the shipped binary.
2. **Signal (0.1.19, 0.1.21)** — which agent needs me? Amber needs-you for codex
   (mined from rollout turn-lifecycle events), the amber badge fix (it counted
   working agents while reading as "needs you"), and keyboard navigation to
   close the last mouse-only gap.
3. **Interaction architecture (0.1.16–0.1.18, 0.1.22–0.1.23)** — right-click
   menus, Preferences as a window, icon reliability (the status item that never
   appeared when Settings was never opened), a coherence pass after user review,
   and the attention-first redesign: the icon itself became the dashboard.
4. **Visual language (0.1.24–0.1.27)** — Command Center design tokens, then the
   Liquid Glass refresh, then the animation-robustness and density fixes that
   walking the shipped result exposed.

## What worked

- **One deliverable per version.** The single-change rule kept every release
  verifiable and every regression attributable. The two user-reported defects
  (0.1.22 coherence, 0.1.25 animation) were both found in versions that had
  stacked more than their share of change.
- **Harness-first verification, including negative controls.** Pre-fix binary
  reproduces the crash, post-fix survives identical input; bogus-UUID resume
  errors; phantom-agent filtering proven by planting the phantom. Every "it
  works" claim traces to a real execution, not an inspection.
- **Exploration as a first-class phase.** Recording the finding even when
  rejected (deferred amber state in 0.1.14 → shipped as 0.1.19) built a backlog
  that made later rounds cheap.
- **Crash reports as a product telemetry channel.** The 0.1.10 SIGTRAP was
  found by reading the OS's own crash logs, not by user report.

## What didn't

- **Log discipline decayed after the budget boundary.** Versions 0.1.23–0.1.27
  shipped (tags, releases, CI green) without their ITERATION-LOG rows; this
  close-out backfilled them from CHANGELOG and git history. The loop's most
  important artifact is the one that slipped first.
- **The budget boundary was ambiguous in practice.** "Stop at 0.1.21" collided
  with in-chat user requests; serving the user was correct, but the protocol
  should have been amended openly instead of silently overrunning.
- **Two rounds ended before their own bookkeeping.** The 0.1.20 run closed
  without deploy + log row (recovered by the next run); the design sketches sat
  untracked (and, until this close-out, contained mock names that violate the
  repo's no-proprietary-names rule — sanitized before committing).

## Lessons for the next loop

1. Make the log row part of the release commit, not a follow-up — a version is
   not shipped until its row exists.
2. Amend the protocol version when scope changes (user steering, budget
   extension) instead of improvising past it.
3. Poll-driven UIs and `.animation(value:)` do not mix; prefer stateless
   TimelineView from the start.
4. Generated design artifacts (sketches, screenshots) must pass the name-hygiene
   check at generation time, not at commit time — sanitize at the source.
5. Keep the negative control. The pre-fix-binary reproduction of the 0.1.14
  crash was the single most convincing verification in the loop.

## Product state at close

v0.1.27: four providers (Claude Code, Codex, Hermes, HTTP), attention-first
icon dashboard, keyboard-complete panel, per-row context menus, standalone
Preferences, check-for-updates against GitHub releases, amber needs-you across
all local sources, Liquid Glass visual language. Deployed, stable, CI green on
every release tag 0.1.12 → 0.1.27.

## Close-out verification (2026-11-30, this run)

The close-out rebuild from the v0.1.27 tag surfaced two final findings:

- **Deploy-stamp slip in the 0.1.27 round.** The deployed bundle was built
  22 seconds *before* the v0.1.27 commit, so `build-app.sh` (which derives the
  version from the latest tag) stamped it 0.1.26 while carrying 0.1.27 code.
  Fixed by this run: rebuilt from the tag, redeployed — bundle now honestly
  reads 0.1.27, process alive, no crash reports.
- **Idle CPU creeps with uptime — top open item for the next loop.** A fresh
  v0.1.27 build idles at 4.86% avg / 6.1% max over 60s (marginal pass of the
  <5% gate), but the 24-minute-old process it replaced measured a sustained
  ~30% idle CPU with no on-screen windows (panel closed; main thread busy in
  SwiftUI layout). Suspect: the 0.1.25 stateless TimelineView animations and/or
  the 0.1.26 material keeping a retired popover's render loop alive. Needs a
  monitored soak test (log idle CPU hourly over a day); if confirmed, gate
  TimelineView redraws on visibility.

## If iteration resumes

Open candidates carried from the log: source-specific submenus (claude session
dirs), a Preferences knob for the amber decay window, weekly auto update
checks, Sparkle-style delta updates (blocked on ad-hoc signing). A new protocol
version with a fresh budget (0.1.28+, or a 0.2 milestone for multi-agent
attention views) should be written before the next autonomous run — not
improvised mid-loop.
