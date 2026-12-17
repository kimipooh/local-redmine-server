# Backup and restore

[日本語](../ja/backup.md) · [README](../../README.md)

A generation is a saved point in the site’s history. It includes a database export, attachments, selected settings and metadata. Restrict access to backups because they contain issue data and attachments. See [what gets saved and rebuilt](architecture.md).

![Choose a generation to restore, or select a copy by location to check its integrity.](../../Sources/LocalWebStack/Resources/en.lproj/diagram-backup-restore.svg)

## Manual, periodic, and quit backups

- **Manual**. In **Backup and Restore**, click **Back Up Now** before a change you may want to undo. A stopped site can use a temporary database process. Unchanged data may reuse a verified generation.
- **Periodic**. Choose a schedule in Settings → Periodic Backups and click Apply Schedule. Check the last result and next backup for each site in Backup and Restore.
- **On quit**. Closing the window or choosing **Quit Local Redmine Server** triggers a separate backup even with periodic backups off. Both automatic modes cover running regular sites only. They skip stopped sites, database-only operation and test sites. If saving fails on quit, retry or cancel quitting to investigate before leaving without a backup.

### Backup progress and web access

Select the site to follow a manual or periodic backup. On quit, the app saves one site at a time. Look for the step marked **In progress** and check the elapsed time. The overall bar counts completed steps. Steps vary in duration, so the bar cannot predict the time remaining. The bar for the current step shows how much work is done when the total is known.

- **Manual, periodic and quit backups**. Checking before saving → Pausing Redmine → Saving the database → Collecting attachments → Resuming Redmine → Creating backup files → Verifying the backup → Publishing to the Data Folder → Cleaning up. Stopped sites skip the pause and resume steps. Reusing a generation also skips any unnecessary steps.
- **Publish to Data Folder**. Checking before saving → Publishing to the Data Folder.
- **Check Integrity**. Checking registration and receipt → Checking the backup file → Unpacking the backup → Checking the data → Cleaning up. Review the report for checks performed and checks still outstanding.

![Step 7 of a manual backup. Redmine has resumed and the app has verified 28 MB of 90 MB.](../screenshots/backup-progress-en.png)

**If you cannot sign in, wait for Redmine to resume.** On a running site, the app checks backup tools and Rails settings before pausing Puma for the database dump and attachment capture. If settings change, it checks them again during the pause. During **Paused for backup**, Redmine cannot handle requests, including sign-ins, on this Mac or over the LAN. You may see HTTP 503. Once **Resuming after backup** ends and the site is running, you can use it again.

Normally the app clones the attachments, then compresses, verifies and publishes the backup after Redmine resumes. On a volume that cannot clone the files, the app creates the attachment archive during capture. This can extend the pause. Its duration depends on the data and the environment.

### While waiting to quit

Closing the window starts the quit process. The app quits without a dialog when required backups, publication, service recovery and cleanup succeed, or when there are no eligible sites and all checks pass. If the app cannot verify a service state, it asks you to review it. If a running site is missing from the registry or its ID now belongs to another installation, the app warns you, continues backing up other sites and asks before quitting. If the app confirms that the affected site is stopped, it skips the quit backup and keeps the dashboard warning. Running Redmine sites can stay online.

**Do not force quit.** Follow the current step and scroll for details. Use **Cancel Backup** to stop a backup or cancel a wait, including a wait for a periodic backup. Allow recovery and cleanup to finish.

If prompted, check each saved generation, publication and service status. Use **Open Logs** to investigate. Choose **Retry** to try again or **Cancel Quit** to return to the app. If offered, **Quit Without Saving…** skips the backup after confirmation. **Quit Anyway** is for a published backup with a remaining service recovery or workspace cleanup problem. Resolve that problem before relying on the site. If shutdown checks fail, you cannot skip them.

If you quit during a Hyper-V inspection or import, wait for it to finish or choose **Cancel inspection or import**. The quit backup follows. Inspection alone creates no import record. Cancelling before registration removes the temporary site and its import record. If the import fails after a record is created, the record remains for retry or discard. If cleanup fails, the record and part of the temporary site may remain. Check the error, resolve the cause and retry or discard the import. Leave the source folder intact.

You can cancel while waiting for publication or cleanup to finish in the Data Folder. After choosing **Quit Without Saving…**, use **Cancel Quit** to return to the app while it waits for a lock. Once service shutdown begins, wait for it to finish.

![Quit backup creating backup files, with the step list and Cancel Backup button visible](../screenshots/backup-quit-en.png)

### Schedule periodic backups

