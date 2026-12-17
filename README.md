# Local Redmine Server

English · [日本語](README.ja.md)

Run Redmine on an Apple silicon Mac for yourself or a small team on the same LAN. Each site has its own Apache, Puma, and MariaDB. The dashboard shows service status and gives you access to logs, LAN settings, backups, and restores.

![Dashboard showing Sample Tracker running, its latest backup results, the next backup at 02:00 and one unpublished generation](docs/screenshots/dashboard-en.png)

## How it works

![Browser to Apache, Puma, MariaDB and files, with a separate supervisor for startup and shutdown](Sources/LocalWebStack/Resources/en.lproj/diagram-architecture.svg)

When you open an issue, Apache passes the request to Redmine running on Puma. Each site keeps issues in its own MariaDB database and stores attachments as files. See [how it works and where data lives](docs/en/architecture.md).

## Requirements

Use macOS 13 or later and Homebrew. Install `httpd` (with `mod_proxy_http`), `mariadb@11.8`, and `ruby` (4.0.4 or later with Bundler). PHP and phpMyAdmin are optional for web-based database administration.

## Install and use

1. Once 1.2.0 is released, download the Apple silicon ZIP and its matching SHA-256 file from **Releases** in the GitHub repository. Follow the [setup guide](docs/en/setup.md#download-and-open) to verify the checksum and open the app. The app is ad-hoc signed and has no Apple notarization. Check the source and checksum before opening it.
2. Choose **Use Only on This Mac** for a new local setup or **Choose Data Folder…** to select a dedicated folder. Run **Check Required Software…**. Choose **Add Site… → Create New**, enter an ID and the initial language code and click **Create**. Internet access is required to fetch the latest stable Redmine in the supported 7.0 series.
3. Click **Start** if stopped, then **Open Site**. Sign in as `admin` on the new site and change the initial password. Closing the app leaves Redmine running. Use **Stop Redmine “&lt;site name&gt;”** to stop it.

In site details, [check for a Redmine patch update](docs/en/setup.md#check-for-redmine-updates) and [try it on a separate test site](docs/en/backup.md#try-a-patch-update-on-a-test-site) using a verified backup. The live site stays unchanged.

## Backup, restore and moving to another Mac

**Choose Backup and Restore → Back Up Now** after creating, importing or restoring a site if you need a backup right away. With the default schedule, you may have **no backup for the first 24 hours**.

- In [Settings → Periodic Backups](docs/en/backup.md#schedule-periodic-backups), choose an interval or a local time on specified days. The first interval starts when the app first confirms normal operation. The interval includes time asleep. A time-of-day schedule starts with the next selected time. Keep the app open and the site running.
- Web access pauses briefly during capture. The duration depends on your data and environment. [Review recent runs](docs/en/backup.md#check-backup-results) to check the local save, service recovery and publication to the Data Folder. Check cloud sync separately.
- Closing the window triggers a [quit backup](docs/en/backup.md#while-waiting-to-quit) for running regular sites. The app quits automatically when all checks pass. If a running site is missing from the registry or its ID now belongs to another installation, the app warns you, continues backing up other sites and asks before quitting. If prompted, review the results before retrying or cancelling quit. Periodic backups stop while the app is closed.
- If the Data Folder or `sites.json` is missing, [check and restore a local generation](docs/en/backup.md#when-the-data-folder-is-missing) on the installed, stopped site in the app or CLI. Restore replaces the database and attachments. See [Troubleshooting](docs/en/troubleshooting.md) for permission errors and cleanup after interruptions.

To [move to another Mac](docs/en/another-mac.md), stop the source site, end database administration and wait for Apache and Puma to stop. Choose **Create Handoff Backup**, confirm publication and wait for the entire Data Folder to finish copying or syncing. Restore and resume work on the destination Mac only. Never sync the Local Environment Folder.

## Guides

- [Setup and everyday use](docs/en/setup.md)
- [LAN access](docs/en/lan.md)
- [Backup and restore](docs/en/backup.md)
- [Import from Local Web Stack or Hyper-V](docs/en/migration.md)
- [Troubleshooting](docs/en/troubleshooting.md)
- [Build, test, and package](docs/en/development.md)

## License

Author: Kimiya Kitani

Local Redmine Server is distributed under the [MIT License](LICENSE), included in the app. Redmine, MariaDB, Ruby gems, optional phpMyAdmin, and Homebrew formulae are installed on your Mac under their respective licenses. The ZIP contains the app and its own resources.
