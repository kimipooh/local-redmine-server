# Changelog

English · [日本語](CHANGELOG.ja.md)

## 1.2.0 - 2026-12-17

### Set up and schedule backups

- **Use Only on This Mac** creates a dedicated Data Folder beside the Local Environment Folder. Help opens in a separate, resizable window.
- Schedule periodic backups by interval or local time, daily or on selected days. The first interval starts when the app first confirms normal operation. The default can leave you without a backup for 24 hours. Choose **Back Up Now** after creation, import or restore to save immediately.
- Scheduled backups run only while the app is open and the regular site is running. A time-of-day schedule catches up only the latest missed time. Failed backups retry up to three times at five-minute intervals.

### Follow a backup or import

- **Backup and Restore** shows recent runs on this Mac, the next backup and unpublished generations. Check local save, service recovery and publication separately. **Check Integrity** or `redmine verify-generation` checks a specific copy before restore.
- Backup checks begin before Redmine pauses. Web access pauses during database and attachment capture. Compression, verification and publication normally follow resumption.
- Backups, publication, integrity checks and Hyper-V imports show the current step, elapsed time and results. Scroll for details while controls stay visible. Import suggests a site ID in the background and keeps any ID you enter.

### Quit and recover

- If a running site is missing from the registry or its ID now belongs to another installation, the app warns you, continues backing up other sites and asks before quitting.
- An interrupted single-Mac setup can resume with its own unchanged Data Folder. Backup intervals and retry delays use elapsed time across the app and CLI until the Mac restarts. A published backup still counts as successful if the app cannot save the next schedule’s starting time. Time asleep counts toward the interval. If a backup falls due during sleep, the app runs it once after the Mac wakes and the app confirms normal operation.
- Even if the Data Folder changes, you can stop verified local services. Cleanup stops if the app detects that the restore candidate’s database folder was replaced during verification.
- The app quits automatically when required backups, publication, recovery and cleanup succeed or there is nothing to back up and checks pass. If anything needs attention, review saved generations and next steps. You can cancel a backup or a Hyper-V inspection or import while quitting.
- If the Data Folder or its registry is missing, check and restore local generations on a stopped installation in the app or CLI. You can stop verified services when the registry is inaccessible. Read-only access still allows startup and local saves.
- After an interruption, startup checks stale service records. You can stop a LaunchAgent during retries. A verified database-only LaunchDaemon can keep MariaDB running after quit.
- The app and `redmine recover` check ownership records before cleaning up temporary work folders. Site details and `redmine status` identify remaining temporary data, including older folders requiring manual review.

## 1.1.0 - 2026-12-13

- Restoring a saved generation or importing one from Local Web Stack now shows each step, measured progress where available, elapsed time, and the result, including which step failed. After an interrupted restore, you can check the recovery result and current service status separately.
- Rewrote in-app help, the README and guides for first-time users. Five diagrams explain how it works, data and backups, backup and restore, moving to another Mac and LAN access. New guides cover [How it works](docs/en/architecture.md), [Move to another Mac](docs/en/another-mac.md) and [Troubleshooting](docs/en/troubleshooting.md).
- New sites install the latest stable Redmine in the supported series (7.0), verified against the official SHA-256.
- Check each site for a newer patch in the same series from site details or the CLI. Newer, unverified series are listed separately and cannot be selected.
- Try a patch on a separate test site restored from a verified backup. Review progress, the login page check, issue and attachment counts, or the stage and reason for failure. You can remove the test site afterward. The live site and backup stay unchanged.
- Fixed a startup failure when the app or CLI ran from a path such as `/tmp`. The supervisor check now uses the physical executable path so that `/tmp` and `/private/tmp` resolve to the same file.

## 1.0.0 - 2026-12-12

- New sites install the latest stable Redmine from redmine.org after SHA-256 verification. Site information and generation and full-site backups record the version and distribution SHA-256; restores use the recorded version.

- New installations use a 24-hour periodic backup interval. Existing settings carry forward.
- Backup retention can be set per site, with a default of seven generations. Existing settings carry forward.
- Retention cleanup runs only after a successful save, verification, and publication.
- Import and restore check supported SQL before replay. Backup rejects unsupported database objects and omits triggers, routines, and events from dumps.
- Generations that require a DB cipher key check decryption when encrypted values are present. Users can explicitly continue without a key.
- The app includes the full MIT license.
- The English and Japanese documentation now has a short README, task-based guides, new screenshots, and updated in-app help.

## 0.2.0 - 2026-12-11

- New backups go to `redmine-backups/<site ID>/` in the Data Folder. The app reads and restores verified generations in `db-dumps/.redmine/<site ID>/` in place. Retention applies only to the new folder.
- **Open Backup Folder** in **Save and restore** opens the site's current backup folder in Finder.
- Periodic and on-quit backups skip stopped sites. **Back Up Now** can temporarily start the database of a stopped site. After stopping a site, the app warns if changes may be unsaved.
- With one synthetic issue and one attachment, the observed interruption to web access was 15.9–16.8 seconds with changes and 15.7–16.3 seconds when reusing a generation (three trials each).
- Updated the English and Japanese READMEs, changelogs, and in-app help.

## 0.1.0 - 2026-12-11

The Redmine features were split from Local Web Stack 1.1.0 (build 5.1.20, commit `1d2dc80`).

- Local Redmine Server and its `localredmine` CLI use dedicated settings, roots, and service identifiers.
- The dashboard shows Redmine status, component versions, and site actions.
- Redmine assigns automatic ports from `39200–39999`.
- Quitting saves and verifies installed Redmine sites, reuses unchanged generations, and keeps the latest published generation locally. Running sites remain available after the app exits.
- The app runs scheduled backups while open, prunes shared archives while keeping lineage receipts, and lists verified restore generations with their time, type and location. On a synthetic site, capture paused web access for about 8 seconds and database writes for about 5 seconds. Pause time depends on the data. Check cloud sync separately after publication.
- Import a Local Web Stack 1.1.0 Redmine generation or Hyper-V export as a new site from the GUI or CLI.
- Shared archive retention checks the receipt and outer SHA-256 without repeatedly unpacking older generations.
