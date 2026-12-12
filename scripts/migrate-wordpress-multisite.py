"""Migrate an existing single-network, subdirectory WordPress installation."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

from importlib.util import module_from_spec, spec_from_file_location

# Share the subprocess and path handling with the single-site migration.
spec = spec_from_file_location("single", Path(__file__).with_name("migrate-wordpress-single.py"))
single = module_from_spec(spec)
spec.loader.exec_module(single)

DOMAIN = re.compile(r"""(?m)^([ \t]*define\s*\(\s*['"]DOMAIN_CURRENT_SITE['"]\s*,\s*)['"]([^'"]+)['"](\s*\);[ \t]*)$""")
DB_CONFIG = single.DB_CONFIG


class Migration:
    def __init__(self, args):
        self.home = args.home.resolve()
        self.record = args.record.resolve()
        self.cli = args.cli.resolve()
        settings = json.loads((self.home / "config/local.json").read_text())
        shared = single.configured_path(settings["sharedRoot"])
        self.brew = single.configured_path(settings["brewPrefix"])
        self.site, self.site_dir = single.registered_wordpress(shared, args.site, multisite=True)
        if self.site.get("multisiteDomain") != f'localhost:{settings["sitePort"]}':
            raise RuntimeError("現在のサイト用ポートに一致するマルチサイト定義が必要です")
        self.id = self.site["id"]
        self.database = self.site["database"]
        self.domain = self.site["multisiteDomain"]
        self.source = args.source_domain
        self.config = self.site_dir / "wp-config.php"
        if self.config.is_symlink() or not self.config.is_file():
            raise RuntimeError("wp-config.php が通常のファイルではありません")
        configured = DB_CONFIG in self.config.read_text()
        original = self.home / "backups" / f"{self.id}-multisite-wp-config.php" if configured else self.config
        single.require_config_database(original, self.database, multisite=True)
        if args.migration is not None:
            job = args.migration.resolve()
        else:
            jobs = [folder for folder in (self.home / "migration").glob("mamp-*")
                    if (folder / "original" / (self.database + ".sql")).is_file()]
            if len(jobs) != 1:
                raise RuntimeError("対象 DB の移行ジョブを一意に特定できません。--migration で指定してください")
            job = jobs[0]
        single.require_job_database(job, self.database)
        self.path = f'/{self.site["path"]}/'
        self.php = next((line.split("\t")[2] for line in single.run([self.cli, "--home", self.home, "php", "list"]).splitlines()[1:]
                         if line.split("\t")[0] == self.site["php"]), None)
        if self.php is None or not re.fullmatch(r"localhost(?::[0-9]+)?", self.source) or self.source == self.domain:
            raise RuntimeError("PHP 系列または移行元ドメインの指定を確認してください")

    def configure(self, *, finish=False):
        if self.config.is_symlink() or not self.config.is_file():
            raise RuntimeError("wp-config.php は通常ファイルである必要があります")
        original_info = self.config.stat()
        original = self.config.read_bytes()
        revised = original.decode("utf-8")
        domains = list(DOMAIN.finditer(revised))
        if len(domains) != 1 or domains[0][2] != self.source:
            raise RuntimeError("wp-config.php の既存ネットワークドメインが一致しません")
        for key, value in {"MULTISITE": "true", "SUBDOMAIN_INSTALL": "false",
                           "PATH_CURRENT_SITE": repr(self.path), "SITE_ID_CURRENT_SITE": "1",
                           "BLOG_ID_CURRENT_SITE": "1"}.items():
            if not re.search(rf"""(?m)^\s*define\s*\(\s*['"]{key}['"]\s*,\s*{re.escape(value)}\s*\);""", revised):
                raise RuntimeError(f"wp-config.php の {key} が対象ネットワークと一致しません")
        if finish:
            if DB_CONFIG not in revised:
                raise RuntimeError("先に configure を実行してください")
            revised = DOMAIN.sub(lambda match: f"{match[1]}'{self.domain}'{match[3]}", revised)
        else:
            revised = single.rewrite_config(revised)
            backup = self.home / "backups" / f"{self.id}-multisite-wp-config.php"
            if backup.exists():
                if backup.is_symlink() or backup.read_bytes() != original:
                    raise RuntimeError("wp-config.php と既存の退避ファイルが一致しません")
            else:
                with backup.open("xb") as handle:
                    handle.write(original)
                backup.chmod(0o400)
        fd, name = tempfile.mkstemp(prefix="wp-config.localredmine-", suffix=".php", dir=self.site_dir)
        stage = Path(name)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(revised)
                handle.flush()
                os.fsync(handle.fileno())
            single.run([self.php, "-n", "-l", stage])
            stage.chmod(stat.S_IMODE(original_info.st_mode))
            if self.config.stat().st_mtime_ns != original_info.st_mtime_ns or self.config.read_bytes() != original:
                raise RuntimeError("wp-config.php が実行中に更新されました")
            stage.replace(self.config)
        finally:
            stage.unlink(missing_ok=True)

    def query(self, sql):
        password = json.loads((self.home / "config/accounts.json").read_text())["sites"][self.id]
        env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "MYSQL_PWD": password}
        command = self.brew / "opt/mariadb@11.8/bin/mariadb"
        return [line.split("\t") for line in single.run_database_client(self.home, self.cli, [
            command, "--no-defaults", "--protocol=socket", f'--socket={self.home / "run/mariadb.sock"}',
            f"--user={self.database}", "--batch", "--skip-column-names", "--", self.database,
        ], stdin=sql, env=env).splitlines()]

    def snapshot(self, domain):
        network = self.query("SELECT id,domain,path FROM wp_site ORDER BY id;")
        if network != [["1", domain, self.path]]:
            raise RuntimeError("wp_site が対象のネットワークと一致しません")
        meta = self.query("SELECT meta_value FROM wp_sitemeta WHERE site_id=1 AND meta_key='siteurl';")
        base = f"http://{domain}{self.path}"
        if meta != [[base]]:
            raise RuntimeError("wp_sitemeta.siteurl が対象の URL と一致しません")
        blogs = self.query("SELECT blog_id,domain,path,public,archived,deleted,spam FROM wp_blogs WHERE site_id=1 ORDER BY blog_id;")
        if not blogs or blogs[0][:3] != ["1", domain, self.path]:
            raise RuntimeError("メインサイトを特定できません")
        table_names = {row[0] for row in self.query("SHOW TABLES;")}
        sites = []
        for blog_id, host, path, public, archived, deleted, spam in blogs:
            if not re.fullmatch(r"[1-9][0-9]*", blog_id) or host != domain or not path.startswith(self.path):
                raise RuntimeError("ドメインまたはパスが異なるサブサイトがあります")
            prefix = "wp_" if blog_id == "1" else f"wp_{blog_id}_"
            missing = {prefix + suffix for suffix in ("options", "posts", "postmeta")} - table_names
            if missing:
                raise RuntimeError(f"blog_id {blog_id} の主要テーブルがありません")
            urls = dict(self.query(f"SELECT option_name,option_value FROM {prefix}options WHERE option_name IN ('siteurl','home');"))
            guid_rows = self.query(f"SELECT ID,SHA2(guid,256) FROM {prefix}posts ORDER BY ID;")
            guid_digest = hashlib.sha256(json.dumps(guid_rows).encode()).hexdigest()
            for key in ("siteurl", "home"):
                if urls.get(key, "").rstrip("/") != f"http://{domain}{path}".rstrip("/"):
                    raise RuntimeError(f"blog_id {blog_id} の {key} が対象の URL と一致しません")
            sites.append(dict(blog_id=blog_id, domain=host, path=path, public=public, archived=archived,
                              deleted=deleted, spam=spam, guid_sha256=guid_digest, **urls))
        return dict(network=network[0], network_siteurl=meta[0][0], sites=sites)

    def wp(self, *args):
        env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "LC_ALL": "C",
               "LOCALREDMINE_SITE_CONFIG": str(self.home / "config" / f"db-{self.id}.php"),
               "WP_CLI_DISABLE_AUTO_CHECK_UPDATE": "1"}
        prefix = [self.php, "-d", "display_errors=stderr", self.brew / "bin/wp",
                  f"--path={self.site_dir}", f"--url=http://{self.source}{self.path}"]
        return single.run_wp_client(self.home, self.cli, self.site_dir, prefix, ("--skip-plugins", "--skip-themes", *args),
                                    env, database=self.database)

    def replace(self, *, dry_run):
        source_url = f"http://{self.source}{self.path.rstrip('/')}"
        target_url = f"http://{self.domain}{self.path.rstrip('/')}"
        steps = [
            (re.escape(source_url) + r"(?=[/?#\s\"'<>]|$)", target_url,
             ("--network", "--all-tables-with-prefix")),
            ("^" + re.escape(self.source) + "$", self.domain,
             ("wp_site", "wp_blogs", "--include-columns=domain")),
        ]
        result = []
        for old, new, extra in steps:
            args = ["search-replace", old, new, *extra, "--regex", "--regex-delimiter=~",
                    "--skip-columns=guid", "--format=table"]
            if dry_run:
                args.append("--dry-run")
            lines = self.wp(*args).splitlines()
            if not lines or lines[0] != "Table\tColumn\tReplacements\tType":
                raise RuntimeError("WP-CLI の置換件数表を確認できません")
            counts = []
            for line in lines[1:]:
                if line.startswith("Success: "):
                    continue
                skipped = re.fullmatch(r"(wp_[A-Za-z0-9_]+)\t\tskipped\t", line)
                if skipped:
                    table = skipped[1]
                    columns = self.query(
                        f"SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() "
                        f"AND TABLE_NAME='{table}' AND DATA_TYPE IN "
                        "('char','varchar','tinytext','text','mediumtext','longtext') AND COLUMN_NAME <> 'guid';"
                    )
                    for (column,) in columns:
                        if not re.fullmatch(r"\w+", column) or self.query(
                            f"SELECT COUNT(*) FROM `{table}` WHERE LOCATE('{source_url}', `{column}`) > 0;"
                        ) != [["0"]]:
                            raise RuntimeError(f"WP-CLI が省略した {table} に置換候補があります")
                    counts.append(dict(table=table, column="", replacements=0, skipped=True))
                    continue
                match = re.fullmatch(r"(\w+)\t(\w+)\t([0-9]+)\t(?:PHP|SQL)", line)
                if not match:
                    raise RuntimeError("WP-CLI の置換件数表に未対応の行があります")
                if int(match[3]):
                    counts.append(dict(table=match[1], column=match[2], replacements=int(match[3])))
            result.append(sorted(counts, key=lambda row: (row["table"], row["column"])))
        return result

    def write_record(self, name, value):
        with (self.record / name).open("x") as handle:
            json.dump(value, handle, indent=2, ensure_ascii=False)
            handle.write("\n")

    def run(self, phase):
        if phase != "configure":
            if DB_CONFIG not in self.config.read_text():
                raise RuntimeError("先に configure を実行してください")
            single.require_local_database(self.home, self.id, self.database)
        status = json.loads(single.run([self.cli, "--home", self.home, "status", "--json"]))
        if any(item["service"] == "apache" and item["alive"] for item in status["services"]):
            raise RuntimeError("先に Apache を停止してから移行してください")
        if phase == "configure":
            self.configure()
        elif phase == "inspect":
            self.write_record("network-before.json", self.snapshot(self.source))
        elif phase == "plan":
            self.snapshot(self.source)
            self.write_record("search-replace-plan.json", self.replace(dry_run=True))
        elif phase == "apply":
            before = self.snapshot(self.source)
            planned = json.loads((self.record / "search-replace-plan.json").read_text())
            if any((self.record / name).exists() for name in ("search-replace-applied.json", "network-after.json")):
                raise RuntimeError("適用済みの記録があります。状態を確認してください")
            if planned != self.replace(dry_run=True):
                raise RuntimeError("置換件数が確認済みの dry-run と一致しません")
            applied = self.replace(dry_run=False)
            self.write_record("search-replace-applied.json", applied)
            if planned != applied:
                raise RuntimeError("実行時の置換件数が dry-run と一致しません")
            after = self.snapshot(self.domain)
            if [row["guid_sha256"] for row in before["sites"]] != [row["guid_sha256"] for row in after["sites"]]:
                raise RuntimeError("置換前後の投稿 GUID が一致しません")
            self.write_record("network-after.json", after)
            self.configure(finish=True)


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=["configure", "inspect", "plan", "apply"])
    parser.add_argument("--home", type=Path, required=True)
    parser.add_argument("--migration", type=Path, help="対象 DB のダンプを含む MAMP 移行ジョブ")
    parser.add_argument("--record", type=Path, required=True)
    parser.add_argument("--cli", type=Path, required=True)
    parser.add_argument("--site", default="wordpress")
    parser.add_argument("--source-domain", default="localhost")
    args = parser.parse_args()
    try:
        Migration(args).run(args.phase)
    except (RuntimeError, OSError, ValueError, KeyError) as error:
        print(f"マルチサイト移行を中断しました（{error if isinstance(error, RuntimeError) else type(error).__name__}）",
              file=sys.stderr)
        raise SystemExit(1)
