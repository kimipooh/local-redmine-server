import base64
import gzip
import hashlib
import html
from http.client import HTTPException
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import tempfile
from urllib.parse import urlencode, urlsplit

# Share the same absolute WP-CLI/PHP resolution and loopback HTTP requests as migration.
import importlib.util

spec = importlib.util.spec_from_file_location("migration", Path(__file__).with_name("migrate-wordpress-single.py"))
migration = importlib.util.module_from_spec(spec)
spec.loader.exec_module(migration)
SITE, HOME, SHARED = migration.SITE, migration.HOME, migration.SHARED
localredmine, wp, http = migration.localredmine, migration.wp, migration.http


def require(test, message):
    if not test:
        raise RuntimeError(message)


def read_manifest(folder, id):
    return json.loads((folder / f"{id}.json").read_text())


def dump_has_service_data(path, passwords):
    quoted = re.compile(rb"""'(?:\\.|''|[^'\\])*'|"(?:\\.|""|[^"\\])*" """.strip())
    schemas = rb"(?:mysql|information_schema|performance_schema|sys)"
    identifier = rb"(?:`" + schemas + rb"`|\b" + schemas + rb"\b)"
    forbidden = re.compile(rb"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:USER|ROLE)\b"
                           rb"|\b(?:GRANT|REVOKE)\s+[^;]+\b(?:ON|TO|FROM)\b"
                           rb"|\b(?:USE|DATABASE)\s+" + identifier + rb"|" + identifier + rb"\s*\.", re.I)
    with gzip.open(path, "rb") as handle:
        for line in handle:
            if any(secret in line for secret in passwords) or forbidden.search(quoted.sub(b"''", line)):
                return True
    return False


