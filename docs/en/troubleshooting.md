# Troubleshooting

[日本語](../ja/troubleshooting.md) · [README](../../README.md)

Start with the failed step and the site’s current status. **Service logs** shows recent supervisor, MariaDB, Puma and Apache messages. Look under `redmine/<site ID>/logs/` in the Local Environment Folder for service log files. Keep logs private.

## Setup and startup

- **Missing software**. Run **Check Required Software…**. If a package or module is missing, install the required Homebrew formula and check again. Confirm Ruby and Bundler versions.
- **Port in use**. Another process may already be listening. Compare the reported port with other running sites. Stop the conflicting service if you control it, or choose a free manual LAN port and restart if the conflict is on the LAN.
- **Redmine or MariaDB fails to start**. Find the first failing service in the logs. If MariaDB fails, check the 11.8 installation and disk space. If Puma fails after a Ruby change, check compatibility with the installed Redmine and gems. Starting alone does not reinstall gems.
- **After a power loss or forced quit**. Try **Start** first. Wait for any active request to finish. Refreshing status leaves the records intact. Start can recover incomplete records from earlier versions. During automatic startup, LaunchAgent and LaunchDaemon retry recovery about every five seconds for up to a minute. If recovery still fails, the job records the error and waits. Check the error and service logs. The app clears stale supervisor, database administration and temporary database records only after matching the data directory and confirming that the previous processes exited and the database files, socket, ports and administration interface are idle. If verification fails, close the administration window, stop the site and try again. If only the supervisor exited, choose **Stop**, then **Start**. Stop requires the services to match their launch records. If ownership remains uncertain, check **Service logs**, save other work and restart your Mac. Do not delete PID files or kill processes by PID.
- **LaunchAgent waiting after a startup error**. Resolve the cause, then choose **Recover Interrupted Restore** if shown. Otherwise choose **Stop**, then **Start**. If an unreadable failure or waiting record blocks recovery, have an administrator disable automatic startup for this site, restart the Mac and confirm the services have stopped. In `redmine/<id>/run/` in the Local Environment Folder, check `failed-agent.json` and `waiting-agent.json`. Move only the damaged files to a private folder for safekeeping and retry. Leave both files in place if shutdown is uncertain.
- **Retrying automatic startup**. During a LaunchAgent retry, click **Stop** to end the retries if the app can verify the job. Correct the startup error before restarting. A LaunchDaemon still requires the administrator procedure.
- **Only MariaDB is running under a LaunchDaemon**. If the app verifies the registered daemon and confirms that Web is stopped and the app does not need the DB, you can quit and leave MariaDB running. This mode skips automatic backups. If verification fails, check service status and logs. To remove the daemon, follow the administrator commands for that site.
- **Sign-in fails or Apache returns HTTP 503**. Periodic backups wait one minute after the app detects a fully running site. If a manual, periodic or quit backup shows **Paused for backup**, wait for Redmine to resume, then reload the page. If no backup is running or the error persists after resumption, check Puma and Apache in **Service logs**.
- **Out of space**. A compressed backup can expand considerably. Check free space on both the local and backup volumes. Free space outside the site and recovery folders before retrying.

## Data Folder warnings

If no folder has been set up, use the first-launch choices. For an existing installation, wait for sync, reconnect the original folder and check permissions and `sites.json`. Click **Reload**. Never create an empty replacement registry.

These actions apply to the app. When the folder exists but its registry is missing or unreadable, use **Check Integrity** in the app for local copies. The CLI’s `verify-generation` needs a readable registry in that case.

| Data Folder | What you see | Start | Stop | Check Integrity | Restore |
| --- | --- | --- | --- | --- | --- |
| Data Folder not found | Installed sites only | No | Yes | Local | Local only |
| No registry (sites.json missing) | Local backups | No | Yes | Local | Local only |
| Read access denied | Local backups and a permission warning | No | Yes | Local | No |
| Read-only | Normal details and a write warning | Yes | Yes | Yes | Yes¹ |
| Complete copy at the same path, matching registration | Mismatch warning | No | Yes | Yes | No |
| Registration unreadable or still syncing | Mismatch warning | No | Yes | No | No |
| Database name differs, creation ID matches | Mismatch warning | No | Yes | No | No |
| Creation ID differs or the site is absent from a readable registry | Registration error | No | Yes | No | No |

¹ Read-only access allows local saves and restores that need no registration change. “Read-only” appears if the app cannot write to the Data Folder or to the publication folder for any site. If only one site’s folder is affected, other sites can still publish. Registration needs write access to the Data Folder. Publication needs write access to the backup destination. Making only sites.json read-only does not prevent replacement of the registry or publication. Even if the Data Folder is replaced or registration changes, you can stop services verified against this Mac’s installation. Restore the original folder and registration before starting or saving. If the CLI reports an interrupted restore, recover it after checking the folder. If the site registration differs, a check can fail even when the button is visible.

Do not move, replace or re-download the Data Folder during backup, publication or restore. A cloud download or a complete copy at the same path can give the Data Folder a new identity. If the registration still matches, you can list sites and check individual backups. Choosing the same path again does not reconnect an existing installation. The affected site cannot start, save, publish, restore or recover an interrupted restore. Other sites already linked to the current folder can still run and save. If no installation matches, creating a site would change an unverified registry and is blocked.

Reconnect the original directory at the saved path if possible. If only a trusted copy remains, stop all sites and keep the old Local Environment Folder. Select a separate empty Local Environment Folder in Settings and quit. If prompted, review the backup results before choosing “Quit Without Saving…”. Reopen the app, choose the copied Data Folder and restore a verified published generation. Changes made since that backup and unpublished backups stay in the old environment.

