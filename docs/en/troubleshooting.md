# Troubleshooting

[日本語](../ja/troubleshooting.md) · [README](../../README.md)

Start with the failed step and the site’s current status. **Service logs** shows recent supervisor, MariaDB, Puma and Apache messages. Look under `redmine/<site ID>/logs/` in the Local Environment Folder for service log files. Keep logs private.

## Setup and startup

- **Missing software**. Run **Check Required Software…**. If a package or module is missing, install the required Homebrew formula and check again. Confirm Ruby and Bundler versions.
- **Port in use**. Another process may already be listening. Compare the reported port with other running sites. Stop the conflicting service if you control it, or choose a free manual LAN port and restart if the conflict is on the LAN.
- **Redmine or MariaDB fails to start**. Find the first failing service in the logs. If MariaDB fails, check the 11.8 installation and disk space. If Puma fails after a Ruby change, check compatibility with the installed Redmine and gems. Starting alone does not reinstall gems.
- **After a power loss or forced quit**. Try **Start** first. Wait for any active request to finish. Refreshing status leaves the records intact. Start can recover incomplete records from earlier versions. During automatic startup, LaunchAgent and LaunchDaemon retry recovery about every five seconds for up to a minute. If recovery still fails, the job records the error and waits. Check the error and service logs. The app clears stale supervisor, database administration and temporary database records only after matching the data directory and confirming that the previous processes exited and the database files, socket, ports and administration interface are idle. If verification fails, close the administration window, stop the site and try again. If only the supervisor exited, choose **Stop**, then **Start**. Stop requires the services to match their launch records. If ownership remains uncertain, check **Service logs**, save other work and restart your Mac. Do not delete PID files or kill processes by PID.
- **LaunchAgent waiting after a startup error**. Resolve the cause, then choose **Recover interrupted restore** if shown. Otherwise choose **Stop**, then **Start**. If an unreadable failure or waiting record blocks recovery, have an administrator disable automatic startup for this site, restart the Mac and confirm the services have stopped. In `redmine/<id>/run/` in the Local Environment Folder, check `failed-agent.json` and `waiting-agent.json`. Move only the damaged files to a private folder for safekeeping and retry. Leave both files in place if shutdown is uncertain.
- **LaunchDaemon started only the database**. Have an administrator run the removal commands for this site’s LaunchDaemon. Choose **Stop**, then **Start** and verify that the website responds. To resume operation after logout, stop the site again and run the LaunchDaemon installation commands.
- **Sign-in fails or Apache returns HTTP 503**. Periodic backups wait one minute after the app detects a fully running site. If a manual, periodic or quit backup shows **Paused for backup**, wait for Redmine to resume, then reload the page. If no backup is running or the error persists after resumption, check Puma and Apache in **Service logs**.
- **Out of space**. A compressed backup can expand considerably. Check free space on both the local and backup volumes. Free space outside the site and recovery folders before retrying.

## Backup and restore

### If the app seems unresponsive during backup

- **Waiting to quit**. Check each site’s current step, measured progress and elapsed time. A large backup can take more than a minute. Wait or click **Cancel Backup** and allow time for recovery and cleanup. Do not force quit during a backup. The backup may continue if service recovery is unconfirmed. Check the final backup and publication results.
- **Receipts differ during republication**. The shared files remain unchanged. Check the Data Folder registration and sync status, then run **Check Integrity** for that generation. Avoid restoring a copy with a different generation, size or SHA-256.
- **Backup failed**. Read **Cause**, **Service recovery** and **Next step**. If recovery failed, check service logs and site status first, even if the backup succeeded. Start the site if stopped. For a size or entry limit, compare the measurement with the limit and review what you are saving. For insufficient space, check free space on the Mac and destination.
- **The previous backup was interrupted**. The last save did not finish. After an unexpected exit, the app confirms that no save still holds the lock before marking an unfinished run as interrupted. Earlier good generations remain available. Check service status, start the site if needed and use **Back Up Now** to save again.

In **Show Details**, find the operation ID and time. Click **Open Log** to open the site’s `logs/operations.log`. Follow the same ID through the steps and any interruption, timeout, recovery or cleanup events. Check the onscreen details for the original error, which the log omits.

The next backup removes only temporary folders it can verify came from a save on this site. Older unmarked `.work-*` folders remain. In the log, `staleCleanup` means removal succeeded and `staleCleanupFailed` means verification or removal failed. For a quit backup, the time of `quitRequested` marks the start of the save. Check `quitRequestedAt` for the time the app received the quit request.

### Schedule, generation and restore problems

- **Missed backup**. In **Settings → Periodic Backups**, check that backups are enabled and confirm the schedule. A 24-hour interval counts from the last success. Check the next backup or reason for waiting in **Save and restore**. With the GUI and a regular site running, a time-of-day schedule catches up at most once, for the latest missed time.
- **Saved but unpublished**. Check the failed step in **Recent runs on this Mac**, then check shared folder permissions and free space. On the original Mac, click **Publish** or run `localredmine redmine publish --site <id>`. After publication, wait for sync to finish before using the backup on another Mac.
- **No generation listed**. Open **Save and restore → Check Integrity** and check the **Needs review** row for that location. Check the selected Data Folder, `sites.json`, the site ID and both files with the same UUID. Finish copying or syncing, then click **Reload**. A new Mac initially offers only the latest generation of each branch.
- **Checksum mismatch**. An incomplete copy or damaged file may differ from its SHA-256 checksum, a value used to detect changes. Check whether the error names the backup or the Redmine download. Recopy the matching pair from a trusted source, choose another verified generation or retry the official download as appropriate. Never edit the receipt.
- **Restore seems slow**. Check the current step, measured counts and available space. Installing gems and loading a large database can take time without a percentage. Keep the app open and wait. Elapsed time alone cannot confirm progress.
- **Restore failed**. Check the failed step and recovery status at the top, then **Show Details** for times and the error summary. Use **Recover interrupted restore** if shown. Check the result and service status, then close the result to return to site details. If the switch succeeded but startup failed, check **Service logs**. Preserve the original backup and recovery files.
- **Missing attachment**. Check the issue’s last update time against the chosen generation. Try the file on the source site and check for a verification error. If the generation predates the upload or the file is damaged, find a verified backup containing it. Back up current changes before replacing data again.

## Browser connections

- **This Mac cannot connect**. A saved bookmark may point to an old port. Check that the site is running and responding, then use **Open Site**. If that fails, check Apache and Puma logs.
- **Only other devices fail**. Compare the current LAN URL with the next-start settings. Check the client’s address against the allowed range, restart after saving and try again. Check the Mac firewall, client local-network permission and Wi-Fi isolation if the devices cannot reach each other.

[Required software](setup.md#install-the-dependencies) · [Storage](architecture.md) · [Restore instructions](backup.md) · [Move to another Mac](another-mac.md) · [LAN access](lan.md)
