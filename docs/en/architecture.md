# How it works and where data is stored

[日本語](../ja/architecture.md) · [README](../../README.md)

Redmine is a website for tracking projects and issues. Local Redmine Server sets up and manages that website on your Mac. Use the dashboard to run a site and your browser to work on it. Initially only this Mac can connect. You can allow other devices on your local network (LAN).

The live site stays in the Local Environment Folder. The Data Folder holds registrations and backups. Once installed, you can work locally offline. Connect to the internet to create sites, check for updates and fetch missing software during restore.

## Opening a page and starting the site

![Browser to Apache, Puma, MariaDB and files, with a separate supervisor for startup and shutdown](../../Sources/LocalWebStack/Resources/en.lproj/diagram-architecture.svg)

When you open an issue, your browser asks this Mac for a page. When you click **Start**, the app asks a background process to run the services that answer those requests.

- **Apache** receives HTTP requests from your browser and forwards them to Puma. Its local address (loopback) works only on this Mac. A separate address can be enabled for the local network (LAN).
- **Puma** runs Redmine, a web application written in Ruby using Rails. Redmine checks permissions, reads the issue and builds the page.
- **MariaDB** stores projects, issues, users and attachment records in a database (DB) for this site. Redmine connects through a local socket, a private communication channel on the Mac. MariaDB has no network listener.
- **Attachment files** hold the actual uploaded documents. Redmine needs both the file and its database record to open an attachment.
- **Local Redmine Server** and its command-line tool (CLI), `localredmine`, control a supervisor. This background process starts MariaDB, Puma and Apache in that order and manages shutdown. The services write logs on this Mac.

## The app and the two folders

![Live files, run history and schedule state on this Mac and generations in the Data Folder](../../Sources/LocalWebStack/Resources/en.lproj/diagram-data-and-backup.svg)

- **App**. You can replace the app in Applications. It contains the tools and help. Your site data stays in the two folders below.
- **Local Environment Folder**. This Mac runs each site from `redmine/<site ID>/` here. It holds Redmine, Ruby libraries called gems, live MariaDB files, attachments, settings, service secrets and logs. The default is `~/Documents/LocalRedmine`. Never share or sync this folder. If Documents syncs, choose an unsynced location in **Settings → Choose Local Environment Folder…** and reopen the app before creating a site.
- **Data Folder**. This holds site registrations in `sites.json` and saved versions of each site, called **generations**. A registration lets the app list a site even before its data is restored on this Mac.

**Saving** creates or reuses a verified generation on this Mac. **Publishing** writes and verifies a copy in the Data Folder, even when that folder is local. **Syncing** transfers files between devices through a separate service. Check that service before using the generation on another Mac.

The Local Environment Folder holds the schedule in `config/redmine-backup-schedule.json`. Under `redmine/<site ID>/state/`, each site keeps its run history in `backup-runs.json`, the starting time for its backup interval in `backup-baseline.json` and time-of-day attempts and retries in `backup-calendar.json`. These files stay on this Mac and are excluded from generations.

Each site keeps a local backup and publication log in `logs/operations.log`. Each entry identifies the operation, site and generation when known. It records the time, trigger, step, elapsed time, pause, recovery and cleanup results, and cause codes. If a size or count limit is exceeded, it also records the measurement and limit. It excludes command output, raw error messages, SQL, attachment names, issue text, cookies, passwords, tokens and absolute paths.

A generation contains a database dump (an export of the records), attachments, selected settings (`sudo_mode` and `common_mark_enable_hardbreaks`) and metadata such as the Redmine version, checksums and record counts. Protect it like the site itself. Anyone with the files may be able to read all issues and attachments.

The generation excludes the Redmine program, added plugin code, gems, live database directory, logs and service secret files. Restore builds a new MariaDB data directory and generates new service secrets. It prepares the recorded Redmine release and its gems, reusing local copies when possible. Keep any original database cipher key separately.

[Choose folders](setup.md#choose-the-folders) · [Backup and restore](backup.md) · [Move to another Mac](another-mac.md) · [LAN access](lan.md)
