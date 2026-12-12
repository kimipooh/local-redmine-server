# Setup and everyday use

[日本語](../ja/setup.md) · [README](../../README.md)

## Download and open

Download `LocalRedmineServer-1.0.0-macos-arm64.zip` and `LocalRedmineServer-1.0.0-macos-arm64.zip.sha256` from **Releases** in the GitHub repository. Open Terminal in the download folder and run:

```sh
shasum -a 256 -c LocalRedmineServer-1.0.0-macos-arm64.zip.sha256
```

After the check reports `OK`, extract the ZIP and move **Local Redmine Server.app** to Applications. The app is ad-hoc signed and has no Apple notarization. If macOS blocks the first launch, confirm the source and checksum. Then try opening the app once and use **System Settings → Privacy & Security → Open Anyway** when available. [Apple’s instructions](https://support.apple.com/en-us/102445)

## Install the dependencies

With [Homebrew](https://brew.sh/) installed, run:

```sh
brew install httpd mariadb@11.8 ruby
```

Use **Check Required Software…** in the dashboard. Verify that Apache provides `mod_proxy_http`, MariaDB is from the 11.8 series, and Ruby is at least 4.0.4 with Bundler. Install PHP and phpMyAdmin separately if you want the optional browser-based DB administration panel.

Each new site uses the latest stable release from the [official release list](https://www.redmine.org/releases/released.txt) at creation time. Stable versions have exactly three numeric components (X.Y.Z), compared numerically; prereleases and development versions are excluded. The app requires the release list and the version's individual SHA-256 file to agree, then verifies the archive against that SHA-256. Even a local archive supplied with `--archive` requires the official information and an internet connection. Official information and distributions come from `www.redmine.org` over HTTPS; gems use the existing Bundler source (normally `rubygems.org` in the standard Gemfile).

The progress display and CLI show the selected version; site details show the installed version. Network errors, malformed official information, checksum mismatches, an unmet Ruby requirement in the distribution's Gemfile, or dependency or Bundler failures stop creation with a reason and leave no partial site. If creation is interrupted before the version and SHA-256 are recorded, resuming selects and displays the latest stable version at that time; after recording, it uses the recorded version. Existing sites are not automatically updated, and starting or stopping them does not change their version.

## Choose the folders

![First launch with the Choose Data Folder button in the middle of the dashboard](../screenshots/first-launch-en.png)

Click **Choose Data Folder…** in the dashboard and pick a dedicated folder. The app initializes an empty folder and stores site registrations and shared backups there. For use on one Mac, a local folder is sufficient. For a handoff via synced storage, see [Restore on another Mac](backup.md#restore-on-another-mac).

The **Local Environment Folder** holds this Mac’s live databases, logs, sockets, and runtime configuration. It defaults to `~/Documents/LocalRedmine`. Keep it outside synced storage and separate from the data folder. To change it, use **Settings → Choose Local Environment Folder…**. Stop services and reopen the app to apply the pending switch.

## Create and run a site

![Add Redmine site sheet with Create New selected, plus the Site ID and Display Name fields](../screenshots/add-site-en.png)

1. Click **Add Site…**, enter a site ID and display name, and choose the initial data language.
2. Click **Create**. The details show the download, verification, installation, and HTTP check. If a stage fails, review the reason and choose **Retry**.
3. Use the site’s **Start** button if stopped, then click **Open Site**. Sign in as the initial administrator `admin` and change the initial password.
4. To stop the site, use its **Stop Redmine “&lt;site name&gt;”** button. Back up first if you want to save the latest changes. See [Backup and restore](backup.md) and [LAN access](lan.md).

### Keep a site running

Running sites keep serving requests after you close the GUI. Closing the GUI triggers a separate backup of running sites. Periodic backups run only while the GUI is open.

While stopped, a site can register a LaunchAgent for your login session. It can keep running after quitting the GUI and stops at logout. For operation after logout, export a LaunchDaemon plist and follow the administrator commands shown by the app.

### Logs and troubleshooting

**Service logs** shows recent supervisor, Apache, Puma, and MariaDB logs. Files are under `redmine/<site ID>/logs/` in the local environment. Use **Check Required Software…** if installation fails. If startup reports a busy port, check which service owns it. If a socket path is too long, use a shorter local environment path. For LAN-only connection issues, see [Firewall and connection checks](lan.md#firewall-and-connection-checks). Use **Help** for the bundled guide or macOS Language & Region settings to choose the app’s English or Japanese localization.

### Unregister on this Mac

Select **Unregister on this Mac** in the site details. This stops the services and removes automatic startup on this Mac. If LaunchDaemon removal requires administrator action, run the commands shown and retry. The shared registration, local data, and saved generations are retained. To use the site again, reattach the retained data or [restore a generation](backup.md#restore-on-the-same-mac).

### Replace the app

Save a backup and stop the affected sites before replacing the app in Applications. Keep both data and local environment folders. Reopen the new copy and check its version and the selected folders before starting your sites.

## CLI

The executable is at `Local Redmine Server.app/Contents/MacOS/localredmine`. Use its full path or add that directory to `PATH`.

```sh
localredmine --help
localredmine redmine status --site tracker --json
localredmine redmine logs --site tracker
```

Use `--home <directory>` before the command or set `LOCALREDMINE_HOME` to select a separate local environment. `init --shared-root <directory>` selects its data folder. For an isolated GUI instance, use `open -n --env LOCALREDMINE_HOME=/path/to/local-runtime "/path/to/Local Redmine Server.app"`.
