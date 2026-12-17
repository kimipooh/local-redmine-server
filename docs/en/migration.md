# Import from Local Web Stack or Hyper-V

[日本語](../ja/migration.md) · [README](../../README.md)

Use **Add Site… → Import from Backup** to create a new registration from either source below. Choose an unused site ID. To replace the data in an existing registration, use [Backup and restore](backup.md#restore-on-the-same-mac). For a transfer between two Macs using this app, see [Move to another Mac](another-mac.md).

The verified migration procedure uses Redmine 7.0.4 on the destination and source data compatible with 7.0.4. Each section describes what was tested with version 1.0.0.

![Import from Backup showing the backup format choices and the original database cipher key field](../screenshots/import-en.png)

The app checks for an available site ID in the background. You can type an ID or change your selection while it checks. The app keeps the ID you enter. Wait for the check to finish before starting validation or import.

## Local Web Stack 1.1.0

The import accepts saved generations that record Redmine 7.0.4. For 1.0.0, a saved generation created with the Local Web Stack 1.1.0 release ZIP was imported on a real system, and its tickets and attachment SHA-256 hashes matched.

1. Stop the site in Local Web Stack and save a Redmine generation. Wait for cloud sync if applicable.
2. In Local Redmine Server, choose **Local Web Stack saved generation** in the import sheet. In the source folder `db-dumps/.redmine/<site ID>/`, select the `<UUID>.redmine.tar.gz` archive or its companion `<UUID>.json` receipt. Keep them together.
3. Review the site ID and name, then choose **Import**. If the generation requires a DB cipher key, select the original key file or explicitly choose to continue without it and confirm. See [Generations that require a cipher key](backup.md#generations-that-require-a-cipher-key).

If your only copy is a full `.lws` backup, restore it in a separate Local Web Stack 1.1.0 environment and save a Redmine generation there. Keep the full backup private because it may include plaintext credentials.

## Hyper-V export

For 1.0.0, import was verified on a real system with a synthetic export of Redmine 7.0.4 data dumped from MariaDB 11.8 (`scripts/verify-redmine-import.py`). Other combinations accepted by the check below were not verified on a real system.

1. In the import sheet, choose **Hyper-V** and select the folder with `SHA256SUMS`, `db.sql.gz`, `files.tar.gz`, and `config.tar.gz`.
2. Check the ID and name, choose **Check**, and review the hashes, migration compatibility, attachment references, encrypted values, and space required. Then choose **Import**.

The check accepts compatible MariaDB 11.x dumps, GNU tar, and Redmine 7.0.x data with core migrations matching 7.0.4 and no plugin migrations. Hyper-V exports with values requiring a database cipher key are unsupported. The importer validates and removes the expected matching `CREATE DATABASE` and `USE` source-schema header. See [SQL accepted for import and restore](backup.md#sql-accepted-for-import-and-restore).

### Hyper-V import progress

**Check** inspects the source folder. Reading the files can take time in a cloud folder. Review the report and click **Import**. The app follows these steps and may skip completed steps on retry.

- Inspecting the source folder → Copying and checking the files → Unpacking and checking the SQL dump → Unpacking attachments
- Preparing Redmine → Loading the SQL dump → Verifying imported data
- Disabling external integrations → Checking outbound settings and starting Puma for a test → Registering the site and cleaning up

The overall bar counts finished steps. Within a step, the app measures copying, unpacking and SQL inspection in bytes and attachment reference checks in items. Loading SQL and other tasks with no known total show no percentage. Check the current step and elapsed time. **Close** is disabled during import. Use **Cancel import** to stop.

![Step 3 of a Hyper-V import showing bytes processed and elapsed time while unpacking and checking SQL](../screenshots/hyperv-progress-en.png)

**On completion**, check the source folder, verification of migrations, row counts and attachments, outbound settings and startup checks, and the site status. Close the window, select the new site and start it.

**On failure**, review the failed step, cause, destination site status and **Next step**. Open **Show Details** for the error and times. Note the record location if shown. If a retry record remains, correct the problem and retry. If no record remains, check the source folder again.

## After import

Hyper-V import checks the local login page. A saved-generation import shows [restore progress](backup.md#read-the-progress-display) and skips the HTTP check. Both register a stopped site with its own ports, DB credentials and Rails secret. LAN access and automatic startup are off. Choose **Start**, then **Open Site** and sign in with a migrated account. Review email, webhooks and repository auto-fetch before enabling them.

**Need a backup now?** Choose **Back Up Now** on completion or in **Backup and Restore**. Until the first scheduled backup, you may have no backup for a full interval (24 hours by default). An import alone does not start the schedule. Keep the app open and start the site for [periodic backups](backup.md#schedule-periodic-backups).

For an interrupted Hyper-V import, use **Unfinished Imports** to retry the attempt or discard it. For CLI checks, run `localredmine redmine import --from <folder> --site <id> --check-only` or `localredmine redmine import-generation --from <archive> --site <id> --check-only`. The saved-generation command also accepts `--cipher-key-file <file>` or `--without-cipher-key`. Decryption is checked during the actual import.
