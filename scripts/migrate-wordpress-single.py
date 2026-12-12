import argparse
from contextlib import contextmanager
import fcntl
from functools import lru_cache
from http.client import HTTPConnection, HTTPException
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
from urllib.parse import unquote, urlsplit

SITE = os.environ.get("LOCALREDMINE_SITE_ID", "")
HOME = Path(os.environ.get("LOCALREDMINE_HOME", "~/Documents/LocalRedmine")).expanduser()
# Supply the data folder for this Mac via LOCALREDMINE_SHARED_ROOT.
SHARED = Path(os.environ.get("LOCALREDMINE_SHARED_ROOT", "")).expanduser()


def require_source():
    if not os.environ.get("LOCALREDMINE_SHARED_ROOT"):
        raise ValueError("LOCALREDMINE_SHARED_ROOT にデータ保存フォルダを指定してください")
    if not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", SITE):
        raise ValueError("LOCALREDMINE_SITE_ID に登録済みのサイト ID を指定してください")


def configured_path(value):
    url = urlsplit(value)
    if url.scheme != "file" or url.netloc not in ("", "localhost"):
        raise RuntimeError("ローカル設定のファイル URL が不正です")
    return Path(unquote(url.path))


def registered_wordpress(shared, site_id, *, multisite=False):
    if not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", site_id):
        raise RuntimeError("サイト ID が不正です")
    rows = json.loads((shared / "sites.json").read_text())
    matches = [row for row in rows if row["id"] == site_id]
    if len(matches) != 1:
        raise RuntimeError("サイト ID を一意に特定できません")
    row = matches[0]
    path, database = row.get("path") or "", row.get("database") or ""
    if (row.get("kind") != "wordpress" or bool(row.get("multisiteDomain")) != multisite
            or not re.fullmatch(r"[a-z][a-z0-9_-]{0,63}", database)
            or not all(re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", part) for part in path.split("/"))):
        raise RuntimeError("登録の WordPress 種別・パス・DB 名を照合できません")
    folder = shared.resolve() / "htdocs" / path
    if folder != folder.resolve() or not folder.is_dir():
        raise RuntimeError("登録のパスを実フォルダと照合できません")
    for other in rows:
        if other is row:
            continue
        other_path = other["path"].casefold().split("/")
        parts = path.casefold().split("/")
        length = min(len(parts), len(other_path))
        if other_path[:length] == parts[:length] or other.get("database") == database:
            raise RuntimeError("他サイトとパスまたは DB 名が重複しています")
    return row, folder


DB_CONFIG = """$localweb_config_path = getenv('LOCALREDMINE_SITE_CONFIG');
if (!$localweb_config_path || !is_readable($localweb_config_path)) {
    http_response_code(503);
    exit('Local Redmine Server の DB 設定が見つかりません。');
}
$localweb_database = require $localweb_config_path;
define('DB_NAME', $localweb_database['database']);
define('DB_USER', $localweb_database['user']);
define('DB_PASSWORD', $localweb_database['password']);
define('DB_HOST', 'localhost:' . $localweb_database['socket']);
unset($localweb_config_path, $localweb_database);"""


def active_matches(pattern, source):
    # Ignore definitions appearing in comments or quoted PHP strings.
    tokens = r"""'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|/\*[\s\S]*?\*/|//[^\r\n]*|\#[^\r\n]*"""
    spans = [m.span() for m in re.finditer(tokens, source)]

    return [m for m in re.finditer(pattern, source, re.M | re.I)
            if not any(start <= m.start() < end for start, end in spans)]


def config_literals(source):
    name = r"""define\s*\(\s*(['"])(DB_NAME|DB_USER|DB_PASSWORD|DB_HOST)\1\s*,\s*"""
    literal = r"""('(?:\\[^\r\n]|[^'\\\r\n])*'|"[^"\\$\r\n]*")\s*\)\s*;"""
    definitions = active_matches(r"^[ \t]*" + name + literal + r"(?=[ \t]*(?://[^\r\n]*|\#[^\r\n]*)?\r?$)", source)
    if ("<<<" in source or len(active_matches(r"\b" + name, source)) != 4 or len(definitions) != 4
            or {m[2] for m in definitions} != {"DB_NAME", "DB_USER", "DB_PASSWORD", "DB_HOST"}):
        raise RuntimeError("wp-config.php の DB 定数4件を文字列リテラルとして照合できません")
    return definitions


def require_config_database(file, database, *, multisite=False):
    if file.is_symlink() or not file.is_file():
        raise RuntimeError("DB 名の照合に必要な設定原本がありません")
    source = file.read_text()
    # Commented examples must not establish the network type.
    code = re.sub(r"""'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|/\*[\s\S]*?\*/|//[^\r\n]*|\#[^\r\n]*""",
                  lambda m: m[0] if m[0][0] in "'\"" else " ", source)
    flags = re.findall(r"""(?im)\bdefine\s*\(\s*['"]MULTISITE['"]\s*,\s*([^;]+?)\s*\)\s*;""", code)
    if flags or multisite:
        if [flag.lower() for flag in flags] != (["true"] if multisite else ["false"]):
            raise RuntimeError("登録の単一サイト・マルチサイト種別が wp-config.php と一致しません")
    elif re.search(r"""(?i)\bdefine\s*\(\s*['"](?:VHOST|SUBDOMAIN_INSTALL|SUNRISE)['"]""", code):
        raise RuntimeError("wp-config.php のネットワーク種別を照合できません")
    value = next(m[3][1:-1] for m in config_literals(source) if m[2] == "DB_NAME")
    if value != database:
        raise RuntimeError("登録と wp-config.php の DB 名が一致しません")


def rewrite_config(source):
    matches = config_literals(source)
    raw = next(m[3][1:-1] for m in matches if m[2] == "DB_PASSWORD")
    password = re.sub(r"\\(['\\])", r"\1", raw)
    revised = source
    for index, match in reversed(list(enumerate(matches))):
        revised = revised[:match.start()] + (DB_CONFIG if index == 0 else "") + revised[match.end():]
    if len(password) >= 5 and (password in revised or raw in revised):
        raise RuntimeError("書き換え後の wp-config.php に移行元の DB パスワードが残っています")
    return revised


def require_local_database(home, site_id, database):
    local = home / "config" / f"db-{site_id}.php"
    if (local.is_symlink() or not local.is_file()
            or re.findall(r"""(?m)^\s*'database'\s*=>\s*'([^']+)',\s*$""", local.read_text()) != [database]):
        raise RuntimeError("利用中のローカル DB 接続先を照合できません")


def require_job_database(job, database):
    sql = job / "original" / (database + ".sql")
    sums = job / "original/SHA256SUMS"
    if (sql.resolve() != sql or not sql.is_file() or sums.resolve() != sums or not sums.is_file()
            or len(re.findall(r"(?m)^[0-9a-f]{64}  " + re.escape(sql.name) + "$", sums.read_text())) != 1):
        raise RuntimeError("登録の DB 名を移行ジョブのダンプ一覧と照合できません")


def require_no_db_dropin(site):
    try:
        (site / "wp-content/db.php").lstat()
    except FileNotFoundError:
        return
    raise RuntimeError("独自の DB 接続を使う wp-content/db.php があるため中止します")


def require_local_wp_config(site):
    require_no_db_dropin(site)
    config = site / "wp-config.php"
    if config.is_symlink() or not config.is_file():
        raise RuntimeError("wp-config.php が通常のファイルではありません")
    source = config.read_text()
    blocks = active_matches(re.escape(DB_CONFIG), source)
    constants = active_matches(r"""\bdefine\s*\(\s*['"]DB_(?:HOST|NAME|USER|PASSWORD)['"]""", source)
    if (len(blocks) != 1 or blocks[0][0] != DB_CONFIG or len(constants) != 4
            or not all(blocks[0].start() < m.start() < blocks[0].end() for m in constants)):
        raise RuntimeError("wp-config.php の DB 接続先がローカル設定を使うことを確認できません")


def require_effective_database(home, site, series, database):
    def run_probe(*args):
        return wp(home, site, series, "--skip-plugins", "--skip-themes", *args)

    check_wp_target(home, site, database, run_probe)


def check_wp_target(home, site, database, run_probe):
    require_no_db_dropin(site)
    # Check the evaluated configuration before starting the WordPress DB layer.
    # SHORTINIT loads wpdb without starting ordinary plugins, cron or themes.
    command = """WP_CLI::add_command('localredmine-db-target', static function ($args) {
        global $wpdb, $table_prefix;
        $content = defined('WP_CONTENT_DIR') ? WP_CONTENT_DIR : ABSPATH . 'wp-content';
        if (DB_NAME !== $args[0] || strpos(DB_HOST, 'localhost:/') !== 0
            || realpath(substr(DB_HOST, strlen('localhost:'))) !== $args[1]
            || file_exists($content . '/db.php') || is_link($content . '/db.php')
            || (defined('SHORTINIT') && !SHORTINIT)) {
            return;
        }
        if (!defined('SHORTINIT')) { define('SHORTINIT', true); }
        require ABSPATH . 'wp-settings.php';
        $row = $wpdb->get_row('SELECT DATABASE(), @@socket, @@datadir', ARRAY_N);
        if (is_array($row) && count($row) === 3 && is_string($row[1]) && is_string($row[2])
            && substr($row[1], 0, 1) === '/' && substr($row[2], 0, 1) === '/') {
            echo json_encode([$row[0], realpath($row[1]), realpath($row[2])]);
        }
    }, ['when' => 'after_wp_config_load']);"""
    root = home.resolve()
    expected = [database, str(root / "run/mariadb.sock")]
    output = run_probe("--exec=" + command, "localredmine-db-target", *expected)
    try:
        target = json.loads(output)
    except ValueError:
        target = None
    if target != expected + [str(root / "mariadb")]:
        raise RuntimeError("WordPress の実効 DB 名・ソケット・データ領域が想定の接続先と一致しません")


@lru_cache(maxsize=1)
def cli_path():
    swiftpm = Path(__file__).resolve().with_name("swiftpm.sh")
    bin_path = subprocess.check_output([swiftpm, "build", "--show-bin-path"], text=True).strip()
    return Path(bin_path) / "localredmine"


def localredmine(home, *args, success=True):
    return run([cli_path(), "--home", home, *args], success=success)


def run(args, *, success=True, env=None, stdin=None, pass_fds=()):
    process = subprocess.run(args, input=stdin, capture_output=True, text=True, env=env, timeout=240, pass_fds=pass_fds)
    if (process.returncode == 0) != success:
        # WP-CLI and database errors can include configuration or site data.
        raise RuntimeError(f"{Path(args[0]).name} の終了コード {process.returncode}（期待: {'成功' if success else '失敗'}）")
    return process.stdout if success else process.stderr


@contextmanager
def verified_database_lock(home, cli):
    # Retain the operation lock in the child too, including if this driver exits early.
    lock = os.open(home / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        check = subprocess.run([cli, "--home", home, "migrate", "check-datadir"],
                               capture_output=True, text=True, timeout=15)
        if check.returncode:
            raise RuntimeError(check.stderr.strip() or "MariaDB のデータ領域を確認できません")
        yield lock
    finally:
        os.close(lock)


def run_database_client(home, cli, args, **options):
    with verified_database_lock(home, cli) as lock:
        return run(args, pass_fds=(lock,), **options)


def run_wp_client(home, cli, site, prefix, args, env, *, database=None, stdin=None):
    with verified_database_lock(home, cli) as lock:
        if database is not None:
            require_local_wp_config(site)

            def run_probe(*command):
                return run([*prefix, "--skip-plugins", "--skip-themes", *command], env=env, pass_fds=(lock,))

            check_wp_target(home, site, database, run_probe)
        return run([*prefix, *args], env=env, stdin=stdin, pass_fds=(lock,))


def php_cli(home, series):
    formula = next((line.split("\t")[2] for line in localredmine(home, "php", "list").splitlines()[1:]
                    if line.split("\t")[0] == series), None)
    if formula is None:
        raise RuntimeError(f"PHP {series} の CLI が見つかりません")
    return formula


def wp(home, site, series, *args, stdin=None, database=None):
    settings = json.loads((home / "config/local.json").read_text())
    prefix = configured_path(settings["brewPrefix"])
    config = home / "config" / f"db-{SITE}.php"
    env = {"HOME": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C", "LOCALREDMINE_SITE_CONFIG": str(config),
           "WP_CLI_DISABLE_AUTO_CHECK_UPDATE": "1"}
    try:
        command = [php_cli(home, series), "-d", "display_errors=stderr", prefix / "bin/wp", f"--path={site}"]
        return run_wp_client(home, cli_path(), site, command, args, env, database=database, stdin=stdin).strip()
    except RuntimeError as error:
        operation = next(arg for arg in args if isinstance(arg, str) and not arg.startswith("--"))
        raise RuntimeError(f"WP-CLI {operation}: {error}") from error


def http(port, path, method="GET", payload=None, headers=None):
    conn = HTTPConnection("127.0.0.1", port, timeout=25)
    try:
        conn.request(method, path, body=payload, headers={"Host": f"localhost:{port}", **(headers or {})})
        response = conn.getresponse()
        return response.status, response.headers, response.read()
    finally:
        conn.close()


class HTTPVerificationError(RuntimeError):
    def __init__(self, series, version, top, page, admin):
        super().__init__(f"PHP {series}: HTTP トップ={top} 投稿={page} 管理画面={admin}")
        self.cells = (series, version or "未取得", str(top), str(page), str(admin))


def verify_http(home, port, permalink, series, path=None):
    path = path or SITE
    top, _, _ = http(port, f"/{path}/")
    page, _, _ = http(port, urlsplit(permalink).path)
    admin, headers, _ = http(port, f"/{path}/wp-admin/")
    status = json.loads(localredmine(home, "status", "--json"))
    version = next(site.get("version", "") for site in status["sites"] if site["id"] == SITE)
    if top != 200 or page != 200 or admin not in (301, 302, 303, 307, 308) or "wp-login.php" not in headers.get("Location", ""):
        raise HTTPVerificationError(series, version, top, page, admin)
    if not version.startswith(series + "."):
        raise RuntimeError(f"PHP {series}: Apache の PHP バージョンかパーマリンクを確認できません")
    return version


def configure(home, site):
    config = site / "wp-config.php"
    if config.is_symlink() or not config.is_file():
        raise RuntimeError("wp-config.php が通常のファイルではありません")
    original = config.read_bytes()
    text = original.decode("utf-8")
    marker = DB_CONFIG
    if marker in text:
        if not (home / "backups" / f"{SITE}-wp-config.php").is_file():
            raise RuntimeError("wp-config.php の原本バックアップがありません")
        return
    revised = rewrite_config(text)
    backup = home / "backups" / f"{SITE}-wp-config.php"
    if backup.exists():
        if backup.is_symlink() or backup.read_bytes() != original:
            raise RuntimeError("既存バックアップと wp-config.php の原本が異なります")
    else:
        with backup.open("xb") as handle:
            handle.write(original)
        backup.chmod(0o400)
    fd, name = tempfile.mkstemp(prefix=".localredmine-wp-config-", suffix=".php", dir=site)
    stage = Path(name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(revised)
            handle.flush()
            os.fsync(handle.fileno())
        run([php_cli(home, "8.3"), "-n", "-l", stage])
        if config.is_symlink() or config.read_bytes() != original:
            raise RuntimeError("wp-config.php が実行中に変わりました")
        stage.chmod(stat.S_IMODE(config.stat().st_mode))
        stage.replace(config)
    finally:
        stage.unlink(missing_ok=True)


def url_pattern(source, destination):
    def bounded(url, trailing_slash=False):
        literal = re.escape(url)
        slash = r"(?:/(?=\z))?" if trailing_slash else ""
        plain = literal + slash + r'(?=[/?#\s"<>]|\z)'
        quoted = "(?<=')" + literal + r"(?='(?:\)|\s|/?>|\z))"
        parenthesized = r"(?<=\()" + literal + r"(?=\))"
        return f"(?:{plain}|{quoted}|{parenthesized})"

    base = source.rstrip("/")
    guard = f"(?!{bounded(destination)})" if destination.startswith(base) and destination != base else ""
    return guard + bounded(base, source.endswith("/"))


def migrate(home, shared, job, phase):
    settings = json.loads((home / "config/local.json").read_text())
    port = settings["sitePort"]
    if not configured_path(settings["sharedRoot"]).samefile(shared):
        raise RuntimeError("ローカル root の共有先が一致しません")
    row, site = registered_wordpress(shared, SITE)
    require_no_db_dropin(site)
    require_job_database(job, row["database"])
    config = site / "wp-config.php"
    if config.is_symlink() or not config.is_file():
        raise RuntimeError("wp-config.php が通常のファイルではありません")
    configured = DB_CONFIG in config.read_text()
    require_config_database(home / "backups" / f"{SITE}-wp-config.php" if configured else config, row["database"])
    if phase != "configure":
        if not configured:
            raise RuntimeError("先に configure を実行してください")
        require_local_database(home, SITE, row["database"])
        require_local_wp_config(site)
        require_effective_database(home, site, "8.3", row["database"])
    if phase == "configure":
        configure(home, site)
        return
    notes = job / "NOTES.md"
    old = {wp(home, site, "8.3", "--skip-plugins", "--skip-themes", "option", "get", option)
           for option in ("home", "siteurl")}
    path = row["path"]
    url = f"http://localhost:{port}/{path}"
    originals = sorted(old - {url}, key=len, reverse=True)
    for source in originals:
        parsed = urlsplit(source)
        if (parsed.scheme not in ("http", "https") or not parsed.hostname or parsed.username is not None
                or parsed.password is not None or parsed.query or parsed.fragment or re.search(r"[\s\x00-\x1f]", source)):
            raise RuntimeError("既存 URL を検証できません")
    for number, source in enumerate(originals, 1):
        args = ("--skip-plugins", "--skip-themes", "search-replace", url_pattern(source, url), url,
                "--regex", "--all-tables-with-prefix", "--skip-columns=guid", "--format=count")
        record = job / f"wp-search-replace-{number}.txt"
        with record.open("w") as handle:
            for label, flags in [("試行", ("--dry-run",)), ("実行", ())]:
                try:
                    output = wp(home, site, "8.3", *args, *flags, database=row["database"])
                except RuntimeError as error:
                    code = re.search(r"終了コード (-?[0-9]+)", str(error))
                    handle.write(f"{label}: 終了コード {code[1] if code else '不明'}、置換件数 不明\n")
                    raise
                count = output if re.fullmatch(r"[0-9]{1,18}", output) else "不明"
                handle.write(f"{label}: 終了コード 0、置換件数 {count}\n")
    urls = [wp(home, site, "8.3", "--skip-plugins", "--skip-themes", "option", "get", key)
            for key in ("home", "siteurl")]
    if urls != [url, url]:
        raise RuntimeError("置換後の home と siteurl が一致しません")
    posts = wp(home, site, "8.3", "--skip-plugins", "--skip-themes", "post", "list", "--post_type=post",
               "--post_status=publish", "--posts_per_page=1", "--field=ID")
    if not posts.isdecimal():
        raise RuntimeError("既存の公開投稿を取得できません")
    permalink = wp(home, site, "8.3", "--skip-plugins", "--skip-themes", "post", "url", posts)
    parsed = urlsplit(permalink)
    if not parsed.path.startswith(f"/{path}/") or parsed.path.rstrip("/") == f"/{path}" or "p=" in parsed.query:
        raise RuntimeError("実在する rewrite パーマリンクを取得できません")
    report = [f"# {SITE} 動作確認", "",
              f"home と siteurl は {url}。WP-CLI の dry-run 記録後、サイトの prefix を持つテーブルを処理し、GUID は保持しました。",
              "", "| PHP 系列 | Apache の PHP_VERSION | トップ | 投稿 | wp-admin |", "| --- | --- | --- | --- | --- |"]
    log_offset = {p: p.stat().st_size for p in (home / "logs").glob("*.log")}
    failures = []
    try:
        for series in ("8.3", "8.6", "8.2"):
            localredmine(home, "site", "set-php", "--id", SITE, "--php", series)
            try:
                version = verify_http(home, port, permalink, series, path)
                report.append(f"| {series} | {version} | 200 | 200 | ログインへ誘導 |")
                print(f"PASS PHP {series} / PHP_VERSION {version} / トップ・投稿・管理画面", flush=True)
            except HTTPVerificationError as error:
                report.append("| " + " | ".join(error.cells) + " |")
                failures.append(str(error))
                print(f"FAIL {error}", flush=True)
    finally:
        localredmine(home, "site", "set-php", "--id", SITE, "--php", "8.3")
    report.extend(["", "## PHP ログ", ""])
    for path in sorted((home / "logs").glob("*.log")):
        with path.open("rb") as handle:
            handle.seek(log_offset.get(path, 0))
            contents = handle.read().decode("utf-8", errors="replace")
        findings = {}
        for line in contents.splitlines():
            match = re.search(r"\bPHP (Warning|Fatal error|Parse error|Deprecated|Notice):", line, re.IGNORECASE)
            if match:
                source = re.search(r"\bwp-content/(?:plugins|themes)/[A-Za-z0-9_-]+", line)
                key = (match[1], source[0] if source else "コアまたは場所不明")
                findings[key] = findings.get(key, 0) + 1
        if findings:
            for (kind, source), count in sorted(findings.items()):
                report.append(f"- {path.name} / {kind} / {source} / {count} 件")
        else:
            report.append(f"- {path.name} / 該当なし")
    commented = len(re.findall(r"(?im)^\s*#\s*php_(?:flag|value)\b", (site / ".htaccess").read_text()))
    report.extend(["", "## .htaccess", "", f"サイト直下にコメント化された php_flag・php_value が {commented} 件。"])
    (job / "WORDPRESS.md").write_text("\n".join(report) + "\n")
    with notes.open("a") as handle:
        handle.write("\nURL 置換の記録は wp-search-replace-*.txt。Apache、PHP、WordPress の確認は WORDPRESS.md。\n")
    if failures:
        raise RuntimeError("HTTP 検証の失敗を WORDPRESS.md に記録しました")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("phase", choices=["configure", "check"])
    parser.add_argument("--migration", type=Path, required=True)
    args = parser.parse_args()
    try:
        require_source()
    except ValueError as error:
        parser.error(str(error))
    job = args.migration.resolve()
    if job.parent != (HOME / "migration").resolve() or not (job / "NOTES.md").is_file():
        parser.error("LocalWeb/migration/mamp-* のダンプ済みディレクトリを指定してください")
    try:
        migrate(HOME, SHARED, job, args.phase)
    except (RuntimeError, OSError, subprocess.SubprocessError, HTTPException) as error:
        raise SystemExit(str(error))
