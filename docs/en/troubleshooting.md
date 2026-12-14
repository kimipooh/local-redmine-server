# Troubleshooting

[日本語](../ja/troubleshooting.md) · [README](../../README.md)

Start with the failed step and the site’s current status. **Service logs** shows recent supervisor, MariaDB, Puma and Apache messages. Look under `redmine/<site ID>/logs/` in the Local Environment Folder for service log files. Keep logs private.

## Setup and startup

- **Missing software**. Run **Check Required Software…**. If a package or module is missing, install the required Homebrew formula and check again. Confirm Ruby and Bundler versions.
- **Port in use**. Another process may already be listening. Compare the reported port with other running sites. Stop the conflicting service if you control it, or choose a free manual LAN port and restart if the conflict is on the LAN.
- **Redmine or MariaDB fails to start**. Find the first failing service in the logs. If MariaDB fails, check the 11.8 installation and disk space. If Puma fails after a Ruby change, check compatibility with the installed Redmine and gems. Starting alone does not reinstall gems.
- **HTTP 503 just after startup**. In testing, an overdue periodic backup started just after startup and briefly interrupted web access. The app now waits one minute after it detects a fully running site before starting a periodic backup. During capture, even for a manual backup, Puma pauses and Apache may return HTTP 503. Check that the backup has finished in **Save and restore**, then reload the page. If no backup is running or the error persists, check Puma and Apache in **Service logs**.
- **Out of space**. A compressed backup can expand considerably. Check free space on both the local and backup volumes. Free space outside the site and recovery folders before retrying.

## Backup and restore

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
