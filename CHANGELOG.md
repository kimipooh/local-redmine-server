# Changelog

English · [日本語](CHANGELOG.ja.md)

## 1.2.0 - Unreleased

- Choose **Use Only on This Mac** to create a dedicated Data Folder beside the Local Environment Folder. If the Data Folder or its registry is missing, you can check local backups and restore a stopped installation. Permission and registration errors are shown separately.
- You can stop a running site when its local identity is verified and the registry is unavailable. A read-only Data Folder still allows startup and local backups.
- Progress and actions stay visible at 800 × 520 while details scroll. Help opens in a resizable window. The app distinguishes local saves, publication to the Data Folder and cloud sync.
- The app quits without a confirmation dialog once all required backups, publication, service recovery and cleanup have succeeded. It reports unverified service states and shows saved generations and next steps if anything needs attention. The quit log records why sites were skipped.
- After a stop failure, **Retry** backs up running sites again unless you chose **Quit Without Saving**. If checks fail before services pause, you can confirm that you want to skip the backup. If publication and service recovery succeeded and only workspace cleanup failed, you can quit anyway.
- A verified database-only LaunchDaemon keeps MariaDB running when the app quits. **Stop** is available while a LaunchAgent retries automatic startup. Before sending a signal, the app checks the PID, process start time and executable. macOS can still reuse a PID between the check and the signal.
- The first periodic backup now uses the first confirmed normal run after creation, import or restore. Interval backups wait one full interval. Time-of-day backups skip earlier slots. You can also choose **Back Up Now** on completion.
- Running sites now check backup tools and Rails settings before pausing Redmine. If the configuration inputs change, the backup reads the settings again while paused. The app checks for a response more frequently on resume.
- After an interruption, the app and `redmine recover` remove verified, unused temporary data from restores, integrity checks and backups. Site details and `redmine status` show remaining folders and their sizes by site, including folders from earlier versions. Site details hide folders still in use.
- Start and automatic startup check that the previous services have exited before clearing stale records, including records from earlier versions. Interrupted imports can recover their own temporary database on retry or discard.
- Quit and periodic backups skip sites confirmed stopped, even after an interrupted restore. The restore record stays in place. Quit still reports a failure if it cannot confirm that a managed database has stopped.
- LaunchAgent and LaunchDaemon retry recovery for about a minute before recording the error and waiting. After you resolve the cause, **Stop** and **Recover interrupted restore** now work even when records refer to the waiting LaunchAgent itself.
- Fixed manual backup after interruption and local restore from the CLI when the Data Folder is missing. Cancellation after the shared receipt is in place now lets verification finish.
- You can cancel waits for publication and cleanup in the shared folder. After choosing **Quit Without Saving…**, you can cancel quitting until service shutdown starts.
- Recent runs and periodic backup warnings follow execution order even if the clock moves back. Only missing runs recovered after an interruption are inserted by time.

- When only a local receipt remains, republication checks the registered destination, generation, size, SHA-256 and archive format. Recovery now checks stale supervisor and database records and places interrupted backups in chronological order.
- Quit shows what a backup is waiting for and lets you cancel the wait or a Hyper-V inspection or import. Recovery warnings no longer imply early backup success. Quit errors after skipping a backup show the current failure.

- Schedule periodic backups at a fixed local time every day or on selected days. A 24-hour interval still counts from the last success. Version 1.1.0 treats a time-of-day schedule as a 24-hour interval.
- While the GUI app and a regular site are running, time-of-day backups catch up only the latest missed time. Failed backups, including preflight failures, retry up to three times at five-minute intervals. The retry count and deadline survive a restart. A newer scheduled time takes priority.
- **Save and restore** shows recent runs on this Mac, the last attempt, the last successful local save and publication, unpublished generations and the date, weekday and time of the next backup or the reason for waiting. The site list flags failed or interrupted periodic backups.
- Check one generation at a specific location with **Check Integrity** in **Save and restore** or `redmine verify-generation` in the CLI. You can check copies missing from the restore list without changing the site. If temporary files cannot be removed, the check fails and the CLI exits with code 1.
- Both periodic schedules wait 60 seconds after the app detects a fully running site. Web access, including sign-in, now pauses only for the database dump and attachment capture. Compression, verification and publication normally follow resumption. Capture can take longer if the volume cannot clone attachments.
- Manual, periodic and quit backups, publication, integrity checks and Hyper-V imports show steps, elapsed time, measured progress where available and results. **Cancel Backup** is available while quitting, including while waiting for a periodic backup.
- Check local save, service recovery and shared folder publication separately. Failure messages and recent runs give cause-specific instructions, with recovery first if it also failed. Match the operation ID in **Show Details** to the site’s `logs/operations.log`.
- After an unexpected exit, the app marks unfinished backups as interrupted once it confirms that no save holds the lock. Earlier good generations remain available.
- Start checks for stale service records after a power loss. Stop can shut down verified services that outlived their supervisor. The next backup removes verified temporary folders from interrupted saves. Run history now records recovery immediately, and diagnostics identify database dump failures and the time of the quit request.
- Site ID suggestions for saved generations and Hyper-V folders now load in the background. Changing the selection discards earlier suggestions and errors, and typing an ID preserves it.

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
