# AGENTS.md

Shared rules for people and coding agents working in this repository.

## General

- Local Redmine Server is a macOS (Apple silicon) app and `localredmine` CLI written in Swift (SwiftPM), with Python scripts for release checks and verification.
- Keep changes minimal. Follow the existing structure and naming, and avoid unrelated refactoring.
- When behavior changes, update the English and Japanese README, CHANGELOG, and guides under `docs/` together.
- Keep help and guides in sync and reference the same diagrams in `Sources/LocalWebStack/Resources/{en,ja}.lproj/diagram-*.svg`. Update both languages together.
- Build and test as described in [docs/en/development.md](docs/en/development.md). Keep build roots outside synced storage.

## Redmine versions

- New sites install the latest stable release within the supported series from redmine.org and verify it against the official SHA-256. Do not pin a version for new sites.
- Restores use the Redmine version and distribution SHA-256 recorded when the backup was saved, not the latest release.
- Imports from older formats (Local Web Stack 1.1.0 saved generations and Hyper-V exports) keep the verified combination: Redmine 7.0.4 on the destination and source data compatible with 7.0.4. Change it only after verifying the new combination on a real system and updating both migration guides.

## Real-system tests

- Run them in an isolated environment: a disposable app, an empty data folder, a short local runtime path, a separate preferences file, and unused ports. Never touch real sites or data folders.
- Use synthetic data only.
- Afterwards, record what was run and the results (versions, commands, outcome), stop the services you started, and remove test data that is no longer needed.

## Release artifacts

- Keep official ZIPs and checksums directly in `releases/` and verify builds in `releases/tests/`. Never mix them or attach verify artifacts to a GitHub Release.
- Never delete earlier artifacts without the maintainer's instruction. Archive superseded official builds in `releases/superseded/<version>-<first 8 hex of SHA-256>/` using the ZIP's digest.

## Public candidates

- Create public candidates only with `scripts/export-public.sh`. It copies the files listed in `scripts/public-files.txt`; add new public files there.
- Public candidates must not contain personal paths, real data, internal logs, or credentials. Review the exporter's file lists and content check before using a candidate.
- Do not push, tag, or publish releases without an explicit instruction from the maintainer.

## Commits

- Commit with the maintainer's GitHub noreply address as both author and committer, as set in this repository's local Git config (`git config --local user.email`). Do not use a personal email address.
- Before pushing or publishing, check the author and committer of every outgoing commit, for example `git log --format='%h %an <%ae> | %cn <%ce>' origin/main..HEAD`.
