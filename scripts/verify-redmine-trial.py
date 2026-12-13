#!/usr/bin/env python3
"""Verify trial updates with a synthetic patch and a disposable DEBUG SwiftPM build."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import socket
import subprocess
import tarfile
import tempfile

# Reuse the login, ticket, attachment and HTTP assertions of the release verifier.
support = runpy.run_path(str(Path(__file__).with_name("verify-redmine-latest.py")))
TestSite = support["TestSite"]
check = support["check"]
download = support["download"]
run = support["run"]
SITE = support["SITE"]
BINARY = support["BINARY"]
BASE = "7.0.4"
MOCK = "7.0.999"
MOCK_MIGRATION = "20260601000001"
OFFICIAL_SHA = support["LEGACY_SHA"]
BREW = Path("/opt/homebrew/opt")


def fingerprint(path):
    with path.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256") if hasattr(hashlib, "file_digest") else None
        if digest is None:
            digest = hashlib.sha256()
            for data in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(data)
    return path.stat().st_size, digest.hexdigest()


def snapshot(folder, ignored=()):
    return {str(item.relative_to(folder)): fingerprint(item) for item in sorted(folder.rglob("*"))
            if item.is_file() and item.relative_to(folder).parts[0] not in ignored}


def release_fixture(folder, releases):
    folder.mkdir()
    rows = []
    for version, digest in releases.items():
        archive = f"redmine-{version}.tar.gz"
        rows.append(f'|/2. redmine-{version} |/2. 2026-12-12 | "{archive}":/releases/{archive} | @{digest}@ |')
        (folder / (archive + ".sha256")).write_text(f"{digest}  {archive}\n", encoding="ascii")
    (folder / "released.txt").write_text("\n".join(rows) + "\n", encoding="ascii")


def mock_archive(official, destination):
    original = f"redmine-{BASE}"
    mock = f"redmine-{MOCK}"
    with tarfile.open(official, "r:gz") as source, tarfile.open(destination, "w:gz") as output:
        changed = False
        for entry in source:
            check(entry.name == original or entry.name.startswith(original + "/"), "公式アーカイブのルートが想定外です")
            data = source.extractfile(entry) if entry.isfile() else None
            if entry.name == original + "/lib/redmine/version.rb":
                rewritten, count = re.subn(rb"(?m)^([ \t]*TINY\s*=\s*)4$", rb"\g<1>999", data.read())
                check(count == 1, "模擬候補のバージョンを書き換えられません")
                data = io.BytesIO(rewritten)
                entry.size = len(rewritten)
                changed = True
            entry.name = mock + entry.name[len(original):]
            if entry.islnk() and entry.linkname.startswith(original + "/"):
                entry.linkname = mock + entry.linkname[len(original):]
            output.addfile(entry, data)
        # A version-only patch would pass even if db:migrate never ran.
        migration = b"class TrialProbe < ActiveRecord::Migration[7.2]\n  def change\n  end\nend\n"
        entry = tarfile.TarInfo(f"{mock}/db/migrate/{MOCK_MIGRATION}_trial_probe.rb")
        entry.size = len(migration)
        output.addfile(entry, io.BytesIO(migration))
    check(changed, "模擬候補にバージョンファイルがありません")


class TrialVerifier:
    def __init__(self, cli, root, logs):
        self.cli = cli
        self.logs = logs
        self.site = TestSite(root / "source", cli)
        self.env = dict(os.environ, LOCALREDMINE_HOME=str(self.site.local),
                        LOCALREDMINE_PREFERENCES_FILE=str(self.site.directory / "preferences.json"),
                        HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1",
                        AppleLanguages="(en)")
        self.case_ports = set()

    def command(self, label, *args, expected=0, timeout=120):
        with (self.logs / (label + ".stderr.log")).open("w", encoding="utf-8") as diagnostics:
            process = subprocess.run([str(x) for x in (self.cli, "--home", self.site.local, *args)],
                                     env=self.env, text=True, stdout=subprocess.PIPE, stderr=diagnostics, timeout=timeout)
        (self.logs / (label + ".stdout.log")).write_text(process.stdout, encoding="utf-8")
        check(process.returncode == expected, f"{label} の終了値 {process.returncode}、期待値 {expected}")
        return process.stdout

    def redmine(self, label, action, site=SITE, *args, **options):
        return self.command(label, "redmine", action, "--site", site, *args, **options)

    def status(self, label, site=SITE):
        return json.loads(self.redmine(label, "status", site, "--json"))

    def sql(self, state, query):
        return run(BREW / "mariadb@11.8/bin/mariadb", "--no-defaults", "--protocol=socket",
                   "--socket=" + state["databaseSocket"], "--batch", "--skip-column-names",
                   "--database=" + state["database"], "--execute=" + query).stdout.strip()

    def source_state(self, state):
        registry = json.loads((self.site.shared / "sites.json").read_text())
        source = next(row for row in registry if row["id"] == SITE)
        workspace = self.site.local / "redmine" / SITE
        database = run(BREW / "mariadb@11.8/bin/mariadb-dump", "--no-defaults", "--protocol=socket",
                       "--socket=" + state["databaseSocket"], "--single-transaction", "--skip-lock-tables",
                       "--skip-comments", "--skip-dump-date", state["database"]).stdout
        return (source, state["services"], state["supervisorPID"], state["ports"], state["lanSettings"],
                snapshot(workspace / "config"), snapshot(workspace / "app", ("log", "tmp")), snapshot(workspace / "attachments"),
                snapshot(workspace / "secrets"), fingerprint(workspace / "state/install.json"),
                snapshot(self.site.shared / "redmine-backups"), hashlib.sha256(database.encode()).hexdigest())

    def check_rails(self, id, state, expected):
        workspace = self.site.local / "redmine" / id
        app = workspace / "app"
        ruby = BREW / "ruby/bin/ruby"
        bundler = BREW / "ruby/bin/bundle"
        env = dict(self.env, HOME=str(workspace), TMPDIR=str(workspace / "tmp"), RAILS_ENV="production",
                   PATH=str(ruby.parent) + ":/usr/bin:/bin:/usr/sbin:/sbin",
                   BUNDLE_GEMFILE=str(app / "Gemfile"), BUNDLE_FROZEN="true", BUNDLE_WITHOUT="development:test",
                   BUNDLE_PATH=str(workspace / "gems"), BUNDLE_APP_CONFIG=str(workspace / "config/bundler"),
                   BUNDLE_USER_HOME=str(workspace / "config/bundler"),
                   LOCALREDMINE_REDMINE_DATABASE=state["database"], LOCALREDMINE_REDMINE_DB_SOCKET=state["databaseSocket"],
                   LOCALREDMINE_REDMINE_DB_SECRET=str(workspace / "secrets/app"),
                   LOCALREDMINE_REDMINE_RAILS_SECRET=str(workspace / "secrets/rails"),
                   LOCALREDMINE_REDMINE_ATTACHMENTS=str(workspace / "attachments"),
                   LOCALREDMINE_REDMINE_CONFIGURATION=str(workspace / "secrets/configuration.json"))
        code = ('puts "TRIAL_CHECK=" + [Redmine::VERSION.to_s, ActionMailer::Base.perform_deliveries, '
                'Setting.webhooks_enabled?, Setting.autofetch_changesets?, Issue.count, Attachment.count].join(",")')
        result = run(ruby, bundler, "exec", "rails", "runner", code, env=env, cwd=app, timeout=180)
        check("TRIAL_CHECK=" + expected in result.stdout.splitlines(), "Rails の版・外部連携・件数が想定外です")

    def trial_ids(self):
        registry = self.site.shared / "sites.json"
        if not registry.is_file():
            return []
        return [row["id"] for row in json.loads(registry.read_text()) if row.get("redmineTrial", {}).get("sourceSite") == SITE]

    def check_removed(self, state):
        workspace = self.site.local / "redmine" / state["site"]
        work = self.site.local / "dumps-staging" / state["trial"]["workName"]
        label = state["launchdLabel"]
        for path in (workspace, work, state["databaseSocket"], Path.home() / "Library/LaunchAgents" / (label + ".plist")):
            check(not os.path.lexists(path), f"削除後に残っています: {path}")
        job = subprocess.run(["/bin/launchctl", "print", f"gui/{os.getuid()}/{label}"],
                             capture_output=True, text=True, timeout=10)
        check(job.returncode != 0 and f'Could not find service "{label}"' in job.stderr,
              f"LaunchAgent の削除を確認できません: {label}")
        for pid in [state.get("supervisorPID"), *state["services"].values()]:
            if pid:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    continue
                raise RuntimeError(f"削除後も PID {pid} が存在します")

    def cleanup(self):
        errors = []
        for index, id in enumerate(self.trial_ids()):
            try:
                self.command(f"cleanup-trial-{index}", "site", "remove", "--id", id)
                check(not (self.site.local / "redmine" / id).exists(), "試行の作業領域が残っています")
            except Exception as error:
                errors.append(str(error))
        try:
            self.site.stop()
        except Exception as error:
            errors.append(str(error))
        for port in self.case_ports:
            with socket.socket() as endpoint:
                if endpoint.connect_ex(("127.0.0.1", port)) == 0:
                    errors.append(f"ポート {port} に待受が残っています")
        check(not errors, "\n".join(errors))

    def verify(self, official, mock, mismatch, gem_cache):
        install_options = ("--gem-cache", gem_cache) if gem_cache else ()
        self.site.directory.mkdir()
        self.command("init", "init", "--shared-root", self.site.shared)
        self.command("create", "site", "create", "--id", SITE, "--kind", "redmine")
        self.redmine("install", "install", SITE, "--archive", official / f"redmine-{BASE}.tar.gz",
                     "--trial-fixture", official, "--locale", "en", "--puma-port", self.site.puma,
                     "--web-port", self.site.web, *install_options, timeout=3800)
        self.site.start()
        project, tracker, issue = self.site.create_ticket()
        for index in range(2):
            self.site.api("POST", "/issues.json", 201, {"issue": {
                "project_id": project, "tracker_id": tracker, "subject": f"Synthetic issue {index}",
            }})
        source = self.status("source-before")
        check(source["version"] == BASE, "元サイトが Redmine 7.0.4 ではありません")
        # Enable settings in the fixture so the trial must actively disable them.
        self.sql(source, "DELETE FROM settings WHERE name IN ('webhooks_enabled','autofetch_changesets'); "
                 "INSERT INTO settings(name,value,updated_on) VALUES "
                 "('webhooks_enabled','1',NOW()),('autofetch_changesets','1',NOW());")
        generation, manifest = self.site.save()
        check(manifest["counts"]["issues"] == 3 and manifest["counts"]["attachments"] == 1, "合成データの件数が不一致")
        self.site.api("POST", "/issues.json", 201, {"issue": {
            "project_id": project, "tracker_id": tracker, "subject": "Added to the source after backup",
        }})
        check(self.site.contents(issue)[0] == 4, "元サイトのバックアップ後のチケットがありません")
        before = self.source_state(self.status("source-after-save"))
        choices = json.loads(self.redmine("list-backups", "trial-backups"))
        check(any(item["id"] == generation and item["createdAt"] for item in choices["backups"]),
              "検証済みバックアップの日時が一覧にありません")
        # Omit --version so the CLI must discover the candidate in the fixture.
        common = ("--generation", generation, "--archive", official / f"redmine-{BASE}.tar.gz",
                  *install_options)

        trial = json.loads(self.redmine("mock-success", "try-update", SITE, *common, "--trial-fixture", mock, timeout=7800))
        id = trial["site"]
        check(id == choices["site"] and trial["backupCreatedAt"], "テストサイト予定 ID またはバックアップ日時が不一致")
        state = self.status("mock-success-status", id)
        trial_ports = {state["ports"]["puma"], state["ports"]["web"]}
        self.case_ports.update(trial_ports)
        check(trial["outcome"] == "succeeded" and trial["stage"] == "smokeCheck" and state["responding"], "模擬候補が起動しません")
        check(trial["generation"] == generation and trial["candidateVersion"] == MOCK, "試行記録が不一致")
        check(trial["counts"]["issues"] == 3 and trial["counts"]["attachments"] == 1, "スモーク確認の件数が不一致")
        check(state["version"] == MOCK and not state["lanSettings"]["enabled"] and not state.get("activeLANURL"), "模擬版または LAN 設定が不一致")
        self.redmine("mock-lan-refused", "lan", id, "--auto", "--enable", expected=1)
        check(not trial_ports.intersection({self.site.puma, self.site.web}), "ポートが元サイトと衝突")
        check(state["databaseSocket"] != source["databaseSocket"] and state["database"] != source["database"], "DB が独立していません")
        base = self.site.local / "redmine"
        for name in ("mariadb", "attachments", "app", "config", "secrets"):
            check(not (base / SITE / name).samefile(base / id / name), f"{name} が元サイトと共用されています")
        probe = f"SELECT COUNT(*) FROM schema_migrations WHERE version='{MOCK_MIGRATION}'"
        check(self.sql(source, probe) == "0" and self.sql(state, probe) == "1", "試行先だけに適用されるはずの DB 移行が不一致")
        check("lrs_trial_" + id in self.sql(state, "SELECT User FROM mysql.global_priv WHERE host='localhost';"), "専用 DB ユーザーがありません")
        # VERSION.to_s includes the official 7.0.4 archive's BRANCH suffix.
        self.check_rails(id, state, MOCK + ".stable,false,false,false,3,1")
        trial_web = TestSite(self.site.directory / "unused", self.cli)
        trial_web.web, trial_web.password = state["ports"]["web"], self.site.password
        trial_web.request("GET", "/login", 200)
        check(trial_web.contents(issue) == (3, hashlib.sha256(BINARY).hexdigest()), "試行先でチケットまたは添付が不一致")
        check(self.source_state(self.status("source-after-success")) == before, "成功後に元サイトまたはバックアップが変化しました")

        self.redmine("mock-bad-sha", "try-update", SITE, *common, "--trial-fixture", mismatch, expected=1, timeout=7800)
        failed_id = next(other for other in self.trial_ids() if other != id)
        failed = self.status("mock-bad-sha-status", failed_id)
        trial_record = failed["trial"]
        check(trial_record["outcome"] == "failed" and trial_record["stage"] == "verifyDownload",
              "アーカイブ不一致が SHA-256 照合の段階で拒否されませんでした")
        check(not failed["services"] and not failed["responding"], "失敗したテストサイトが動作中です")
        check(self.source_state(self.status("source-after-failure")) == before, "失敗後に元サイトまたはバックアップが変化しました")
        for index, target in enumerate((state, failed)):
            self.command(f"remove-trial-{index}", "site", "remove", "--id", target["site"])
            self.check_removed(target)
        check(not self.trial_ids(), "試行の登録が残っています")
        check(self.source_state(self.status("source-after-removal")) == before, "削除後に元サイトまたはバックアップが変化しました")
        print("PASS mock success and SHA-256 failure, unchanged source and backup, both trial sites removed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path, help="disposable SwiftPM debug build of localredmine")
    parser.add_argument("logs", type=Path, help="new directory under /private/tmp for logs")
    parser.add_argument("--archive", type=Path, help="official 7.0.4 archive, verified against the known SHA-256")
    parser.add_argument("--gem-cache", type=Path)
    args = parser.parse_args()
    cli = args.cli.resolve(strict=True)
    logs = args.logs.resolve()
    check(Path("/private/tmp") in cli.parents and cli.parent.name.lower() == "debug" and cli.name == "localredmine",
          "専用 /tmp ビルドルートの debug CLI を指定してください")
    check(Path("/private/tmp") in logs.parents and not logs.exists(), "/tmp 内の新しいログディレクトリを指定してください")
    os.umask(0o077)
    logs.mkdir()
    result = {"redmineSource": BASE, "mockCandidate": MOCK, "outcome": "running"}
    # Under /tmp Foundation enumerates attachments as /private/tmp/...,
    # which fails the backup's strict path prefix check. Use a private (0700)
    # temporary directory on a short, unaliased path for the runtime.
    root = Path(tempfile.mkdtemp(prefix="lrt-", dir="/Users/Shared"))
    verifier = None
    try:
        result["macOS"] = run("/usr/bin/sw_vers").stdout.strip()
        result["ruby"] = run(BREW / "ruby/bin/ruby", "--version").stdout.strip()
        result["mariaDB"] = run(BREW / "mariadb@11.8/bin/mariadbd", "--version").stdout.strip()
        for key in ("macOS", "ruby", "mariaDB"):
            print(result[key], flush=True)
        print(f"Official base {BASE}. Mock candidate {MOCK}. Logs {logs}", flush=True)
        official, mock, mismatch = (root / name for name in ("official", "mock", "mismatch"))
        release_fixture(official, {BASE: OFFICIAL_SHA})
        archive = official / f"redmine-{BASE}.tar.gz"
        if args.archive:
            shutil.copyfile(args.archive.resolve(strict=True), archive)
        else:
            download(archive.name, archive, 256 * 1024 * 1024, 300)
        check(fingerprint(archive)[1] == OFFICIAL_SHA, "公式 7.0.4 アーカイブの SHA-256 が不一致です")
        synthetic = root / f"redmine-{MOCK}.tar.gz"
        mock_archive(archive, synthetic)
        release_fixture(mock, {MOCK: fingerprint(synthetic)[1]})
        release_fixture(mismatch, {MOCK: "0" * 64})
        for folder in (mock, mismatch):
            shutil.copyfile(synthetic, folder / synthetic.name)
        verifier = TrialVerifier(cli, root, logs)
        verifier.verify(official, mock, mismatch, args.gem_cache.resolve(strict=True) if args.gem_cache else None)
        result["outcome"] = "passed"
    except Exception as error:
        result.update(outcome="failed", reason=str(error))
        raise
    finally:
        try:
            if verifier:
                verifier.cleanup()
            shutil.rmtree(root)
        except Exception as error:
            result.update(cleanup="failed", cleanupReason=str(error), runtime=str(root))
            print(f"Cleanup failed. Preserved isolated runtime {root}", flush=True)
            raise
        else:
            result["cleanup"] = "removed"
            print("Isolated services stopped and test data removed.", flush=True)
        finally:
            (logs / "result.json").write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
