# Security Policy

## Reporting a vulnerability

Open a private security advisory on GitHub (Security → Advisories) or
contact the maintainer directly. Please do not open public issues for
vulnerabilities.

## Scope notes

Agents Widget reads local files (`~/.claude/sessions`, `~/.codex/sessions`,
`~/.hermes/profiles/*/state.db`) strictly read-only, and executes no code
from those sources. The optional HTTP data source is opt-in and carries
status counts only — no message content. If you find a path where the app
writes, executes, or exposes content it should not, that is a reportable
issue.
