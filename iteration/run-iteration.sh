#!/bin/bash
# One autonomous iteration of agents-widget. Invoked by Hermes cron.
# Context: this script is called with the full product history available
# in the Hermes session it resumes.
set -euo pipefail
cd "$(dirname "$0")/.."

# Guard: never iterate on a dirty tree (previous run's leftovers)
if [ -n "$(git status --porcelain)" ]; then
  echo "dirty worktree — previous iteration left uncommitted changes; aborting" >&2
  exit 1
fi

# The actual iteration is performed by the Hermes agent (exploration,
# implementation, verification, release). This script is the trigger and
# the safety rail, not the brain.
exec hermes chat --resume YOUR_SESSION_ID -q "$(cat <<'PROMPT'
[AUTONOMOUS ITERATION] Agents Widget loop run. Follow ~/dev/agents-widget/iteration/PROTOCOL.md strictly:
1) Read ITERATION-LOG.md to see which version is next (start at 0.1.12, stop after 0.1.21).
2) EXPLORE first (15 min budget): walk the product from the user's chair, mine one insight; record it.
3) Implement ONE key deliverable (feature or visual upgrade).
4) Verify: cold build zero warnings, deploy, runtime check, push, tag, release, CI green.
5) Append a row to ITERATION-LOG.md and commit it.
6) If blocked: revert, log the failure, end cleanly. Never leave main broken.
You are the owner — decide, don't ask. Report one paragraph at the end.
PROMPT
)"
