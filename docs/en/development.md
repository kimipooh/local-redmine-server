# Build, test, and package

[日本語](../ja/development.md) · [README](../../README.md)

## Build and test

Use an Apple silicon Mac, Xcode or Command Line Tools with Swift 6, and Python 3.9 or later. Run from the source root. Use a build root outside synced storage. The wrappers default to `~/Library/Caches/LocalRedmineServer/build/`.

```sh
export LOCALREDMINE_BUILD_ROOT="$(mktemp -d /tmp/lrs-build.XXXXXXXX)"
export LOCALREDMINE_PREFERENCES_FILE="$LOCALREDMINE_BUILD_ROOT/test-preferences.json"
export LOCALREDMINE_SERVICE_TEST_DIR="$(mktemp -d /tmp/lrs.XXXXXX)"
export TMPDIR="$LOCALREDMINE_SERVICE_TEST_DIR"
umask 077
scripts/swiftpm.sh build
scripts/swiftpm.sh test --no-parallel
scripts/swiftpm.sh build -c release -debug-info-format none
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests/ReleaseScriptsTests
```

Swift service tests use local sockets and need a short temporary path. The Python suite inspects release binaries and must use the release build’s root. With a writable output directory in `LOCALREDMINE_SCREENSHOTS_DIR`, the Swift screenshot tests render both GUI languages and help, including the dark appearance of help.

Render the schedule, history, dashboard, integrity report, mock trial, operations and help with synthetic data. Inspect both languages, including light and dark help and all five diagrams. Check the fixed actions and scrollable details at 800 × 520. Copy only the guide PNGs to `docs/screenshots/`. For first launch and Add Site, use a disposable Redmine-only app with separate preferences and a sample folder name. Check every image for private paths, clipped text and overlap.

```sh
export LOCALREDMINE_SCREENSHOTS_DIR="$(mktemp -d /tmp/lrs-shots.XXXXXXXX)"
scripts/swiftpm.sh test --no-parallel --filter DashboardScreenshotsTests.testRenderBackupScreenshots
scripts/swiftpm.sh test --no-parallel --filter DashboardScreenshotsTests.testRenderOperationScreenshots
scripts/swiftpm.sh test --no-parallel --filter DashboardScreenshotsTests.testRenderHelpScreenshots
```

For the guide, frame the dashboard at 1040 × 755 and the Hyper-V progress view on its own at 660 × 575 to show all ten steps. In the app, scroll the step list to see the rest.

When testing recovery, interrupt only disposable operations. Compare `temporaryData` before and after `redmine recover`. Verify that unmarked folders and recovery data remain intact. Before signalling a process the app checks the PID, start time and executable. macOS can still reuse a PID between that check and the signal.

For GUI integration tests, use a disposable app, an empty Data Folder, and a short path for the Local Environment Folder. Launch with `open -n --env LOCALREDMINE_HOME=<runtime> --env LOCALREDMINE_PREFERENCES_FILE=<preferences> <app>`. Use unused ports. See [CLI and folders](setup.md#cli) and `scripts/verify-redmine.sh` for Redmine integration tests. Use the official Redmine archive and gems, or pass `--archive` and `--gem-cache` with compatible local inputs where supported.

### Verify a Redmine update trial

Use a fresh SwiftPM debug build and the isolated verifier. The verifier needs write access to `/Users/Shared` to create a private temporary directory (mode `0700`) for the runtime. This avoids the `/tmp` alias when checking attachment paths during backup. After shutdown, the verifier removes the runtime and keeps the command logs in the specified directory.

The verifier repackages the official Redmine 7.0.4 archive as mock 7.0.999 with a test migration. It checks automatic candidate selection, verifies that only the trial database records the migration, and tests rejection of an archive with a mismatched SHA-256. Only debug builds support the file-backed release fixture. Archive SHA-256 checks still run.

```sh
export LOCALREDMINE_BUILD_ROOT="$(mktemp -d /tmp/lrs-trial-build.XXXXXXXX)"
scripts/swiftpm.sh build -j 4
bin="$(scripts/swiftpm.sh build --show-bin-path)"
PYTHONDONTWRITEBYTECODE=1 python3 scripts/verify-redmine-trial.py "$bin/localredmine" "$LOCALREDMINE_BUILD_ROOT/trial-logs"
```

Pass `--archive <file>` and `--gem-cache <directory>` to use local inputs.

For screenshots, launch a disposable debug app with `LOCALREDMINE_SCREENSHOT_RELEASES` set to the folder containing the mock release list and SHA-256 file. This affects only **Check for Updates** and lets you open the backup picker. To show a completed trial, run the debug CLI trial with the fixture in the same isolated environment, then select its test site in the app. Use a release build and the official list for the actual update status. Identify mock versions in both the caption and alt text.

## Package and verify

```sh
scripts/package-app.sh --channel stable
scripts/verify-app-zip.sh "$LOCALREDMINE_BUILD_ROOT/dist/LocalRedmineServer-1.2.0-macos-arm64.zip"
```

The stable package is ad-hoc signed. The verifier extracts it and checks app identity, versions, arm64 executables, icon, license, signature integrity, and the English and Japanese resources. The verified ZIP stays in the build root’s `dist/`. Use `--output-dir` only within `dist/`. This changes only the build copy.

The packager also places the ZIP and its `<zip>.sha256` file in the repository according to the release metadata. Run `shasum -a 256 -c <zip>.sha256` in the destination directory, substituting the ZIP filename for `<zip>`.

- **Stable** — keep official artifacts directly in `releases/`. To change the build number without changing the version or ZIP name, pass `--build-revision N` and set `LOCALREDMINE_BUILD_REVISION=N` when running the verifier separately.
- **Verify** — use `--channel verify --verify-number N`. These artifacts go in `releases/tests/`. Never mix the two channels or attach verify artifacts to a GitHub Release.

Packaging stops if the ZIP or checksum already exists. Preserve both files and follow the maintainer’s instructions before replacing an official build.

If placement fails, the release is incomplete and the verified ZIP remains in `dist/`. Resolve the destination conflict without deleting earlier artifacts, then repackage with a new `--output-dir` under `dist/` — never run `place` manually on an unverified ZIP.

For isolated packaging tests, set `LOCALREDMINE_RELEASE_ROOT` to an absolute temporary directory outside the source tree. It replaces `releases/` for that run. Verify builds still go in its `tests/` subdirectory.

## Export a public candidate

Run the exporter from the source tree. Choose a new path outside synced storage and all Data Folders. Set `LOCALREDMINE_SHARED_ROOT` or `LOCALREDMINE_SYNC_ROOT` for custom folders.

```sh
scripts/export-public.sh /path/to/new-public-candidate
```

Review the JSON file lists and the content check. Move to the exported candidate, select a fresh build root, and repeat the build, tests, packaging, and ZIP verification there.

## Development tools

Anthropic’s Claude Code coordinated development and worked with OpenAI’s Codex on implementation, testing, and documentation, including the README. OpenAI’s ChatGPT helped refine the project requirements.
