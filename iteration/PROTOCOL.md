# Agents Widget — Autonomous Iteration Protocol (v1)

## Loop

explore → pick ONE high-value item → implement → verify → release → record → repeat

## Rules

1. ONE key deliverable per version: a single feature OR a visual upgrade.
   No grab-bag releases.
2. Versioning: 0.1.x patch increments (0.1.12, 0.1.13, ...). Tag + release
   each version. CHANGELOG entry per version.
3. Exploration phase (mandatory, ~15 min budget): before each version,
   re-examine the product from the USER's chair — open the panel mentally,
   walk the full flow (icon → panel → click → notification), and mine one
   new insight from: real usage friction, upstream agent-tooling changes,
   Codex Micro-style interaction research, or the codebase's own TODOs.
   Record the exploration finding in ITERATION-LOG.md even if rejected.
4. Verify before shipping: cold build (rm -rf .build && swift build, zero
   warnings), deploy locally, runtime check (process alive, CPU < 5%,
   no crash reports), CI green after push. NEVER ship unverified.
5. Commit identity: wezchow / wezchow@users.noreply.github.com. English
   only in the repo. No proprietary names in code, docs, or screenshots.
6. If an iteration cannot complete (blocked, broken build), revert the
   working tree, log the failure in ITERATION-LOG.md, and end that run
   cleanly — never leave main broken.
7. Version budget: 10 versions (0.1.12 → 0.1.21). After the 10th, stop
   and write a retrospective.

## Delivery checklist (every version)

- [ ] Exploration finding recorded
- [ ] One key change implemented
- [ ] Cold build zero warnings
- [ ] Deployed + runtime verified (CPU/no-crash/feature works)
- [ ] CHANGELOG + tag + GitHub release
- [ ] CI green
- [ ] ITERATION-LOG.md updated (what/explored/verified/next-idea)
