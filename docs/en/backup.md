# Backup and restore

[日本語](../ja/backup.md) · [README](../../README.md)

## Manual, periodic, and quit backups

- **Manual.** In the site’s **Save and restore** section, choose **Back Up Now**. A stopped site can be backed up with a temporary database process while its web port remains closed. Stopping the site leaves backups to these separate operations.
- **Periodic.** In **Settings → Periodic Backups**, check **Backup interval**. New setups start with periodic backups enabled at 24 hours. Existing settings carry forward. The first backup is due at least one minute after opening the app and after the interval since the last success has elapsed. Only running sites are eligible, and the timer ends when the GUI exits. **Save and restore** shows the last success, next scheduled backup, and any failure.
- **Quit.** Closing the window or choosing **Quit Local Redmine Server** backs up running sites and leaves them running. Stopped sites are skipped. The report shows save and publication results and gives retry, cancel, or quit-without-saving options on failure.

A running site may briefly stop responding while its data is captured, including when the app ultimately reuses a verified generation. The interruption depends on the dataset and machine load. Publication can continue after the web service resumes.

## Keep generations and open the destination

![Save and restore showing the retention stepper, Open Backup Folder, and Choose a generation to restore](../screenshots/backup-en.png)

Set **Generations to keep** in the site’s **Save and restore** section, or **Generations to keep (default)** under **Settings → Periodic Backups**. The range is 1–30. A site’s setting takes precedence, and the built-in default is 7. Existing settings carry forward. You can inspect a site’s effective value with `localredmine backup schedule show --site <id>`.

Cleanup runs after data has been saved, verified, and published successfully. Changing the setting alone leaves the generations in place. Protected generations, including branch tips and the current restore source, can keep the count above the setting.

New shared archives and their receipts are stored in `redmine-backups/<site ID>/` in the Data Folder. **Open Backup Folder** opens it in Finder and creates the folder when needed. Verified older generations in `db-dumps/.redmine/<site ID>/` remain available as **Legacy backup folder** and are outside retention cleanup. When both locations contain the same generation, the current destination takes precedence.

## Try a patch update on a test site

**Local Redmine Server 1.1.0 does not update the live site.** A trial lets you check a patch on a separate copy. To upgrade the live site, follow the [official Redmine upgrade procedure](https://www.redmine.org/projects/redmine/wiki/RedmineUpgrade) yourself or wait for an app release that supports it.

### Choose a backup and start

1. Select the source site and [check for Redmine updates](setup.md#check-for-redmine-updates). If a patch is available, click **Try Update on a Test Site**.

   ![Try Update on a Test Site in site details, illustrated with mock Redmine 7.0.999](../screenshots/update-candidate-en.png)

   This example uses mock version 7.0.999 for illustration. It is not a Redmine release.

2. Under **Verified backup**, choose a generation by its creation date and time. If the list is empty, use **Back Up Now** on the source site first. If the backup requires a key, click **Choose database cipher key file** and select the original key.
3. Check the proposed site ID, backup and candidate version. Click **Try Update on a Test Site** again to start.

   ![Verified backup picker with creation time and test site ID, illustrated with mock Redmine 7.0.999](../screenshots/trial-backup-en.png)

   The backup selection example uses mock version 7.0.999 for illustration.

### What happens during the trial

The app locks other management operations during the trial. Running sites keep serving requests. The source site and selected backup stay unchanged. The test site has a separate ID (usually `<id>-trial`, shortened or numbered if needed), database, DB user, attachment folder and ports. LAN access, periodic backups and quit backups are disabled for test sites. They do not contribute to shared backup history.

Site details show the following stages.

1. The app verifies a copy of the backup, creates the test site and restores the recorded Redmine version and data. If the backup lists plugins, the app names them and stops before creating the site.
2. It disables mail delivery, webhooks and repository auto-fetch. If the selected theme is missing from the official distribution, the test site uses the default theme and the app lists the excluded theme by name.
3. It downloads the candidate, verifies its SHA-256, checks the Ruby requirement, installs the patch and migrates the test database.
4. It starts the test site, checks that the login page returns HTTP 200, compares issue and attachment counts with the backup and verifies the attachment files.

### Review and remove the test site

**On success**, the test site’s details show the version, backup time, completed stage, counts and local URL. Choose **Open Test Site**, sign in with an account from the backup and check your usual workflows.

![Completed trial with counts, Open Test Site and Remove Test Site, illustrated with mock Redmine 7.0.999](../screenshots/trial-result-en.png)

This result illustrates a trial with mock version 7.0.999. It does not establish compatibility with any future release.

**On failure**, check the reported stage and reason. If the app already registered a test site, it stays stopped. Remove it and address the reported cause before trying again. The live site and backup are unchanged.

**To clean up**, select the test site on the Mac that ran the trial, click **Remove Test Site**, check the ID and confirm. This deletes the test site’s database, files and attachments.

### Run a trial from the CLI

Use the source ID for the first three commands. Choose a backup UUID from `trial-backups` by its `createdAt` time. By default, `try-update` finds the latest eligible patch. Use `--version <candidate>` to specify a patch and `--cipher-key-file <path>` if required. For removal, use the **test site ID** returned by the trial.

```sh
localredmine redmine check-updates --site <id>
localredmine redmine trial-backups --site <id>
localredmine redmine try-update --site <id> --generation <uuid>
localredmine site remove --id <test-id>
```

The optional `--archive` supplies the distribution for the version recorded in the backup. The app downloads the candidate separately. Use `--gem-cache` for a local gem cache.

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
