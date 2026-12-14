# Move to another Mac

[日本語](../ja/another-mac.md) · [README](../../README.md)

![Stop and save, transfer the Data Folder, then restore and start on the receiving Mac](../../Sources/LocalWebStack/Resources/en.lproj/diagram-another-mac.svg)

You are transferring backup files. Each Mac has its own running database. Changes made on both Macs create separate histories that the app cannot merge. For simultaneous use, connect to one site over the LAN.

## On the source Mac

1. Ask everyone to finish editing. Stop the site with **Stop Redmine “&lt;site name&gt;”**. End any database administration session. Wait until both Apache and Puma show as stopped.
2. Choose **Save and restore → Save to the Shared Folder**. Buttons and messages use “shared folder” for the Data Folder. Publication confirms that the app wrote and verified the copy in the Data Folder. Cloud sync may still be in progress. If unpublished, click **Publish** or run `localredmine redmine publish --site <id>` on the source Mac. Use **Open Backup Folder** to check the receipt and archive for that generation. Leave the site stopped and do not use it on the source Mac after handoff.
3. Copy the **entire Data Folder**, including `sites.json`, via an external drive, or use a sync service of your choice such as a cloud drive. Before restoring, wait for the copy or both ends of the sync to finish. Make sure both generation files are available locally. Never transfer or sync the Local Environment Folder.

## On the destination Mac

1. Install the app and required software. Check free space and have the original database cipher key ready if needed. Use a separate, unsynced Local Environment Folder.
2. Use **Choose Data Folder…** to select the transferred folder containing `sites.json`. Click **Reload** and select the existing site. Do not create an empty site.
3. Compare the date, ID and source Mac if shown. If the history has branches, check which branch has the intended changes. Open **Check Integrity**, select the received UUID and location (usually `shared`) and check the copy. Once it passes, close the result.
4. Choose **Restore on this Mac** beside the latest generation of the intended branch. Confirm and watch the restore steps.
5. After completion, click **Start** and **Open Site**. Sign in with an account from the backup. Compare projects, issues, users, settings and last update times. Download and open an attachment. Schedules and run history stay on the original Mac. Check **Settings → Periodic Backups** on the destination. Resume work on this Mac only.

[Install the app](setup.md) · [Restore and read progress](backup.md#restore-on-the-same-mac) · [Troubleshooting](troubleshooting.md) · [LAN access](lan.md)
