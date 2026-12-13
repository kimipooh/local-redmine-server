@AGENTS.md

## Claude Code workflow

Claude Code coordinates the work: it organizes requirements, splits tasks, and makes design decisions. It delegates implementation and verification to Codex, then reviews the resulting diff and test results before accepting a change.

Before committing, confirm that the author and committer use the GitHub noreply address from the repository's local Git config. Before a push, check both fields for every outgoing commit, as described in AGENTS.md.