**Need a backup now?** Choose **Back Up Now** on completion or in **Backup and Restore**. Until the first scheduled backup, you may have no backup for a full interval (24 hours by default).

In **Settings → Periodic Backups**, select **Enable periodic backups**, choose a schedule and click **Apply Schedule**. The default is enabled. Keep the app open and the regular site running. If either is closed or stopped, the wait can be longer.

**Backup interval** starts when the app first confirms normal operation after creation, import or restore. For example, if it first confirms this at 10:00 on Monday, the first 24-hour backup is due at 10:00 on Tuesday. Restarting the app keeps that starting time. Later intervals count from the last successful backup. While the app is open, changing the Mac’s clock does not shorten or extend the interval or the retry delay. Time asleep counts toward the interval. If a backup falls due during sleep, the app runs it once after the Mac wakes and the app confirms normal operation. Choose 30 minutes or 1, 3, 6, 12 or 24 hours. Custom CLI intervals are preserved.

**Time of day** uses the next selected local time after the first confirmation. Earlier times are skipped. Choose one time (HH:mm) every day or on selected days. At 02:00 daily, a late backup does not shift tomorrow’s 02:00 backup. If the clock skips that time, the first valid time afterward applies. If it repeats, only the first occurrence counts.

Both schedules require the GUI to be open and a regular site to be fully running. Closing the window or quitting the app stops periodic backups. The supervisor or a LaunchAgent can keep the site running. Sites managed by a LaunchAgent stop at logout.

After the app detects full operation, it waits one minute before starting any periodic backup, including one already due. Stopped sites, database-only operation and test sites are excluded. Choose a quiet time for backups.

After sleep or a restart, a time-of-day schedule catches up at most once, for the latest missed time. It skips times before activation, while disabled, before the app first saw the site in this mode or before a restore. A successful backup that began capturing data at or after the scheduled time counts, including a manual or quit backup. Publication must also succeed when configured. If the Mac’s clock moves back, the app warns you and ignores future backup timestamps when checking for an equivalent save. The app keeps ignoring those timestamps even after the clock catches up. Only a new successful backup counts. When a scheduled backup starts after the clock is corrected, the app discards attempts recorded for a date still in the future, allowing up to four fresh attempts when that date arrives.

If a scheduled backup already succeeded on a future date, the app skips scheduled backups through that date even after you correct the clock. To restart sooner, turn off periodic backups and click “Apply Schedule”. Then turn them back on and click “Apply Schedule” again. The next selected time starts the new schedule.

For time-of-day backups, each scheduled time allows four attempts, including the first. A failed preflight check counts as an attempt. If another operation holds the lock, the app waits without using an attempt. After a failure, the app waits five minutes before retrying. The count and retry time survive a restart. A new scheduled time takes priority immediately.

Interval backups also retry up to three times at five-minute intervals, then return to the configured interval. While a retry is pending, site details show the retry number and next time.

For weekday backups at 02:00, choose **Time of day**, enter `02:00`, choose **Selected days**, check Monday through Friday and click **Apply Schedule**.

![Periodic Backups with Monday through Friday selected at 02:00 and the next scheduled backup](../screenshots/schedule-en.png)

In the CLI, use one of these commands. The first schedules daily backups and the second schedules weekdays.

```sh
localredmine backup schedule set --at 02:00
localredmine backup schedule set --at 02:00 --days mon,tue,wed,thu,fri
```

With `--at`, omitting `--days` means daily (`--days daily`). Use `--days` only with `--at`. Separate day names (`mon` through `sun`) with commas. Add `--enabled true` if backups were disabled. Run `localredmine backup schedule show` to check the settings and the next time for an enabled time-of-day schedule.

To return to a 24-hour interval, run `localredmine backup schedule set --interval-seconds 86400`. You cannot combine it with `--at`. Version 1.1.0 reads a time-of-day schedule as a 24-hour interval and preserves the enabled setting.

### Check backup results

**Check the local save, service recovery and publication separately.** Once capture succeeds, saving and publication continue even if the app cannot confirm that Redmine has resumed. Even after a successful backup, confirm the site is available. A failed publication can still leave a valid local save.

On failure, read **Cause**, **Service recovery** and **Next step**. If recovery also failed, check the service logs and site status first. Start Redmine if stopped, then address the backup problem. Use **Show Details** for the operation ID, step times and any error or cleanup information. Click **Open Log** and look for the same ID.

![Periodic backup with insufficient space and failed recovery. The next step lists service checks before freeing disk space.](../screenshots/backup-failure-en.png)