Local restore requires a matching, installed site, confirmed shutdown of Web and DB, no pending recovery and a verified local archive. A receipt alone is insufficient. [Restore in the app or CLI](backup.md#when-the-data-folder-is-missing)

## Backup and restore

### If the app seems unresponsive during backup

- **Waiting to quit**. Check each site’s current step, measured progress and elapsed time. A large backup can take more than a minute. Wait or click **Cancel Backup** and allow time for recovery and cleanup. Do not force quit during a backup. The backup may continue if service recovery is unconfirmed. Check the final backup and publication results.
- **Receipts differ during republication**. The files in the Data Folder remain unchanged. Check the Data Folder registration and sync status, then run **Check Integrity** for that generation. Avoid restoring a copy with a different generation, size or SHA-256.
- **Backup failed**. Read **Cause**, **Service recovery** and **Next step**. If recovery failed, check service logs and site status first, even if the backup succeeded. Start the site if stopped. For a size or entry limit, compare the measurement with the limit and review what you are saving. For insufficient space, check free space on the Mac and destination.
- **The previous backup was interrupted**. The last save did not finish. After an unexpected exit, the app confirms that no save still holds the lock before marking an unfinished run as interrupted. Earlier good generations remain available. Check service status, start the site if needed and use **Back Up Now** to save again.

In **Show Details**, find the operation ID and time. Click **Open Log** to open the site’s `logs/operations.log`. Follow the same ID through the steps and any interruption, timeout, recovery or cleanup events. Check the onscreen details for the original error, which the log omits.

### Temporary data after an interruption

After an interruption, check the site status. If **Recover Interrupted Restore** appears, use it first. The app checks its records and automatically cleans up temporary data from backups, restores and integrity checks when operations finish or during recovery after an interruption. Do not modify, move or open the app’s temporary files or work folders during or after an operation. The app may delete a file even if another program has it open. A cleanup warning after a successful restore does not undo the restore.

Expand **Temporary data** in site details or the local backup list, or run `localredmine redmine status --site <id>`. Status only reports. The optional `temporaryData` list gives `path`, `logicalBytes` when measurable, `reason`, `message` and `nextAction`. The app hides folders locked by an operation. To recover an interrupted restore and retry cleanup, run `localredmine redmine recover --site <id>`, then check status again.

For `unmarked` folders from older versions, use **Show in Finder**. Examples include `dumps-staging/.redmine-restore-*`, `.work-save-*` and your own `/private/tmp/lrs-verify-*`. They may contain private SQL and attachments. Confirm the exact path, owner and that no backup, restore, check or temporary database is using it. Only then move that specific obsolete folder to the Trash. If unsure, leave it in place. Never delete by name alone, or remove `state/restore.json`, `backups/redmine/restore-*`, unpublished or retained generations.

### Schedule, generation and restore problems

- **Missed backup**. In **Settings → Periodic Backups**, check that backups are enabled and confirm the schedule. The first interval starts at the first confirmed normal run. Later intervals count from the last success. Check the next backup or reason for waiting in **Backup and Restore**. With the GUI and a regular site running, a time-of-day schedule catches up at most once, for the latest missed time.
- **Periodic backups for this site are paused.** If **Settings → Periodic Backups** says the app could not read or update the local backup state, check free disk space and read/write permissions for the Local Environment Folder and the site’s state files. After you fix the problem, scheduling resumes when the app next reads and updates the state successfully. Reopening the app also triggers a check. In the meantime, try **Back Up Now** and check the result.
- **Saved but unpublished**. Check the failed step in **Recent runs on this Mac**, then check Data Folder permissions and free space. On the original Mac, click **Publish to Data Folder** or run `localredmine redmine publish --site <id>`. After publication, wait for sync to finish before using the backup on another Mac.
- **No generation listed**. Open **Backup and Restore → Check Integrity** and check the **Needs review** row for that location. Check the selected Data Folder, `sites.json`, the site ID and both files with the same UUID. Finish copying or syncing, then click **Reload**. A new Mac initially offers only the latest generation of each branch.
- **Checksum mismatch**. An incomplete copy or damaged file may differ from its SHA-256 checksum, a value used to detect changes. Check whether the error names the backup or the Redmine download. Recopy the matching pair from a trusted source, choose another verified generation or retry the official download as appropriate. Never edit the receipt.
- **Restore seems slow**. Check the current step, measured counts and available space. Installing gems and loading a large database can take time without a percentage. Keep the app open and wait. Elapsed time alone cannot confirm progress.
- **Restore failed**. Check the failed step and recovery status at the top, then **Show Details** for times and the error summary. Use **Recover Interrupted Restore** if shown. Check the result and service status, then close the result to return to site details. If the switch succeeded but startup failed, check **Service logs**. Preserve the original backup and recovery files.
- **Missing attachment**. Check the issue’s last update time against the chosen generation. Try the file on the source site and check for a verification error. If the generation predates the upload or the file is damaged, find a verified backup containing it. Back up current changes before replacing data again.

## Browser connections

- **This Mac cannot connect**. A saved bookmark may point to an old port. Check that the site is running and responding, then use **Open Site**. If that fails, check Apache and Puma logs.
- **Only other devices fail**. Compare the current LAN URL with the next-start settings. Check the client’s address against the allowed range, restart after saving and try again. Check the Mac firewall, client local-network permission and Wi-Fi isolation if the devices cannot reach each other.

[Required software](setup.md#install-the-dependencies) · [Storage](architecture.md) · [Restore instructions](backup.md) · [Move to another Mac](another-mac.md) · [LAN access](lan.md)
