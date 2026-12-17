# Setup and everyday use

[日本語](../ja/setup.md) · [README](../../README.md)

## Download and open

Once 1.2.0 is released, download `LocalRedmineServer-1.2.0-macos-arm64.zip` and `LocalRedmineServer-1.2.0-macos-arm64.zip.sha256` from **Releases** in the GitHub repository. Open Terminal in the download folder and run:

```sh
shasum -a 256 -c LocalRedmineServer-1.2.0-macos-arm64.zip.sha256
```

After the check reports `OK`, extract the ZIP and move **Local Redmine Server.app** to Applications. The app is ad-hoc signed and has no Apple notarization. If macOS blocks the first launch, confirm the source and checksum. Then try opening the app once and use **System Settings → Privacy & Security → Open Anyway** when available. [Apple’s instructions](https://support.apple.com/en-us/102445)

## Install the dependencies

With [Homebrew](https://brew.sh/) installed, run:

```sh
brew install httpd mariadb@11.8 ruby
```

Use **Check Required Software…** in the dashboard. Verify that Apache provides `mod_proxy_http`, MariaDB is from the 11.8 series, and Ruby is at least 4.0.4 with Bundler. Install PHP and phpMyAdmin separately if you want the optional browser-based DB administration panel.

Each new site uses the latest stable release in the supported series (currently 7.0) at creation time. The app selects it from the [official release list](https://www.redmine.org/releases/released.txt). Stable versions have exactly three numeric components (X.Y.Z), compared numerically; prereleases and development versions are excluded. The app requires the release list and the version's individual SHA-256 file to agree, then verifies the archive against that SHA-256. Even a local archive supplied with `--archive` requires the official information and an internet connection. Official information and distributions come from `www.redmine.org` over HTTPS; gems use the existing Bundler source (normally `rubygems.org` in the standard Gemfile).

The progress display and CLI show the selected version and report newer, unverified series that the app does not offer. If the list contains no stable release in a supported series, creation stops. Site details show the installed version. Network errors, malformed official information, checksum mismatches, an unmet Ruby requirement in the distribution's Gemfile, or dependency or Bundler failures stop creation with a reason and leave no partial site. If creation is interrupted before the version and SHA-256 are recorded, resuming selects and displays the latest stable release within the supported series at that time. Once the version is recorded, resuming uses it. Existing sites are not automatically updated, and starting or stopping them does not change their version.

### Update Ruby and MariaDB

Stop your sites and make a backup of each site before updating either dependency. Run Homebrew installation and upgrade commands yourself in Terminal. The app does not install or upgrade Homebrew packages. The app's software check can query Homebrew for version and formula information.

- Keep MariaDB on the `mariadb@11.8` formula by running `brew upgrade mariadb@11.8`.
- Before upgrading Ruby, check whether the version Homebrew would install is supported by every Redmine series you have installed. Check the [official Redmine installation guide](https://www.redmine.org/projects/redmine/wiki/RedmineInstall#Ruby-interpreter-and-supported-databases). The app uses the `ruby` formula. When the offered version is compatible, run `brew upgrade ruby`. If the offered version is incompatible, defer the upgrade.

At startup, the app checks the installed Ruby and Bundler, then uses them to launch Puma with the site's existing bundle. Startup does not reinstall gems after a Ruby change. New installations and restores that extract a Redmine distribution check its Gemfile's Ruby requirement. If a site fails to start after an upgrade, check **Service logs** for the startup error.

## Choose the folders

![First launch with Use Only on This Mac and Choose Data Folder…](../screenshots/first-launch-en.png)

For a new setup on one Mac, choose **Use Only on This Mac**. The app creates a dedicated Data Folder beside the Local Environment Folder by adding `-Data` to its name. If setup was interrupted, retry the same option. The app resumes only with the unchanged folder it created. To use an existing Data Folder, use **Choose Data Folder…** to select that folder.

To [move a site from another Mac](another-mac.md), choose **Choose Data Folder…** and select the transferred folder containing `sites.json`. See [where data lives](architecture.md).

The **Local Environment Folder** holds this Mac’s live databases, logs, sockets, and runtime configuration. It defaults to `~/Documents/LocalRedmine`. Keep it outside synced storage and separate from the Data Folder. To change it, use **Settings → Choose Local Environment Folder…**. Stop services and reopen the app to apply the pending switch.

## Create and run a site

![Add Redmine site sheet with Create New selected, plus the Site ID and Display Name fields](../screenshots/add-site-en.png)

1. Click **Add Site… → Create New**, enter a site ID and the language code for the initial data. The display name is optional.
2. Click **Create**. The details show the download, verification, installation, and HTTP check. If a stage fails, review the reason and choose **Retry**.
3. Use the site’s **Start** button if stopped, then click **Open Site**. For a new site, sign in as the initial administrator `admin` and change the initial password. For a restored or imported site, use an account from the backup.
4. To stop the site, use its **Stop Redmine “&lt;site name&gt;”** button. Back up first if you want to save the latest changes. See [Backup and restore](backup.md) and [LAN access](lan.md).

**Need a backup now?** Choose **Back Up Now** on completion or in **Backup and Restore**. Until the first scheduled backup, you may have no backup for a full interval (24 hours by default). Check the next backup in [site details](backup.md#schedule-periodic-backups).

### Check for Redmine updates

Select an installed site and click **Check for Updates** in its details or run `localredmine redmine check-updates --site tracker` with your site ID. The result shows the installed version and the newest available patch in the same major.minor series, or reports that the series has no update. The check verifies a candidate against the official release list and its SHA-256 file. It only fetches metadata and leaves the site as it was. Prereleases are ignored. Version 1.2.0 supports the 7.0 series. Newer, unverified series are listed separately and are unavailable through the app.

![Sample Tracker site details with Check for Updates and no newer Redmine 7.0 patch](../screenshots/update-check-en.png)

Repeat the check for each site. If a patch is available, you can [try it on a test site](backup.md#try-a-patch-update-on-a-test-site) without changing the live site.

To try an upgrade across series, such as 7.0 to 7.1 or 8.0, make a copy of the site data and follow the [official Redmine upgrade procedure](https://www.redmine.org/projects/redmine/wiki/RedmineUpgrade) in a separate environment.

### Keep a site running

Closing the window or quitting the GUI triggers a separate backup of running regular sites and stops periodic backups. The supervisor can keep serving the site. For [periodic backups](backup.md#schedule-periodic-backups), keep both the GUI and the regular site running.

A quit backup can take more than a minute. Watch [progress for each site](backup.md#while-waiting-to-quit) or choose **Cancel Backup**. Do not force quit during a backup.

While stopped, a site can register a LaunchAgent for your login session. It can keep running after quitting the GUI and stops at logout. For operation after logout, export a LaunchDaemon plist and follow the administrator commands shown by the app.

### Logs and troubleshooting

See [Troubleshooting](troubleshooting.md) for log locations and checks by symptom. Open **Help** in its own resizable window. Choose English or Japanese in macOS Language & Region settings.

### Unregister on this Mac

Select **Unregister on this Mac** in the site details. This stops the services and removes automatic startup on this Mac. If LaunchDaemon removal requires administrator action, run the commands shown and retry. The site registration in the Data Folder, local data, and saved generations are retained. To use the site again, reattach the retained data or [restore a generation](backup.md#restore-on-the-same-mac).

### Replace the app

Save a backup and stop the affected sites before replacing the app in Applications. Keep the Data Folder and the Local Environment Folder. Reopen the new copy and check its version and the selected folders before starting your sites.

## CLI

The executable is at `Local Redmine Server.app/Contents/MacOS/localredmine`. Use its full path or add that directory to `PATH`.

```sh
localredmine --help
localredmine redmine status --site tracker --json
localredmine redmine check-updates --site tracker
localredmine redmine logs --site tracker
```

Run `localredmine redmine save --site tracker` for an immediate backup. In status output, look for `localVerifiedGenerations` and any `temporaryData`. See [local restore](backup.md#when-the-data-folder-is-missing) and [cleanup](troubleshooting.md#temporary-data-after-an-interruption).

Use the [schedule examples](backup.md#schedule-periodic-backups) to set a time of day or an interval. For schedule commands, use `--site` only to check or change the number of generations to keep.

```text
localredmine backup schedule show [--site <id>]
localredmine backup schedule set [--enabled true|false] [--interval-seconds <seconds> | --at HH:mm [--days daily|mon,tue,...]] [--keep <count>]
localredmine backup schedule set --site <id> --keep <count>
localredmine redmine publish --site <id> [--generation <uuid>]
```

To [check a generation](backup.md), use `localredmine redmine verify-generation --site <id> --generation <uuid> --source pending|retained|shared|legacy [--json]`. Choose one source. JSON includes `code`, `stage`, `site`, `generation`, `source`, `checked`, `unchecked` and `warnings`.

Use `--home <directory>` before the command or set `LOCALREDMINE_HOME` to select a separate Local Environment Folder. `init --shared-root <directory>` selects its Data Folder. For an isolated GUI instance, use `open -n --env LOCALREDMINE_HOME=/path/to/local-runtime "/path/to/Local Redmine Server.app"`.
