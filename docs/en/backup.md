# Backup and restore

[日本語](../ja/backup.md) · [README](../../README.md)

## Manual, periodic, and quit backups

- **Manual.** In the site’s **Save and restore** section, choose **Back Up Now**. A stopped site can be backed up with a temporary database process while its web port remains closed. Stopping the site leaves backups to these separate operations.
- **Periodic.** In **Settings → Periodic Backups**, check **Backup interval**. New setups start with periodic backups enabled at 24 hours. Existing settings carry forward. The first backup is due at least one minute after opening the app and after the interval since the last success has elapsed. Only running sites are eligible, and the timer ends when the GUI exits. **Save and restore** shows the last success, next scheduled backup, and any failure.
- **Quit.** Closing the window or choosing **Quit** backs up running sites and leaves them running. Stopped sites are skipped. The report shows save and publication results and gives retry, cancel, or quit-without-saving options on failure.

A running site may briefly stop responding while its data is captured, including when the app ultimately reuses a verified generation. The interruption depends on the dataset and machine load. Publication can continue after the web service resumes.

## Keep generations and open the destination

![Save and restore showing the retention stepper, Open Backup Folder, and Choose a generation to restore](../screenshots/backup-en.png)

Set **Generations to keep** in the site’s **Save and restore** section, or **Generations to keep (default)** under **Settings → Periodic Backups**. The range is 1–30. A site’s setting takes precedence, and the built-in default is 7. Existing settings carry forward. You can inspect a site’s effective value with `localredmine backup schedule show --site <id>`.

Cleanup runs after data has been saved, verified, and published successfully. Changing the setting alone leaves the generations in place. Protected generations, including branch tips and the current restore source, can keep the count above the setting.

New shared archives and their receipts are stored in `redmine-backups/<site ID>/` in the Data Folder. **Open Backup Folder** opens it in Finder and creates the folder when needed. Verified older generations in `db-dumps/.redmine/<site ID>/` remain available as **Legacy backup folder** and are outside retention cleanup. When both locations contain the same generation, the current destination takes precedence.

## Try a patch update on a test site

In site details, choose **Check for Updates**. When a compatible patch appears, choose **Try Update on a Test Site** and select a verified generation backup by its creation date and time. Review the candidate version and test site ID before starting. If the backup needs a database cipher key, select its original key file.

The app verifies a private copy of the selected backup and restores it at the recorded Redmine version. It verifies the candidate’s SHA-256 and Ruby requirement before installing it and migrating the test database. The test site has its own ID, MariaDB database and account, attachment storage, and ports. The source site's services, files, settings, and backup history stay as they were. The selected backup files are read-only throughout the trial.

LAN publishing is unavailable for test sites. The app disables mail delivery, webhooks, and repository auto-fetch and checks those settings before opening the site. If plugins are recorded in the backup, the app lists them and stops before creating the test site. Generation backups contain data, so a selected theme missing from the official distribution is reset and reported by name.

When the trial completes, open the displayed local URL and sign in with an account from the backup. The app reports whether the login page responded and how many issues and verified attachments it found. On failure, it reports the stage and reason. A test site already registered remains available for removal, with its services stopped. Test sites are excluded from periodic and quit-time backups and shared backup history.

Use **Remove Test Site** in the test site's details on the Mac that ran the trial to remove its database and files. Applying the update to the source site is a separate operation.

```sh
localredmine redmine check-updates --site <id>
localredmine redmine trial-backups --site <id>
localredmine redmine try-update --site <id> --generation <uuid> --version <candidate>
localredmine site remove --id <test-id>
```

## Restore on the same Mac

Site information, generation backups, and full-site backups record the Redmine version and distribution SHA-256. Restores on the same or another Mac use the version recorded in the backup, not the latest release. In version 1.0.0, restores using an official distribution were verified on a real system with 7.0.4; other versions were not verified on a real system. Older 7.0.4 backups without a recorded SHA-256 can also be restored. For other versions, restore downloads that version's official distribution and verifies it against both the official SHA-256 and the recorded SHA-256, so an internet connection is required. A full-site restore to the same site also restores customizations such as `config/settings.yml`, regardless of version.

In **Save and restore → Choose a generation to restore**, choose a verified local or shared generation and click **Restore**. Before replacing a site, review the confirmation. The app keeps the current database, attachments, secrets, and application in a local recovery folder and reports its location. LAN access is disabled on the restored site. If an interruption leaves a pending operation, use the recovery action in the site details.

## Restore on another Mac

1. Stop the site on the source Mac, then choose **Save to the Shared Folder** in **Save and restore**.
2. Check the save result and let the sync client finish uploading the archive and receipt. Check that both files have downloaded on the receiving Mac.
3. Select the same Data Folder and site on the receiving Mac. Click **Reload**, select the verified generation, and choose **Restore on this Mac**. Start the site and check the data before using it. Continue using the site on the receiving Mac after the handoff.

To import into a new registration from another format, see [Migration](migration.md).

## Generations that require a cipher key

Choose **Choose database cipher key file** in the restore sheet if the generation requires its original DB cipher key. Use an owner-only regular file (mode `0600`, at most 4 KiB) containing the original key. When encrypted values exist, the app verifies that it can decrypt at least one supported value before switching databases. When there are none to compare, it reports that it could not verify the supplied key.

Without the key, choose **Continue without a key** and confirm **Restore without a key?**. Review the reported number of encrypted values that will become unavailable. These can include authentication source passwords, repository passwords, and two-factor authentication data. The CLI equivalent is `localredmine redmine restore --site <id> --generation <uuid>` with `--cipher-key-file <file>` or `--without-cipher-key`.

## SQL accepted for import and restore

The app checks SQL before replay. Supported dumps use standard InnoDB table definitions, literal inserts, and the expected table operations, session settings, and transaction order. The app rejects triggers, procedures, functions, events, views, definers, account or privilege changes, global settings, cross-schema names, file import or export, client commands, and executable comments outside the supported dump format. Diagnostics identify the statement type and line. Saved generations require a MariaDB client with `--sandbox` for replay.

Backups reject unsupported DB objects and preserve earlier verified generations when a save fails. The current dump skips triggers and excludes routines and events. See the [Hyper-V requirements](migration.md#hyper-v-export) for its source-schema header.
