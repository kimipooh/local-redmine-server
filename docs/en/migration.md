# Migrate Redmine

[日本語](../ja/migration.md) · [README](../../README.md)

Use **Add Site… → Import from backup** to create a new registration from either source below. Choose an unused site ID. To replace the data in an existing registration, use [Backup and restore](backup.md#restore-on-the-same-mac).

Imports from Local Web Stack 1.1.0 and Hyper-V install Redmine 7.0.4 on the destination site and accept only source data compatible with 7.0.4. Each section below lists what the import accepts and what was verified on a real system for 1.0.0.

![Import from backup showing the backup format choices and the original database cipher key field](../screenshots/import-en.png)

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

## After import

The app checks the local login page and registers the site stopped, with its own ports, DB credentials, and Rails secret. LAN access and automatic startup are off. Start the site and sign in with a migrated account. Review email, webhooks, and automatic repository fetching before re-enabling them. These integrations start disabled.

For an interrupted Hyper-V import, use **Unfinished imports** to retry the attempt or discard it. For CLI checks, run `localredmine redmine import --from <folder> --site <id> --check-only` or `localredmine redmine import-generation --from <archive> --site <id> --check-only`. The saved-generation command also accepts `--cipher-key-file <file>` or `--without-cipher-key`. Decryption is checked during the actual import.