class Browser:
    def __init__(self, port):
        self.port = port
        self.cookies = {}

    def request(self, path, method="GET", payload=None, content_type=None):
        headers = {"Cookie": "; ".join(f"{key}={value}" for key, value in self.cookies.items())}
        if content_type:
            headers["Content-Type"] = content_type
        status, headers, body = http(self.port, path, method, payload, headers)
        for name, header in headers.items():
            if name.lower() == "set-cookie":
                pair = header.split(";", 1)[0]
                key, value = pair.split("=", 1)
                self.cookies[key] = value
        return status, headers, body

    def login(self, username, password):
        status, _, _ = self.request(f"/{SITE}/wp-login.php")
        require(status == 200, f"ログイン画面の HTTP 状態 {status}")
        target = f"http://localhost:{self.port}/{SITE}/wp-admin/"
        form = urlencode({"log": username, "pwd": password, "wp-submit": "Log In",
                          "redirect_to": target, "testcookie": 1})
        status, headers, _ = self.request(f"/{SITE}/wp-login.php", "POST", form,
                                          "application/x-www-form-urlencoded")
        require(status in (302, 303) and urlsplit(headers.get("Location", "")).path == f"/{SITE}/wp-admin/",
                f"ログイン後の HTTP 状態 {status}")
        status, _, body = self.request(f"/{SITE}/wp-admin/")
        require(status == 200 and b"wp-admin-bar-my-account" in body, "ログイン済み管理画面にアクセスできません")

    def upload(self, filename, contents):
        status, _, body = self.request(f"/{SITE}/wp-admin/media-new.php")
        require(status == 200, "管理画面のメディア追加ページを開けません")
        text = html.unescape(body.decode("utf-8", errors="replace"))
        nonce = re.search(r'["\']_wpnonce["\']\s*:\s*["\']([A-Za-z0-9]+)["\']', text)
        require(nonce is not None, "画像アップロード用の nonce が見つかりません")
        boundary = secrets.token_hex(16)
        payload = bytearray()
        for name, value in {"action": "upload-attachment", "_wpnonce": nonce[1]}.items():
            payload.extend(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n{value}\r\n'.encode())
        payload.extend(f'--{boundary}\r\nContent-Disposition: form-data; name="async-upload"; filename="{filename}"\r\n'
                       'Content-Type: image/gif\r\n\r\n'.encode())
        payload.extend(contents)
        payload.extend(f"\r\n--{boundary}--\r\n".encode())
        status, _, data = self.request(f"/{SITE}/wp-admin/async-upload.php", "POST",
                                        bytes(payload), f"multipart/form-data; boundary={boundary}")
        require(status == 200, f"管理画面のアップロードが HTTP {status}")
        response = json.loads(data)
        require(response.get("success") and response["data"].get("id"), "管理画面のアップロードが失敗しました")
        return str(response["data"]["id"])


class Verification:
    def __init__(self):
        os.umask(0o077)
        self.settings = json.loads((HOME / "config/local.json").read_text())
        configured = migration.configured_path(self.settings["sharedRoot"]).resolve()
        require(configured.samefile(SHARED), "入力元のデータ保存フォルダ が一致しません")
        definition, source_site = migration.registered_wordpress(configured, SITE)
        require(definition["path"] == SITE and definition["php"] == "8.3", "入力元のサイト定義が一致しません")
        source_dumps = configured / "db-dumps" / SITE
        manifests = [json.loads(path.read_text()) for path in source_dumps.glob("*.json")]
        roots = [row for row in manifests if row.get("parent") is None and row.get("complete")]
        require(len(roots) == 1, "入力元の初回世代を一意に特定できません")
        id = roots[0]["id"]
        require(roots[0].get("site") == SITE and roots[0].get("database") == definition["database"]
                and re.fullmatch(r"[A-Za-z0-9_-]+", id), "初回世代と登録のサイト・DB 名が一致しません")
        manifest, archive = (source_dumps / (id + ext) for ext in [".json", ".sql.gz"])
        require(manifest == manifest.resolve() and archive == archive.resolve() and archive.is_file()
                and manifest.is_file() and read_manifest(source_dumps, id) == roots[0],
                "初回世代とコピー元のマニフェスト・ダンプが一致しません")
        self.first = id
        migration.require_local_wp_config(source_site)
        self.definition, self.source_site, self.source_dumps = definition, source_site, source_dumps
        base = Path.home() / "Documents/LocalRedmine-verify"
        base.mkdir(exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="s2-", dir=base))
        self.a, self.b, self.shared = (self.root / name for name in ("home-a", "home-b", "shared"))
        self.site = self.shared / "htdocs" / SITE
        self.dumps = self.shared / "db-dumps" / SITE
        self.homes = []
        self.port = self.settings["sitePort"]
        self.series = "8.3"
        self.image = base64.b64decode("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")
        self.marker = secrets.token_hex(6)
        self.history = self.root / "verification.txt"
        self.report(f"検証記録 {self.history}")

    def report(self, message):
        print(message, flush=True)
        with self.history.open("a") as file:
            file.write(message + "\n")

    def cli(self, home, *args, success=True):
        return localredmine(home, *args, success=success)

    def wordpress(self, home, *args, **kwargs):
        return wp(home, self.site, self.series, *args, **kwargs)

    def check_database(self, home):
        migration.require_effective_database(home, self.site, self.series, self.definition["database"])

    def initialize(self):
        require(not any(item["alive"] for item in json.loads(self.cli(HOME, "status", "--json"))["services"]),
                "入力元の Local Redmine Server のサービスを保存・停止してから試験してください")
        for home in (self.a, self.b):
            self.cli(home, "init", "--shared-root", self.shared)
            self.homes.append(home)
            config = home / "config/local.json"
            settings = json.loads(config.read_text())
            for name in ("sitePort", "healthPort"):
                settings[name] = self.settings[name]
            config.write_text(json.dumps(settings))
        require(not any((self.b / "mariadb").iterdir()), "Mac B の MariaDB は初期化済みです")
        migration.run(["/bin/cp", "-cRp", self.source_site, self.site])
        migration.require_local_wp_config(self.site)
        if not (self.site / "wp-config.php~").exists():
            (self.site / "wp-config.php~").write_text("LocalWeb synthetic configuration backup\n")
        (self.shared / "sites.json").write_text(json.dumps([self.definition]))
        self.dumps.mkdir()
        for suffix in (".json", ".sql.gz"):
            shutil.copy2(self.source_dumps / f"{self.first}{suffix}", self.dumps / f"{self.first}{suffix}")
        self.report(f"PASS 入力元のサイトファイル・初回世代 {self.first} を隔離コピー、Mac B の DB 未初期化")

    def current(self, home):
        return json.loads((home / "state" / f"{SITE}.json").read_text())

    def published(self, home, *, parent):
        output = self.cli(home, "save", SITE)
        state = self.current(home)
        id = state["generation"]
        require(not state["unsaved"] and "同期完了" in output and id in output, "save の結果が不一致")
        require(read_manifest(self.dumps, id).get("parent") == parent, "親世代が不一致")
        services = json.loads(self.cli(home, "status", "--json"))["services"]
        require(not any(item["alive"] for item in services), "save 後にサービスが残っています")
        return id

    def assert_asset(self, home, attachment, expected):
        require(self.wordpress(home, "post", "get", attachment, "--field=post_type") == "attachment",
                "DB に画像の添付がありません")
        relative = self.wordpress(home, "post", "meta", "get", attachment, "_wp_attached_file")
        uploads = self.site / "wp-content/uploads"
        path = (uploads / relative).resolve()
        require(path.is_relative_to(uploads.resolve()) and path.read_bytes() == expected, "uploads の実ファイルが不一致")
        status, _, body = http(self.port, f"/{SITE}/wp-content/uploads/{relative}")
        require(status == 200 and body == expected, "添付ファイルを HTTP で取得できません")

    def check_upload_path(self, home):
        value = self.wordpress(home, "eval", "echo wp_get_upload_dir()['basedir'];")
        folder = self.site / "wp-content/uploads"
        require(Path(value).resolve() == folder.resolve() and folder.resolve().is_relative_to(self.site.resolve()),
                "WordPress のアップロード先が検証サイトの uploads 外を指しています")

    def mac_a(self):
        migration.require_no_db_dropin(self.site)
        self.cli(self.a, "start", SITE)
        self.check_database(self.a)
        for config in ("wp-config.php", "wp-config.php~"):
            require(http(self.port, f"/{SITE}/{config}", "HEAD")[0] == 403, "WordPress 設定の HTTP 公開を拒否できません")
        require(self.current(self.a)["generation"] == self.first, "初回世代を復元できません")
        self.username = "localweb_stage2_" + self.marker
        self.password = secrets.token_urlsafe(25)
        self.wordpress(self.a, "user", "create", self.username, self.username + "@example.invalid",
                       "--role=administrator", "--prompt=user_pass", stdin=self.password + "\n")
        browser = Browser(self.port)
        browser.login(self.username, self.password)
        self.title = "LocalWeb Stage 2 " + self.marker
        self.post = self.wordpress(self.a, "post", "create", "--post_type=post",
                                   f"--post_title={self.title}", "--post_content=Synthetic content.",
                                   "--post_status=publish", "--porcelain")
        file = self.root / f"stage2-a-{self.marker}.gif"
        file.write_bytes(self.image)
        self.check_upload_path(self.a)
        self.attachment = self.wordpress(self.a, "media", "import", file, f"--post_id={self.post}",
                                         f"--user={self.username}", "--porcelain")
        self.assert_asset(self.a, self.attachment, self.image)
        self.permalink = self.wordpress(self.a, "post", "url", self.post)
        self.simulate_save_failure()
        self.one = self.published(self.a, parent=self.first)
        require(self.one == self.pending_save, "保存の再試行で世代 ID が変わりました")
        self.report("PASS Mac A 起動・HTTP ログイン・投稿・合成画像・保存と DB 停止")

    def simulate_save_failure(self):
        folder = self.dumps.parent
        offline = self.shared / "withheld-dumps"
        folder.rename(offline)
        try:
            error = self.cli(self.a, "save", SITE, success=False)
            require("未保存" in error, "保存失敗が未保存として表示されません")
            state = self.current(self.a)
            require(state["unsaved"] and state["generation"] == self.first, "保存失敗でローカル状態が変わりました")
            self.pending_save = state["pending"]["id"]
        finally:
            offline.rename(folder)
        sql = f"{self.pending_save}.sql.gz"
        shutil.copy2(self.a / "dumps-staging" / sql, self.dumps / sql)
        require("同期未完了" in self.cli(self.a, "sync", "status", SITE), "保存途中のダンプを識別できません")
        self.report("PASS 保存失敗で未保存を表示、次の save で同じ発行を再試行")

    def mac_b(self):
        self.cli(self.b, "start", SITE)
        self.check_database(self.b)
        require(self.current(self.b)["generation"] == self.one, "Mac B に最新世代が復元されていません")
        require(self.wordpress(self.b, "post", "get", self.post, "--field=post_title") == self.title,
                "Mac A で追加した投稿がありません")
        self.assert_asset(self.b, self.attachment, self.image)
        self.cli(self.b, "site", "set-php", "--id", SITE, "--php", "8.6")
        self.series = "8.6"
        self.check_database(self.b)
        version = migration.verify_http(self.b, self.port, self.permalink, self.series)
        browser = Browser(self.port)
        browser.login(self.username, self.password)
        self.check_upload_path(self.b)
        second = browser.upload("stage2-b-" + self.marker + ".gif", self.image)
        self.assert_asset(self.b, second, self.image)
        self.two = self.published(self.b, parent=self.one)
        self.report(f"PASS Mac B 初回復元・投稿と添付引き継ぎ・PHP {version}・ログイン・画像アップロード・保存")

    def blocked(self, home, reason):
        output = self.cli(home, "start", SITE, success=False)
        require(reason in output, f"起動失敗の診断に {reason} がありません")
        status = self.cli(home, "sync", "status", SITE)
        require(reason in status, f"同期状況に {reason} がありません")
        code, _, _ = http(self.port, f"/{SITE}/")
        require(code == 403, f"起動不可のサイトが公開されています（HTTP {code}）")

    def fault(self, id, contents, *, manifest=True, correct=True, parent=None):
        archive = self.dumps / f"{id}.sql.gz"
        archive.write_bytes(gzip.compress(contents))
        if manifest:
            record = read_manifest(self.dumps, self.two)
            record.update(id=id, parent=parent or self.two, size=archive.stat().st_size,
                          sha256=hashlib.sha256(archive.read_bytes()).hexdigest() if correct else "0" * 64)
            (self.dumps / f"{id}.json").write_text(json.dumps(record))

    def clear_fault(self, id):
        for suffix in (".sql.gz", ".json"):
            (self.dumps / f"{id}{suffix}").unlink(missing_ok=True)

    def broken_generations(self):
        for id, kwargs, reason in [
            ("incomplete", {"manifest": False}, "同期未完了"),
            ("bad-hash", {"correct": False}, "SHA-256 が一致しません"),
            ("bad-size", {}, "サイズまたは SHA-256 が一致しません"),
        ]:
            self.fault(id, b"synthetic", **kwargs)
            if id == "bad-size":
                record = read_manifest(self.dumps, id)
                record["size"] += 1
                (self.dumps / f"{id}.json").write_text(json.dumps(record))
            self.blocked(self.a, reason)
            require(self.current(self.a)["generation"] == self.one, "破損世代でローカル世代が変わりました")
            self.clear_fault(id)
        self.report("PASS マニフェストなし・サイズ不一致・ハッシュ不一致で復元拒否と HTTP 403")
        self.fault("sql-error", b"CREATE TABLE partial_restore (id INT);\nINVALID SQL;\n-- Dump completed\n")
        self.blocked(self.a, "SQL の復元に失敗")
        require(self.current(self.a)["generation"] == self.one, "途中失敗でローカル世代が変わりました")
        require(self.wordpress(self.a, "post", "get", self.post, "--field=post_title") == self.title,
                "SQL 途中失敗で直前の DB が使えません")
        partial = self.wordpress(self.a, "eval", """global $wpdb;
            echo $wpdb->get_var("SELECT COUNT(*) FROM information_schema.TABLES
                WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'partial_restore'");""")
        require(partial == "0", "SQL 途中失敗のテーブルが直前の DB に残りました")
        self.clear_fault("sql-error")
        self.cli(self.a, "stop")
        self.report("PASS 正しいハッシュの SQL 途中失敗でロールバック、直前 DB を確認")

    def divergence(self):
        # Both roots work offline from the same parent, even though they share the local
        # verification mirror. Raw stop keeps the dirty state and frees the host ports.
        for home, value in [(self.a, "mac-a"), (self.b, "mac-b")]:
            self.cli(home, "start", SITE)
            self.check_database(home)
            require(self.current(home)["generation"] == self.two, "分岐試験の共通の親が不一致")
            self.wordpress(home, "option", "update", "localweb_stage2_branch", value)
            self.cli(home, "stop")
        left = self.published(self.a, parent=self.two)
        self.blocked(self.b, "未保存のローカル作業")
        require(self.wordpress(self.b, "option", "get", "localweb_stage2_branch") == "mac-b",
                "Mac B の未保存作業が上書きされました")
        self.report("PASS 未保存のローカル作業と新世代の競合で自動上書き拒否")
        right = self.published(self.b, parent=self.two)
        self.blocked(self.a, "分岐")
        require(left != right and all((self.dumps / f"{id}.sql.gz").is_file() for id in (left, right)),
                "分岐した双方のダンプを保持できません")
        self.cli(self.a, "restore", SITE, "--generation", left)
        self.cli(self.a, "start", SITE)
        require(self.wordpress(self.a, "option", "get", "localweb_stage2_branch") == "mac-a",
                "明示選択の分岐復元が反映されません")
        resolved = self.published(self.a, parent=left)
        require(read_manifest(self.dumps, resolved).get("supersedes") == [right],
                "採用しなかった先頭が supersedes にありません")
        require(all((self.dumps / f"{id}.sql.gz").is_file() for id in (left, right)),
                "分岐解消後に元のダンプが残っていません")
        require(self.current(self.b)["generation"] == right, "Mac B の分岐元世代が不一致")
        self.cli(self.b, "start", SITE)
        require(self.current(self.b)["generation"] == resolved, "Mac B が分岐解消後の世代を自動復元しません")
        require(self.wordpress(self.b, "option", "get", "localweb_stage2_branch") == "mac-a",
                "Mac B に選択した分岐の値が反映されません")
        self.cli(self.b, "stop")
        self.report("PASS 分岐を検出、明示選択後の保存で両ダンプを保持、Mac B が選択した内容を自動復元")

    def no_service_secrets(self):
        passwords = []
        for home in self.homes:
            accounts = json.loads((home / "config/accounts.json").read_text())
            passwords += [value.encode() for value in [accounts["admin"], accounts["monitor"], *accounts["sites"].values()]]
        for path in self.dumps.glob("*.sql.gz"):
            require(not dump_has_service_data(path, passwords),
                    "共有ダンプにシステム DB・ユーザー・DB サービス認証情報の疑いがあります")
        self.report("PASS 全共有ダンプのシステム DB・DB ユーザー・認証情報検査")

    def finish(self):
        for home in self.homes:
            self.cli(home, "stop")
            services = json.loads(self.cli(home, "status", "--json"))["services"]
            require(not any(item["alive"] for item in services), "検証サービスの終了を確認できません")


if __name__ == "__main__":
    try:
        migration.require_source()
    except ValueError as error:
        raise SystemExit(str(error))
    check = Verification()
    error = None
    try:
        require(migration.cli_path().is_file(), "先に scripts/swiftpm.sh build を実行してください")
        check.initialize()
        check.mac_a()
        check.mac_b()
        check.broken_generations()
        check.divergence()
        check.no_service_secrets()
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError, HTTPException) as failure:
        error = failure
        check.report(f"FAIL {failure}")
    finally:
        try:
            check.finish()
        except (RuntimeError, OSError, subprocess.SubprocessError) as failure:
            error = failure
            check.report(f"FAIL 停止確認 {failure}")
    check.report("総合 FAIL" if error else "総合 PASS")
    raise SystemExit(1 if error else 0)
