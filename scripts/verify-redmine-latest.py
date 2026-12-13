import argparse
import base64
import hashlib
from html.parser import HTMLParser
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
import tarfile
import urllib.parse


OFFICIAL = "https://www.redmine.org/releases/"
SUPPORTED_SERIES = {(7, 0)}  # RedmineDistribution.supportedSeries
LEGACY_ZIP = "fd064c62b5489bb4409b2f795e03b5d550502f1ea4d29c0c5c2a4fba76699338"
LEGACY_SHA = "0dbe5ecee80f68df2719e4c46f8cc956000c158ef609e56cde408eddeee533a5"
SITE = "latest-verification"
BINARY = bytes(range(256)) * 4


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def log(message):
    print(message, flush=True)


def run(*args, timeout=120, **options):
    outcome = subprocess.run(list(map(str, args)), capture_output=True, text=True, timeout=timeout, **options)
    if outcome.returncode:
        raise RuntimeError(f"{Path(args[0]).name} 終了コード {outcome.returncode} {outcome.stderr.strip()[-800:]}")
    return outcome


def download(name, output, limit, seconds):
    response = run("/usr/bin/curl", "-q", "--proto", "=https", "--fail", "--silent", "--show-error",
                   "--max-filesize", str(limit), "--max-time", str(seconds),
                   "--output", output, "--write-out", "%{http_code}", OFFICIAL + name, timeout=seconds + 5)
    check(response.stdout == "200" and output.stat().st_size <= limit, f"{name} の HTTP 応答またはサイズが不正")


def official_release(root):
    index = root / "released.txt"
    download(index.name, index, 512 * 1024, 25)
    pattern = re.compile(r'^\|/2\.\s+redmine-(\d+\.\d+\.\d+)\s+\|/2\.\s+\d{4}-\d\d-\d\d\s+'
                         r'\|\s+"redmine-\1\.tar\.gz":/releases/redmine-\1\.tar\.gz\s+\|\s+@([0-9a-f]{64})@\s+\|$')
    rows = [(match.group(1), match.group(2), line) for line in index.read_text().splitlines()
            if (match := pattern.fullmatch(line)) and tuple(map(int, match[1].split(".")[:2])) in SUPPORTED_SERIES]
    check(rows, "対応系列の安定版が公式一覧にありません")
    version, digest, line = max(rows, key=lambda row: (tuple(map(int, row[0].split("."))), row[0]))
    name = f"redmine-{version}.tar.gz"
    sidecar = root / (name + ".sha256")
    download(sidecar.name, sidecar, 1024, 25)
    check(sidecar.read_text().splitlines() == [f"{digest}  {name}"], "公式 SHA-256 が一致しません")
    log("公式の選択行 " + line)
    log(f"公式 SHA-256 {digest} {name}")
    return version, digest


def ports():
    with socket.socket() as puma, socket.socket() as web:
        for endpoint in (puma, web):
            endpoint.bind(("127.0.0.1", 0))
        return tuple(endpoint.getsockname()[1] for endpoint in (puma, web))


class Forms(HTMLParser):
    def __init__(self, html, action):
        super().__init__()
        self.action = action
        self.match = False
        self.fields = {}
        self.feed(html.decode("utf-8", errors="replace"))

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "form":
            self.match = urllib.parse.urlsplit(attrs.get("action", "")).path == self.action
        if self.match and tag == "input" and attrs.get("type") == "hidden" and attrs.get("name"):
            self.fields[attrs["name"]] = attrs.get("value", "")

    def handle_endtag(self, tag):
        if tag == "form":
            self.match = False


