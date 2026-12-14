# Local Redmine Server

English · [日本語](README.ja.md)

Run Redmine on an Apple silicon Mac for yourself or a small team on the same LAN. Each site has its own Apache, Puma, and MariaDB. The dashboard shows service status and gives you access to logs, LAN settings, backups, and restores.

![Dashboard showing Sample Tracker running and its Redmine services](docs/screenshots/dashboard-en.png)

## How it works

![Browser to Apache, Puma, MariaDB and files, with a separate supervisor for startup and shutdown](Sources/LocalWebStack/Resources/en.lproj/diagram-architecture.svg)

When you open an issue, Apache passes the request to Redmine running on Puma. Each site keeps issues in its own MariaDB database and stores attachments as files. See [how it works and where data lives](docs/en/architecture.md).

## Requirements

Use macOS 13 or later and Homebrew. Install `httpd` (with `mod_proxy_http`), `mariadb@11.8`, and `ruby` (4.0.4 or later with Bundler). PHP and phpMyAdmin are optional for web-based database administration.

## Install and use

1. Download the 1.1.0 Apple silicon ZIP and its matching SHA-256 file from **Releases** in the GitHub repository. Follow the [setup guide](docs/en/setup.md#download-and-open) to verify the checksum and open the app. The app is ad-hoc signed and has no Apple notarization. Check the source and checksum before opening it.
2. Click **Choose Data Folder…** and select a dedicated folder. Run **Check Required Software…**. Choose **Add Site… → Create New**, enter an ID and the initial language code and click **Create**. Internet access is required to fetch the latest stable Redmine in the supported 7.0 series.
3. Click **Start** if stopped, then **Open Site**. Sign in as `admin` on the new site and change the initial password. Closing the app leaves Redmine running. Use **Stop Redmine “&lt;site name&gt;”** to stop it.

In site details, [check for a Redmine patch update](docs/en/setup.md#check-for-redmine-updates) and [try it on a separate test site](docs/en/backup.md#try-a-patch-update-on-a-test-site) using a verified backup. The live site stays unchanged.

## Backup, restore and moving to another Mac

Use **Save and restore → Back Up Now** to save a point in time called a generation. Periodic backups run while the app is open, starting at least one minute after it detects that the site is fully running. Quitting separately backs up running regular sites. Before restoring, use **Check Integrity** to check a generation at a specific location. [Restoring a generation](docs/en/backup.md) replaces local site data with the saved data.

To [move to another Mac](docs/en/another-mac.md), stop the source site and end database administration. Once Apache and Puma have stopped, choose **Save to the Shared Folder**. Wait for the whole Data Folder to finish copying or syncing before restoring. After handoff, use the site only on the destination Mac. Never sync the Local Environment Folder containing the live database.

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