In **Backup and Restore**, check the last attempt, last successful local save and last successful publication separately. Reusing a verified generation counts as a local save. Publication confirms that the Data Folder contains a verified copy. Cloud sync to another Mac may still be in progress. A failed step leaves its previous success time intact. Earlier versions have no attempt time.

The app shows the date, weekday and time of the next backup or explains why the site is excluded or waiting. A warning in the site list flags a failed or interrupted periodic backup, even after a restart. Select the site and check the failed step in **Backup and Restore**. If generations are unpublished, check Data Folder access and free space, then click **Publish to Data Folder** or run `localredmine redmine publish --site <id>` on the original Mac. Publishing alone leaves the backup interval unchanged.

Expand **Recent runs on this Mac** for the trigger, start time, duration, result, short generation ID, source Mac, compressed size and whether the generation was new or reused. A missing source name appears as Unknown. Each site keeps up to 50 entries (128 KiB) locally. Removing old entries leaves saved generations, last success times and scheduling state intact. The app preserves a damaged history file before starting a new one.

![Backup and Restore showing the last attempt, save and publication times, an unpublished generation and expanded recent runs](../screenshots/backup-en.png)

If you see **The previous backup was interrupted**, follow the [recovery checks](troubleshooting.md#if-the-app-seems-unresponsive-during-backup). See [what the site records](architecture.md) in `logs/operations.log`.

## Keep generations and open the destination

**Open Backup Folder** opens `redmine-backups/<site ID>/` in Finder. Publication means the app has written and verified the generation in the Data Folder. A pending local save is still on this Mac. **Change…** under **Periodic Backups** selects the Data Folder for registrations and backups together. This setting applies to all sites and does not move existing backups. The app refuses to switch while the old folder exists or local site workspaces remain. To use a different Data Folder, choose a separate Local Environment Folder in Settings and reopen the app.

**Generations to keep** overrides the default of 7 for a site (range 1–30). After a successful save, verification and publication, cleanup removes the oldest eligible archives in the Data Folder first. Changing the number alone deletes nothing. The latest generation in each branch, the restore source and pending saves are protected, so more may remain.

Set the default in **Settings → Periodic Backups → Generations to keep (default)**. Check the effective value with `localredmine backup schedule show --site <id>`.

Verified older generations in `db-dumps/.redmine/<site ID>/` remain available as **Legacy backup folder** and are outside retention cleanup. When both locations contain the same generation, the current destination takes precedence.

## Check a copy before restoring

In **Backup and Restore → Check Integrity**, match the generation UUID and location, then click **Check Integrity** on that row. **Needs review** includes copies missing from the restore list. This screen offers no restore or publication actions. The check never switches to another copy with the same UUID.

- `pending` is an unpublished save on this Mac. `retained` is a local copy kept after publication.
- `shared` is in `redmine-backups/<site ID>/` in the Data Folder. `legacy` is in the older `db-dumps/.redmine/<site ID>/` location.

For regular v1 generations, the check covers the receipt and cleanup marker, archive size and SHA-256, compressed file structure, required files and configuration, and the content digest when recorded. It checks SQL syntax and order without executing SQL. Allow temporary disk space for copying and unpacking. You can cancel during the check. The site and backup history stay unchanged.

If the app cannot remove the temporary folder, verification fails (CLI exit code 1). Check the path in the warning for private data. The result lists completed and outstanding checks. Verification skips attachment references, row counts, cipher key validation and database replay. Passing does not guarantee a successful restore or a valid key. Restore verifies the data again. If the copy changed during verification, check whether a save or copy is still running before retrying.

![Passing integrity report for a generation in the Data Folder listing unchecked references, counts, cipher key and restore](../screenshots/integrity-en.png)

For the CLI, substitute your site ID, generation UUID and location.

```sh
localredmine redmine verify-generation --site tracker --generation 12345678-1234-4234-8234-123456789ABC --source shared --json
```

Exit codes are 0 for a pass, 1 for a failed, unavailable or cancelled check, and 2 for usage errors. Omit `--json` for text. Use `redmine import --check-only` for Hyper-V exports and `site-backup verify` for full-site .lws backups. The latter can update its receipt.

## Restore on the same Mac

Restore uses the Redmine version and distribution SHA-256 checksum recorded at backup time. For older 7.0.4 generations without a recorded checksum the app uses its known value. Other versions require internet access for official verification. Even 7.0.4 may need downloads for the distribution and gems.

### When the Data Folder is missing

If the Data Folder or `sites.json` is missing, you can restore a verified local generation to an installed regular site. Restore replaces the local database and attachments. Preserve any changes you need first. A publication receipt alone cannot restore data.

**In the app**, select the installed site and stop it. Confirm that Web and DB are stopped. If shown, complete **Recover Interrupted Restore** first. In **Backup and Restore**, compare the dates and IDs under “Saved Locally, Not Published” or “Published, Kept on This Mac”. Use **Check Integrity**, then **Restore** beside the generation you want. Confirm the replacement. Wait for the original folder and registration to return before starting the site.

**In the CLI**, use the same Local Environment Folder and follow these steps.

1. Check that the CLI uses the site’s Local Environment Folder. Run `localredmine redmine status --site <id>`, replacing `<id>` with the site ID. Under `localVerifiedGenerations`, check `createdAt` and copy the desired generation’s `id` (UUID).
2. Under `components`, check that `state` is `stopped` for `apache`, `puma` and `mariaDB`. Confirm that `services` is empty, `supervisorPID` is absent and `agentLoaded` is `false`. Stop here if you cannot confirm shutdown or find the desired generation.
3. Run `localredmine redmine restore --site <id> --generation <uuid>`, replacing `<uuid>` with the generation ID you copied.
4. If interrupted, run `localredmine redmine recover --site <id>`. Repeat the status command from step 1 and check that `restoreRecoveryRequired` is `false`.
5. Once the original Data Folder and registration are back, reload the site list, choose **Start**, sign in and check issues and attachments.

### Before you confirm

1. Finish editing and back up any changes you want to keep. Restore replaces the selected site’s local database and attachments with the saved versions. Later edits will be absent. The app retains the previous data locally for recovery and disables LAN access on the restored site.
2. Allow free space for the archive copy, unpacked files, rebuilt site and previous data. Have internet access for release checks and downloads. If required, select the original key for encrypted database values with **Choose database cipher key file**. Continuing without it can make encrypted values such as two-factor authentication data unusable.
3. Select the site. In **Backup and Restore → Choose a generation to restore**, compare the date, ID and source Mac if shown. Click **Restore** beside a verified generation stored locally or in the Data Folder. On a Mac without the site installed, choose **Restore on This Mac** for the intended history instead. Check the destination and confirm.

Choose a generation in the app. Restore selects an available copy by generation ID. In this Data Folder example, the same generation ID (a UUID) names both the receipt with verification information and the compressed archive.

~~~
Data Folder/
  sites.json
  redmine-backups/
    <site ID>/
      <generation ID>.json
      <generation ID>.redmine.tar.gz
~~~

### Read the progress display

In **Restoring Redmine**, look for the running step. The list distinguishes completed, running, pending and failed steps. Only applicable steps appear.

At first you may see only the step number. Once the plan is known, **Step N of M** shows the total. First placement takes 9 steps, replacing a stopped site takes 10 and replacing a site serving web pages takes 12. The overall bar counts finished steps. Steps take different lengths of time. A step bar shows a fraction only when the total is known, such as bytes, attachment records or components. Otherwise it shows no percentage. Elapsed times for the restore and current step cannot tell you how much remains or prove that work is advancing.

1. **Preparing the restore → Checking the backup file → Unpacking the backup → Checking the data**. The app checks a copy against the saved SHA-256 checksum, a value that detects changes. It then checks the files, database export and recorded version.
2. **Preparing Redmine → Restoring the database → Verifying the restored data**. Downloads, installing gems, loading the database and checking many attachments can take time. Watch the current task and any measured counts.
3. **Placing the restored site** appears for direct placement. A replacement includes **Stopping Redmine → Switching to the restored data**. Even on a first restore, some older 7.0.4 generations require a fresh installation first. The app then switches that stopped site to the saved data, so you see the 10-step plan. Only a site that was serving web pages before replacement goes through **Checking that Redmine responds → Starting Redmine**. **Cleaning up** removes temporary work files.

**There is no cancel button.** Wait for completion. Keep the app open, leave the Mac on and do not edit the Data Folder.

### Check the result

After **Restore completed**, check the destination, generation and site status. A first restore leaves the site stopped. Click **Start** if stopped, then **Open Site** once it responds. Sign in with an account from the backup, compare recent issues and open an attachment. Review settings before enabling LAN access again.

**Need a backup now?** Choose **Back Up Now** on completion or in **Backup and Restore**. Until the first scheduled backup, you may have no backup for a full interval (24 hours by default).

On failure, check the failed step and recovery status at the top. Open **Show Details** for times, the error summary and any available logs or records. A startup failure can happen after the data has switched. Do not assume the old data is active. If offered, choose **Recover Interrupted Restore** and check the recovery result and current service status separately. Close the result to return to site details. Keep the recovery folder and check **Service logs** for startup errors.

See [Troubleshooting](troubleshooting.md). The CLI’s full-site backup is a separate format. A full-site restore to the same site also restores customizations such as `config/settings.yml`.

## Restore on another Mac

Stop the source site, end database administration and wait for Apache and Puma to stop. Choose **Create Handoff Backup** and verify publication. Wait for the entire Data Folder to finish copying or syncing before restoring. Do not use the site on the source Mac after handoff. Follow [Move to another Mac](another-mac.md) to restore and resume there. See [Migration](migration.md) for older formats.

## Generations that require a cipher key

Choose **Choose database cipher key file** in the restore sheet if the generation requires its original DB cipher key. Use an owner-only regular file (mode `0600`, at most 4 KiB) containing the original key. When encrypted values exist, the app verifies that it can decrypt at least one supported value before switching databases. When there are none to compare, it reports that it could not verify the supplied key.

Without the key, choose **Continue without a key** and confirm **Restore without a key?**. Review the reported number of encrypted values that will become unavailable. These can include authentication source passwords, repository passwords, and two-factor authentication data. The CLI equivalent is `localredmine redmine restore --site <id> --generation <uuid>` with `--cipher-key-file <file>` or `--without-cipher-key`.

## SQL accepted for import and restore

For saved generations and Hyper-V imports, the app checks SQL (database instructions) before replay. Supported dumps use standard InnoDB table definitions, literal inserts, and the expected table operations, session settings, and transaction order. The app rejects triggers, procedures, functions, events, views, definers, account or privilege changes, global settings, cross-schema names, file import or export, client commands, and executable comments outside the supported dump format. Diagnostics identify the statement type and line. Saved generations require a MariaDB client with `--sandbox` for replay.

Backups reject unsupported DB objects and preserve earlier verified generations when a save fails. The current dump skips triggers and excludes routines and events. See the [Hyper-V requirements](migration.md#hyper-v-export) for its source-schema header.

## Try a patch update on a test site

**Local Redmine Server 1.2.0 does not update the live site.** A trial lets you check a patch on a separate copy. To upgrade the live site, follow the [official Redmine upgrade procedure](https://www.redmine.org/projects/redmine/wiki/RedmineUpgrade) yourself.

### Choose a backup and start

1. Select the source site and [check for Redmine updates](setup.md#check-for-redmine-updates). If a patch is available, click **Try Update on a Test Site**.

   ![Try Update on a Test Site in site details, illustrated with mock Redmine 7.0.999](../screenshots/update-candidate-en.png)

   This example uses mock version 7.0.999 for illustration. It is not a Redmine release.

2. Under **Verified backup**, choose a generation by its creation date and time. If the list is empty, use **Back Up Now** on the source site first. If the backup requires a key, click **Choose database cipher key file** and select the original key.
3. Check the proposed site ID, backup and candidate version. Click **Try Update on a Test Site** again to start.

   ![Verified backup picker with creation time and test site ID, illustrated with mock Redmine 7.0.999](../screenshots/trial-backup-en.png)

   The backup selection example uses mock version 7.0.999 for illustration.

### What happens during the trial

The app locks other management operations during the trial. Running sites keep serving requests. The source site and selected backup stay unchanged. The test site has a separate ID (usually `<id>-trial`, shortened or numbered if needed), database, DB user, attachment folder and ports. LAN access, periodic backups and quit backups are disabled for test sites. They do not add generations to the backup history in the Data Folder.

Site details show the following stages.

1. The app verifies a copy of the backup, creates the test site and restores the recorded Redmine version and data. If the backup lists plugins, the app names them and stops before creating the site.
2. It disables mail delivery, webhooks and repository auto-fetch. If the selected theme is missing from the official distribution, the test site uses the default theme and the app lists the excluded theme by name.
3. It downloads the candidate, verifies its SHA-256, checks the Ruby requirement, installs the patch and migrates the test database.
4. It starts the test site, checks that the login page returns HTTP 200, compares issue and attachment counts with the backup and verifies the attachment files.

### Review and remove the test site

**On success**, the test site’s details show the version, backup time, completed stage, counts and local URL. Choose **Open Test Site**, sign in with an account from the backup and check your usual workflows.

![Completed trial with counts, exclusion from periodic backups, Open Test Site and Remove Test Site, illustrated with mock Redmine 7.0.999](../screenshots/trial-result-en.png)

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