class TestSite:
    def __init__(self, directory, cli):
        self.directory = directory
        self.local = directory / "local"
        self.shared = directory / "shared"
        self.cli = cli
        self.puma, self.web = ports()
        self.password = "Trial9!" + secrets.token_urlsafe(24)
        self.cookies = {}
        self.started = False

    def command(self, *args, timeout=120):
        settings = dict(os.environ, LOCALREDMINE_HOME=str(self.local),
                        LOCALREDMINE_PREFERENCES_FILE=str(self.directory / "preferences.json"),
                        HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1")
        return run(self.cli, "--home", self.local, *args, timeout=timeout, env=settings)

    def redmine(self, action, *args, timeout=120):
        return self.command("redmine", action, "--site", SITE, *args, timeout=timeout)

    def install(self, archive=None):
        self.directory.mkdir()
        self.command("init", "--shared-root", self.shared)
        self.command("site", "create", "--id", SITE, "--kind", "redmine")
        options = ("--archive", archive) if archive else ()
        output = self.redmine("install", "--puma-port", str(self.puma), "--web-port", str(self.web),
                              *options, timeout=3800)
        for line in output.stderr.splitlines():
            selected = (re.fullmatch(r"Installing Redmine ([0-9]+\.[0-9]+\.[0-9]+)\.", line)
                        or re.fullmatch(r"Redmine ([0-9]+\.[0-9]+\.[0-9]+) を導入します。", line))
            if selected:
                log("CLI 選択表示 " + line)
                return selected[1]
        return ""

    def status(self):
        return json.loads(self.redmine("status", "--json").stdout)

    def start(self):
        self.started = True
        self.redmine("start", timeout=120)
        check(self.status()["responding"], "Redmine が応答していません")
        self.request("GET", "/login", 200)
        log(f"GET /login HTTP 200 ({self.directory.name})")

    def request(self, method, path, expected, *, fields=None, data=None, api=False, content_type="application/json"):
        headers = {}
        if api:
            credentials = base64.b64encode(("admin:" + self.password).encode()).decode()
            headers.update(Authorization="Basic " + credentials, **{"Content-Type": content_type})
        else:
            headers["Cookie"] = "; ".join(f"{key}={value}" for key, value in self.cookies.items())
        if fields is not None:
            headers["Content-Type"] = "application/x-www-form-urlencoded"
            data = urllib.parse.urlencode(fields)
        if isinstance(data, dict):
            data = json.dumps(data).encode()
        connection = http.client.HTTPConnection("127.0.0.1", self.web, timeout=15)
        try:
            connection.request(method, path, data, headers)
            response = connection.getresponse()
            body = response.read()
            if response.status != expected:
                details = ""
                if api and path == "/issues.json" and response.status == 422:
                    details = " " + ", ".join(json.loads(body).get("errors", []))
                raise RuntimeError(f"{method} {path} HTTP {response.status}、期待値 {expected}{details}")
            if not api:
                for name, value in response.getheaders():
                    if name.lower() == "set-cookie":
                        key, cookie = value.split(";", 1)[0].split("=", 1)
                        self.cookies[key] = cookie
            return body
        finally:
            connection.close()

    def submit(self, path, values, form_page=None):
        page = self.request("GET", form_page or path, 200)
        fields = Forms(page, urllib.parse.urlsplit(path).path).fields
        check("authenticity_token" in fields, f"{path} のフォームが見つかりません")
        self.request("POST", path, 302, fields=fields | values)

    def api(self, method, path, code=200, data=None, content_type="application/json"):
        return self.request(method, path, code, data=data, api=True, content_type=content_type)

    def create_ticket(self):
        login = Forms(self.request("GET", "/login", 200), "/login").fields
        check("authenticity_token" in login, "管理者ログインフォームが見つかりません")
        self.request("POST", "/login", 302, fields=login | {"username": "admin", "password": "admin"})
        self.submit("/my/password", {"password": "admin", "new_password": self.password,
                                    "new_password_confirmation": self.password})
        self.cookies.clear()
        self.submit("/login", {"username": "admin", "password": self.password})
        self.submit("/settings/edit?tab=integrations", {"settings[rest_api_enabled]": "1"},
                    "/settings?tab=integrations")
        tracker = json.loads(self.api("GET", "/trackers.json"))["trackers"][0]["id"]
        project = json.loads(self.api("POST", "/projects.json", 201, {"project": {
            "identifier": "synthetic", "name": "Synthetic", "is_public": False,
            "enabled_module_names": ["issue_tracking"], "tracker_ids": [tracker],
        }}))["project"]["id"]
        upload = json.loads(self.api("POST", "/uploads.json", 201, BINARY, "application/octet-stream"))["upload"]["token"]
        issue = json.loads(self.api("POST", "/issues.json", 201, {"issue": {
            "project_id": project, "tracker_id": tracker, "subject": "Synthetic attachment", "description": "Test fixture",
            "uploads": [{"token": upload, "filename": "fixture.bin", "content_type": "application/octet-stream"}],
        }}))["issue"]["id"]
        return project, tracker, issue

    def contents(self, issue_id):
        total = json.loads(self.api("GET", "/issues.json?status_id=*"))["total_count"]
        issue = json.loads(self.api("GET", f"/issues/{issue_id}.json?include=attachments"))["issue"]
        check(len(issue["attachments"]) == 1, "添付件数が一致しません")
        url = urllib.parse.urlsplit(issue["attachments"][0]["content_url"])
        return total, hashlib.sha256(self.api("GET", url.path)).hexdigest()

    def save(self):
        result = json.loads(self.redmine("save", timeout=600).stdout)
        check(result["published"], "世代の共有先への発行に失敗")
        generation = result["generation"]["id"]
        archive = self.shared / "redmine-backups" / SITE / (generation + ".redmine.tar.gz")
        with tarfile.open(archive) as bundle:
            manifest = json.load(bundle.extractfile("manifest.json"))
        return generation, manifest

    def roundtrip(self, cli, version, digest, legacy=False):
        project, tracker, issue = self.create_ticket()
        expected = (1, hashlib.sha256(BINARY).hexdigest())
        check(self.contents(issue) == expected, "復元前のチケットまたは添付が不一致")
        generation, manifest = self.save()
        check(manifest["versions"]["redmine"] == version and manifest["counts"]["issues"] == 1, "世代記録の版または件数が不一致")
        check(manifest.get("distributionSHA256") == (None if legacy else digest), "世代記録の配布物 SHA-256 が不一致")
        log(f"世代 {generation} 版 {version} SHA-256 {manifest.get('distributionSHA256', '旧形式のため項目なし')}")
        self.api("POST", "/issues.json", 201, {"issue": {
            "project_id": project, "tracker_id": tracker, "subject": "Created after snapshot",
        }})
        check(self.contents(issue)[0] == 2, "世代保存後の変更が見つかりません")
        self.stop()
        self.cli = cli
        result = json.loads(self.redmine("restore", "--generation", generation, timeout=600).stdout)
        check(result["counts"] == manifest["counts"], "復元時のテーブル件数が一致しません")
        journal = self.local / "redmine" / SITE / "state/install.json"
        creation = json.loads(journal.read_text())["creationId"]
        previous = Path(urllib.parse.unquote(urllib.parse.urlsplit(result["backup"]).path))
        check(previous.parent == self.local / "backups" / "redmine", "復元前データの保存先が試験対象外です")
        workspace = previous / "workspace"
        short_name = hashlib.sha256(f"{workspace}/{SITE}/{creation}".encode()).hexdigest()[:24]
        candidate_socket_directory = Path("/private/tmp") / f"lrs-r-{os.getuid()}-{short_name}"
        check(not candidate_socket_directory.exists(), "復元候補の試験用ソケットディレクトリが残っています")
        self.start()
        check(self.status()["version"] == version and self.contents(issue) == expected, "復元後の版、チケットまたは添付が不一致")
        log(f"復元一致 {self.directory.name} チケット件数 {expected[0]} 添付 SHA-256 {expected[1]}")
        return project, tracker, issue

    def full_roundtrip(self, ticket, version, digest):
        project, tracker, issue = ticket
        expected = self.contents(issue)
        settings = self.local / "redmine" / SITE / "app/config/settings.yml"
        original_settings = settings.read_bytes()
        customized_settings = original_settings + b"\n# Same-site restore verification fixture\n"
        settings.write_bytes(customized_settings)
        recorded = json.loads(self.command("site-backup", "create", "--site", SITE, timeout=600).stdout)
        settings.write_bytes(original_settings)
        generation = recorded["generations"][0]["generation"]
        archive = self.local / "backups" / "full" / generation / "generation.lws"
        with archive.open("rb") as container:
            check(container.read(6) == b"LWSB1\n", "サイト全体バックアップのヘッダーが不正です")
            size = int.from_bytes(container.read(8), "big")
            check(0 < size <= 32 * 1024 * 1024, "サイト全体バックアップのマニフェストが過大です")
            data = container.read(size)
            check(hashlib.sha256(data).digest() == container.read(32), "サイト全体バックアップのマニフェストが不一致")
            manifest = json.loads(data)["redmine"]
        check(manifest["version"] == version and manifest["distributionSHA256"] == digest,
              "サイト全体バックアップの版または配布物の SHA-256 が不一致")
        self.api("POST", "/issues.json", 201, {"issue": {
            "project_id": project, "tracker_id": tracker, "subject": "Created after full backup",
        }})
        self.command("site-backup", "restore", "--site", SITE, "--generation", generation, "--allow-gem-download",
                     timeout=800)
        self.request("GET", "/login", 200)
        check(self.contents(issue) == expected, "サイト全体バックアップ復元後のチケットまたは添付が不一致")
        check(settings.read_bytes() == customized_settings, "サイト全体バックアップから config/settings.yml の変更が復元されませんでした")
        log(f"サイト全体バックアップ {generation} 版 {version} SHA-256 {digest} チケット件数 {expected[0]} 添付 SHA-256 {expected[1]}")
        log("サイト全体バックアップの config/settings.yml は保存時のカスタマイズと一致")

    def stop(self):
        if not self.started:
            return
        self.redmine("stop")
        state = self.status()
        check(not state["agentInstalled"] and not state["agentLoaded"] and not state["services"]
              and not state.get("supervisorPID"), "試験用プロセスまたは LaunchAgent が残っています")
        db_socket = Path(state["databaseSocket"])
        check(not db_socket.exists(), "試験用 DB ソケットが残っています")
        for port in (self.puma, self.web):
            with socket.socket() as endpoint:
                check(endpoint.connect_ex(("127.0.0.1", port)) != 0, f"試験用ポート {port} が使用中です")
        if (db_socket.parent.parent == Path("/private/tmp") and db_socket.parent.exists()
                and db_socket.parent.name.startswith(f"lrs-r-{os.getuid()}-")):
            db_socket.parent.rmdir()
        self.started = False
        log(f"事後確認 {self.directory.name} プロセス、待受、ソケット、LaunchAgent は 0 件")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("cli", type=Path)
    parser.add_argument("legacy_zip", type=Path)
    parser.add_argument("slot", type=Path)
    args = parser.parse_args()
    slot = args.slot.resolve(strict=True)
    test_root = (Path.home() / "lws-test").resolve(strict=True)
    check(slot.parent == test_root and args.slot == slot and not any(slot.iterdir()), "空の隔離フォルダを指定してください")
    cli = args.cli.resolve(strict=True)
    check(test_root in cli.parents, "CLI は試験用ビルドルートから指定してください")
    archive = args.legacy_zip.resolve(strict=True)
    check(hashlib.sha256(archive.read_bytes()).hexdigest() == LEGACY_ZIP, "旧 1.0.0 ZIP の SHA-256 が不一致")
    stages = []
    completed = False
    try:
        version, digest = official_release(slot)
        latest = TestSite(slot / "latest", cli)
        stages.append(latest)
        progress = latest.install()
        check(version == progress, "新規作成の CLI に選択版の表示がありません")
        registration = json.loads((latest.shared / "sites.json").read_text())[0]["redmine"]
        journal = json.loads((latest.local / "redmine" / SITE / "state/install.json").read_text())
        check(all(record["version"] == version and record["distributionSHA256"] == digest for record in (registration, journal)),
              "登録または作成ジャーナルの版と配布物 SHA-256 が不一致")
        log(f"登録とジャーナル {version} {digest}")
        latest.start()
        ticket = latest.roundtrip(cli, version, digest)
        latest.full_roundtrip(ticket, version, digest)
        latest.stop()

        expanded = slot / "legacy-app"
        run("/usr/bin/ditto", "-x", "-k", archive, expanded)
        old_cli, = expanded.glob("*.app/Contents/MacOS/localredmine")
        legacy_archive = slot / "redmine-7.0.4.tar.gz"
        download(legacy_archive.name, legacy_archive, 256 * 1024 * 1024, 300)
        check(hashlib.sha256(legacy_archive.read_bytes()).hexdigest() == LEGACY_SHA, "旧版配布物の SHA-256 が不一致")
        legacy = TestSite(slot / "legacy", old_cli)
        stages.append(legacy)
        legacy.install(legacy_archive)
        legacy.start()
        legacy.roundtrip(cli, "7.0.4", LEGACY_SHA, legacy=True)
        legacy.stop()
        completed = True
    finally:
        for site in stages:
            site.stop()
        if completed:
            shutil.rmtree(slot)


if __name__ == "__main__":
    main()
