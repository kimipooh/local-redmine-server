# Local Redmine Server

English · [日本語](README.ja.md)

Run Redmine on an Apple silicon Mac for yourself or a small team on the same LAN. Each site has its own Apache, Puma, and MariaDB. The dashboard shows service status and gives you access to logs, LAN settings, backups, and restores.

New sites install the latest stable Redmine in the supported series (currently 7.0) after SHA-256 verification. Use **Check for Updates** in site details to find a newer patch release in the installed series. When a candidate is available, **Try Update on a Test Site** uses a verified backup to try it in isolation.

![Dashboard showing Sample Tracker running and its Redmine services](docs/screenshots/dashboard-en.png)

## Requirements

Use macOS 13 or later and Homebrew. Install `httpd` (with `mod_proxy_http`), `mariadb@11.8`, and `ruby` (4.0.4 or later with Bundler). PHP and phpMyAdmin are optional for web-based database administration.

## Get started

Download the 1.0.0 Apple silicon ZIP and its matching SHA-256 file from **Releases** in the GitHub repository. Follow the [setup guide](docs/en/setup.md#download-and-open) to verify the checksum and open the app.

Redmine keeps running when you close the GUI. Use the selected site’s **Stop Redmine “&lt;site name&gt;”** button to stop its services. Periodic backups run only while the GUI is open. Quitting triggers a separate backup of running sites. [Backup guide](docs/en/backup.md)

## Guides

- [Setup and everyday use](docs/en/setup.md)
- [LAN access](docs/en/lan.md)
- [Backup and restore](docs/en/backup.md)
- [Migration](docs/en/migration.md)
- [Build, test, and package](docs/en/development.md)

## License

Author: Kimiya Kitani

Local Redmine Server is distributed under the [MIT License](LICENSE), included in the app. Redmine, MariaDB, Ruby gems, optional phpMyAdmin, and Homebrew formulae are installed on your Mac under their respective licenses. The ZIP contains the app and its own resources.
