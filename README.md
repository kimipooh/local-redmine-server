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
2. Click **Choose Data Folder…** and select a dedicated folder. Run **Check Required Software…**. Choose **Add Site… → Create New**, enter an ID and the initial language code and click **Create**. Internet access is required to fetch the latest stable Redmine in the supported 7.0 series.
3. Click **Start** if stopped, then **Open Site**. Sign in as `admin` on the new site and change the initial password. Closing the app leaves Redmine running. Use **Stop Redmine “&lt;site name&gt;”** to stop it.

In site details, [check for a Redmine patch update](docs/en/setup.md#check-for-redmine-updates) and [try it on a separate test site](docs/en/backup.md#try-a-patch-update-on-a-test-site) using a verified backup. The live site stays unchanged.

## Backup, restore and moving to another Mac

Use **Save and restore → Back Up Now** to save a point in time called a generation. In 1.2.0 you can also do the following.

- In **Settings → Periodic Backups**, [choose a local time](docs/en/backup.md#schedule-periodic-backups) every day or on selected days, or keep an interval from the last success. Periodic backups require the GUI to stay open and wait one minute after the app detects a fully running regular site. Quitting separately backs up running regular sites.
- In **Save and restore**, [review recent runs on this Mac](docs/en/backup.md#check-backup-results), compare local saves with publication to the shared folder and check the next backup.
- Use [Check Integrity](docs/en/backup.md#check-a-copy-before-restoring) to check one generation at a specific location. [Restoring a generation](docs/en/backup.md#restore-on-the-same-mac) automatically selects an available copy by generation ID and replaces local site data.
- Follow [backup, publication and integrity check progress](docs/en/backup.md#backup-progress-and-web-access) or track a [Hyper-V import](docs/en/migration.md#hyper-v-import-progress) from inspection through registration.

Web access, including sign-in, pauses during the database dump and attachment capture. Compression, verification and publication normally follow after Redmine resumes. The pause can last longer if the volume cannot clone attachments.

If you quit during a Hyper-V inspection or import, wait for it to finish or choose **Cancel inspection or import**. The quit backup follows.

A quit backup can take more than a minute. Wait or choose **Cancel Backup**. Do not force quit. After **Quit Without Saving…**, you can still choose **Cancel Quit** while waiting for a lock, up to the start of service shutdown. [After a failure or interruption](docs/en/troubleshooting.md#if-the-app-seems-unresponsive-during-backup), check service recovery as well as the save and publication results. Follow **Next step** and use **Open Log** to inspect the site’s `logs/operations.log`.

You can back up a stopped site once the app verifies that the previous operation has ended. If the Data Folder is missing, the app cannot open the site list, but you can [use the CLI to restore a local generation of the same version](docs/en/backup.md#when-the-data-folder-is-missing) to an installed, stopped site.

After a power loss, automatic startup retries recovery for about a minute before waiting for intervention. For manual recovery, try **Start** first. If only the supervisor exited, choose **Stop**, then **Start**. The next backup removes verified temporary folders from interrupted saves on this site.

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
