#!/bin/bash
set -euo pipefail
umask 077
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
cli="${1:-$("$repo/scripts/swiftpm.sh" build --show-bin-path)/localredmine}"
exec /usr/bin/python3 - "$cli" "$repo/scripts/migrate-wordpress-single.py" <<'PY'
import contextlib
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import runpy
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time

cli = Path(sys.argv[1]).resolve()
run_database_client = runpy.run_path(sys.argv[2])["run_database_client"]
base = Path.home() / "Documents/LocalRedmine-verify"
base.mkdir(parents=True, exist_ok=True)
if base.resolve() != base:
    sys.exit("FAIL 検証ルートがシンボリックリンクです")
test_root = Path(tempfile.mkdtemp(prefix="run-", dir=base))
local = test_root / "local"
shared = test_root / "shared"
history = test_root / "result.txt"
environment = {**os.environ, "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1"}
master_groups = set()
failure = False
initialized = False
versions = {}
series_by_site = {"php82": "8.2", "php83": "8.3", "php86": "8.6"}
all_services = {"apache", "mariadb", *(f"php-fpm-{series}" for series in series_by_site.values())}
blocked_ports = {80, 8888, 8889, 8080, 3306, 9000}


def say(message):
    print(message, flush=True)
    with history.open("a", encoding="utf-8") as log:
        print(message, file=log)


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def run(args, *, env=environment, stdin=None, success=True, timeout=65):
    result = subprocess.run([str(word) for word in args], env=env, input=stdin,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, timeout=timeout, errors="replace")
    if (result.returncode == 0) != success:
        label = Path(args[0]).name
        if Path(args[0]) == cli:
            # CLI diagnostics omit secrets. SQL client output is never relayed.
            label += " " + result.stderr.strip()[:600]
        raise AssertionError(f"{label} の終了コード {result.returncode} が想定外")
    return result.stdout


def localredmine(*args, success=True):
    return run([cli, "--home", local, *args], success=success)


def status():
    result = json.loads(localredmine("status", "--json"))
    services = {item["service"]: item for item in result["services"]}
    master_groups.update(item["pid"] for item in services.values() if item.get("pid"))
    return services, {item["id"]: item for item in result["sites"]}


def expect_states(stopped=None, state="停止中"):
    services, sites = status()
    check(set(services) == all_services, "状態一覧のサービスが一致しない")
    for name, item in services.items():
        expected = state if name == stopped else "稼働中"
        check(item["state"] == expected and item["responding"] == (expected == "稼働中"),
              f"{name}: 期待 {expected} / 実際 {item['state']}")
        check(item["alive"] == (expected in ("稼働中", "応答なし")), f"{name}: 生存判定が不一致")
        check(bool(item["checkedAt"]), "最終確認時刻がない")
    return services, sites


def request(port, path, *, expected=200):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        conn.request("GET", path)
        response = conn.getresponse()
        check(response.status == expected, f"{path} の HTTP 状態 {response.status}、期待値 {expected}")
        return response.read(8192).decode("utf-8", errors="replace").strip()
    finally:
        conn.close()


def wait_for(predicate, message, timeout=8):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.075)
    raise AssertionError(message)


def own_signal(item, value):
    pid = item["pid"]
    record = json.loads((local / "run" / f"{item['service']}.json").read_text())["process"]
    command = run(["/bin/ps", "-p", str(pid), "-o", "command="]).strip()
    check(record["pid"] == pid and str(local) in command, "検証用サービスの PID を確認できない")
    os.kill(pid, value)


def processes():
    entries = []
    for line in run(["/bin/ps", "-axo", "pid=,pgid=,state=,command="]).splitlines():
        fields = line.split(None, 3)
        if len(fields) == 4:
            pid, group, state, command = fields
            if not state.startswith("Z") and (int(group) in master_groups or str(local) in command):
                entries.append(int(pid))
    return entries


def snapshot(path):
    digest = hashlib.sha256()
    if not path.exists() and not path.is_symlink():
        return "absent"

    def visit(entry):
        info = entry.lstat()
        metadata = (str(entry.relative_to(path)), info.st_mode, info.st_uid, info.st_gid,
                    info.st_size, info.st_mtime_ns)
        digest.update(repr(metadata).encode("utf-8") + b"\0")
        if stat.S_ISLNK(info.st_mode):
            digest.update(os.fsencode(entry.readlink()) + b"\0")
        elif stat.S_ISREG(info.st_mode):
            with entry.open("rb") as file:
                for chunk in iter(lambda: file.read(65536), b""):
                    digest.update(chunk)
        elif stat.S_ISDIR(info.st_mode):
            for child in sorted(entry.iterdir()):
                visit(child)

    visit(path)
    return digest.hexdigest()


def step(label, action, *, required=True):
    global failure
    try:
        detail = action()
        say(f"PASS {label}" + (f" ({detail})" if detail else ""))
    except (AssertionError, RuntimeError, OSError, subprocess.SubprocessError, ValueError, KeyError, http.client.HTTPException) as error:
        failure = True
        say(f"FAIL {label} ({error})")
        if required:
            raise


def discover():
    full = run([cli, "php", "list"])
    minimal = run([cli, "php", "list", "--reload"], env={"HOME": str(Path.home())})
    check(full == minimal, "最小 PATH 環境で PHP 検出結果が変わった")
    for line in full.splitlines()[1:]:
        series, version, binary, fpm, available = line.split("\t")
        if series in series_by_site.values():
            check(available == "利用可" and Path(binary).is_absolute() and Path(fpm).is_absolute(),
                  f"PHP {series} の CLI または FPM の絶対パスがない")
            output = run([binary, "-v"])
            check(re.search(rf"^PHP {re.escape(version)} ", output, re.MULTILINE), f"PHP {series}: php -v が不一致")
            versions[series] = version
    check(set(versions) == set(series_by_site.values()), "検証に必要な PHP 系列が不足")
    return ", ".join(f"php -v {value}" for value in versions.values())


def doctor():
    output = run([cli, "doctor"])
    for label in ("CPU", "macOS", "Xcode", "CLT", "Swift", "Homebrew", "mariadb@11.8",
                  "mysql@8.4", "wp-cli", "空き容量", "iCloud 同期", "MAMP"):
        check(label in output, f"doctor に {label} がない")


def initialize():
    global initialized, site_port, health_port
    localredmine("init", "--shared-root", shared)
    initialized = True
    localredmine("init", "--shared-root", shared)
    settings = json.loads((local / "config/local.json").read_text())
    site_port, health_port = settings["sitePort"], settings["healthPort"]
    check({site_port, health_port}.isdisjoint(blocked_ports) and site_port != health_port,
          "既定ポートが衝突している")
    htdocs = shared / "htdocs"
    for name, series in series_by_site.items():
        folder = htdocs / name
        folder.mkdir()
        (folder / "index.php").write_text("<?php echo PHP_VERSION;", encoding="utf-8")
        args = ["site", "add", "--id", name, "--path", name, "--kind", "php"]
        if name == "php86":
            args += ["--db"]
        else:
            args += ["--php", series]
        localredmine(*args)
    static = htdocs / "static"
    static.mkdir()
    (static / "index.html").write_text("localredmine static", encoding="utf-8")
    localredmine("site", "add", "--id", "static", "--path", "static", "--kind", "static")
    (htdocs / "outside.txt").write_text("unregistered", encoding="utf-8")
    return f"site {site_port}, health {health_port}"


def versions_through_apache(expected):
    for name, series in expected.items():
        body = request(site_port, f"/{name}/")
        check(body == versions[series], f"{name} が PHP {series} で動作していない")


def start():
    localredmine("start")
    _, sites = expect_states()
    versions_through_apache(series_by_site)
    for name, series in series_by_site.items():
        check(sites[name].get("version") == versions[series], f"{name}: nonce 付き PHP プローブが不一致")
        request(health_port, f"/probe-{name}.php", expected=404)
    check(request(site_port, "/static/") == "localredmine static", "静的サイトの応答が不一致")
    request(site_port, "/", expected=403)
    request(site_port, "/outside.txt", expected=403)
    for service in sorted(all_services):
        localredmine("logs", service)


def switch_php():
    before, _ = expect_states()
    localredmine("site", "set-php", "--id", "php82", "--php", "8.3")
    versions_through_apache({**series_by_site, "php82": "8.3"})
    after, sites = status()
    check(after["apache"]["pid"] == before["apache"]["pid"] and after["apache"]["responding"],
          "Apache の PID が変わったか graceful 後に未応答")
    check(sites["php82"].get("version") == versions["8.3"], "切り替え後の PHP プローブが不一致")
    check("php-fpm-8.2" not in after, "未使用になった PHP-FPM が残っている")
    localredmine("site", "set-php", "--id", "php82", "--php", "8.2")
    expect_states()


def rewrite():
    folder = shared / "htdocs/php83"
    htaccess = folder / ".htaccess"
    htaccess.write_text("RewriteEngine On\nRewriteRule ^permalink/$ target.php [L]\n", encoding="utf-8")
    (folder / "target.php").write_text("<?php echo 'permalink-ok';", encoding="utf-8")
    check(request(site_port, "/php83/permalink/") == "permalink-ok", "mod_rewrite が動作していない")
    legacy = folder / "legacy"
    legacy.mkdir()
    (legacy / ".htaccess").write_text("php_value memory_limit 128M\n", encoding="utf-8")
    try:
        report = localredmine("site", "check-htaccess", "--id", "php83")
        check(".htaccess:1: php_value" in report and ".user.ini" in report, "php_value の報告がない")
        localredmine("start")
        _, sites = status()
        check("FPM 非対応" in sites["php83"].get("error", ""), "公開を見送った理由がない")
        request(site_port, "/php83/", expected=403)
        check(request(site_port, "/php86/") == versions["8.6"], "別サイトへの影響がある")
    finally:
        (legacy / ".htaccess").unlink()
        localredmine("start")
    expect_states()


def missing_php():
    path = shared / "sites.json"
    original = path.read_bytes()
    sites = json.loads(original)
    unavailable = next(site for site in sites if site["id"] == "php82")
    unavailable["php"] = "999.999"
    try:
        path.write_text(json.dumps(sites), encoding="utf-8")
        localredmine("start")
        services, reports = status()
        check("見つかりません" in reports["php82"].get("error", ""),
              "PHP 系列が見つからない理由がない")
        check(reports["php82"]["php"] == "999.999" and not reports["php82"].get("version"),
              "設定済みの系列が書き換えられた")
        check(services["apache"]["responding"], "一つの PHP 系列が消えたとき Apache が応答しない")
        request(site_port, "/php82/", expected=403)
        versions_through_apache({name: series for name, series in series_by_site.items() if name != "php82"})
    finally:
        path.write_bytes(original)
        localredmine("start")
    expect_states()


def database(prefix):
    services, _ = expect_states()
    client = prefix / "opt/mariadb@11.8/bin/mariadb"
    socket = local / "run/mariadb.sock"
    accounts_file = local / "config/accounts.json"
    site_file = local / "config/db-php86.php"
    check(stat.S_ISSOCK(socket.stat().st_mode), "アプリ専用 Unix ソケットがない")
    for file in (accounts_file, site_file):
        check(stat.S_IMODE(file.stat().st_mode) == 0o600, f"{file.name} が 0600 ではない")
    accounts = json.loads(accounts_file.read_text())

    def sql(user, password, statement, *, success=True):
        return run_database_client(local, cli, [client, "--no-defaults", "--protocol=SOCKET", f"--socket={socket}", f"--user={user}",
                    "--connect-timeout=1", "--batch", "--skip-column-names"],
                   env={**environment, "MYSQL_PWD": password}, stdin=statement, success=success)

    check(sql("lw_monitor", accounts["monitor"], "SELECT 1;").strip() == "1", "監視用 SELECT 1 が失敗")
    sql("lw_monitor", accounts["monitor"], "SELECT COUNT(*) FROM mysql.user;", success=False)
    sql("lw_php86", accounts["sites"]["php86"],
        "CREATE TABLE lw_php86.demo (value VARCHAR(30)); INSERT INTO lw_php86.demo VALUES ('socket-ok');")
    sql("lw_php86", accounts["sites"]["php86"], "SELECT COUNT(*) FROM mysql.user;", success=False)
    sql("lw_admin", accounts["admin"],
        "CREATE DATABASE lwxphp86; CREATE TABLE lwxphp86.demo (value VARCHAR(30));")
    sql("lw_php86", accounts["sites"]["php86"], "SELECT value FROM lwxphp86.demo;", success=False)
    pid = str(services["mariadb"]["pid"])
    result = subprocess.run(["/usr/sbin/lsof", "-a", "-p", pid, "-iTCP", "-sTCP:LISTEN"],
                            capture_output=True, text=True, timeout=5)
    check(result.returncode == 1 and not result.stdout and not result.stderr, "MariaDB が TCP で待受中か、待受が確認できない")
    (shared / "htdocs/php86/db.php").write_text("""<?php
$config = require getenv('LOCALREDMINE_SITE_CONFIG');
$dsn = 'mysql:unix_socket=' . $config['socket'] . ';dbname=' . $config['database'];
$database = new PDO($dsn, $config['user'], $config['password']);
echo $database->query('SELECT value FROM demo')->fetchColumn();
""", encoding="utf-8")
    check(request(site_port, "/php86/db.php") == "socket-ok", "PHP からサイト DB に接続できない")


def isolated_stop(name):
    before, _ = expect_states()
    own_signal(before[name], signal.SIGTERM)
    wait_for(lambda: status()[0][name]["state"] == "停止中", f"{name} が停止しない")
    after, _ = expect_states(name)
    for other in all_services - {name}:
        check(before[other]["pid"] == after[other]["pid"], f"{other} の PID が変わった")
    localredmine("start")
    expect_states()


def unresponsive():
    services, _ = expect_states()
    maria = services["mariadb"]
    own_signal(maria, signal.SIGSTOP)
    try:
        begin = time.monotonic()
        after, _ = expect_states("mariadb", "応答なし")
        elapsed = time.monotonic() - begin
        check(elapsed < 3, f"status の応答が遅い ({elapsed:.2f} 秒)")
        for other in all_services - {"mariadb"}:
            check(after[other]["pid"] == services[other]["pid"], f"{other} の PID が変わった")
    finally:
        own_signal(maria, signal.SIGCONT)
    wait_for(lambda: status()[0]["mariadb"]["responding"], "SIGCONT 後に MariaDB が応答しない")
    expect_states()
    return f"{elapsed:.2f} 秒、SIGCONT 後に復帰"


class Occupier(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"foreign-http")

    def log_message(self, *_):
        pass


@contextlib.contextmanager
def occupied(port):
    with ThreadingHTTPServer(("127.0.0.1", port), Occupier) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield
        finally:
            server.shutdown()
            thread.join(timeout=3)


def occupied_site():
    services, _ = expect_states()
    for name in ("apache", "php-fpm-8.2"):
        own_signal(services[name], signal.SIGTERM)
        wait_for(lambda: status()[0][name]["state"] == "停止中", f"{name} が停止しない")
    with occupied(site_port):
        localredmine("start", success=False)
        after, _ = status()
        check(after["apache"]["state"] == "起動失敗" and "ポート使用中" in after["apache"]["error"],
              "Apache のポート使用中の理由がない")
        check(after["php-fpm-8.2"]["state"] == "停止中", "今回起動した PHP-FPM が巻き戻されていない")
        for name in all_services - {"apache", "php-fpm-8.2"}:
            check(after[name]["responding"] and after[name]["pid"] == services[name]["pid"],
                  f"前回からの {name} が巻き戻された")
        check(request(site_port, "/") == "foreign-http", "占有プロセスが応答しない")
    localredmine("start")
    expect_states()


def fake_health():
    services, _ = expect_states()
    own_signal(services["apache"], signal.SIGTERM)
    wait_for(lambda: status()[0]["apache"]["state"] == "停止中", "Apache が停止しない")
    with occupied(health_port):
        check(request(health_port, "/health.txt") == "foreign-http", "偽 HTTP が応答しない")
        expect_states("apache")
    localredmine("start")
    expect_states()


def recover():
    before, _ = expect_states()
    # The CLI that created these records has exited. Start must adopt the live services.
    localredmine("start")
    after, _ = expect_states()
    check({name: item["pid"] for name, item in before.items()} ==
          {name: item["pid"] for name, item in after.items()}, "前回のプロセスを引き継がなかった")
    apache = after["apache"]
    record_path = local / "run/apache.json"
    own_signal(apache, signal.SIGTERM)
    wait_for(lambda: status()[0]["apache"]["state"] == "停止中", "Apache が停止しない")
    check(record_path.is_file(), "終了した PID の記録が残っていない")
    localredmine("start")
    fresh, _ = expect_states()
    check(fresh["apache"]["pid"] != apache["pid"], "消失した PID から再起動できない")
    own_signal(fresh["apache"], signal.SIGTERM)
    wait_for(lambda: status()[0]["apache"]["state"] == "停止中", "Apache が停止しない")
    with subprocess.Popen(["/bin/sleep", "30"]) as unrelated:
        try:
            # Simulate reuse of the numeric PID by an unrelated real process.
            record = json.loads(record_path.read_text())
            record["process"]["pid"] = unrelated.pid
            record_path.write_text(json.dumps(record), encoding="utf-8")
            expect_states("apache")
            localredmine("stop")
            check(unrelated.poll() is None, "別プロセスに停止シグナルを送った")
        finally:
            if unrelated.poll() is None:
                unrelated.terminate()
    check(not record_path.exists(), "古い PID の記録が stop で回収されていない")
    localredmine("start")
    expect_states()


def final_stop():
    if initialized:
        localredmine("stop")
        services, _ = status()
        check(all(item["state"] == "停止中" and not item["alive"] for item in services.values()),
              "停止後もサービスが残っている")
        wait_for(lambda: not processes(), "ps で検証環境のプロセスが残っている")


brew = next((p for p in (Path("/opt/homebrew"), Path("/usr/local")) if (p / "bin/brew").is_file()), None)
before_services = None
before_defaults = {}
say(f"検証記録: {history}")
try:
    check(cli.is_file(), "先に scripts/swiftpm.sh build を実行してください")
    check(brew is not None, "Homebrew が見つからない")
    watched = [brew / name for name in ("etc/httpd", "etc/php", "var/mysql")]
    before_defaults = {path: snapshot(path) for path in watched}
    before_services = run([brew / "bin/brew", "services", "list"])
    step("doctor", doctor)
    step("PHP 検出・最小 PATH・php -v", discover)
    step("init・サイト登録・既定ポート", initialize)
    step("Apache 経由の PHP 3 系列・静的サイト・公開範囲・ログ", start)
    step("httpd -t・graceful・サイト単位の PHP 切り替え", switch_php)
    step(".htaccess の書き換え・php_value の検出", rewrite)
    step("設定済み PHP 系列が見つからないサイトの判定", missing_php)
    step("MariaDB 専用ソケット・監視アカウント・PHP からサイト DB", lambda: database(brew))
    for service in ("apache", "mariadb", "php-fpm-8.2"):
        step(f"{service} だけを停止した場合の判定", lambda: isolated_stop(service))
    step("応答なしの判定・タイムアウト・復帰", unresponsive)
    step("サイトポート占有時の失敗理由・今回起動分の巻き戻し", occupied_site)
    step("ヘルスポートでの偽応答の拒否", fake_health)
    step("残存サービス・消失 PID・別プロセスに再利用された PID の扱い", recover)
except (AssertionError, RuntimeError, OSError, subprocess.SubprocessError, ValueError, KeyError, http.client.HTTPException) as error:
    if not failure:
        say(f"FAIL 検証開始 ({error})")
    failure = True
finally:
    if initialized:
        step("stop 後の ps に検証用プロセスなし", final_stop, required=False)
    if before_services is not None:
        step("brew services list が試験前後で不変",
             lambda: check(run([brew / "bin/brew", "services", "list"]) == before_services, "一覧に差分あり"),
             required=False)
    for path, before in before_defaults.items():
        step(f"{path} が試験前後で不変",
             lambda: check(snapshot(path) == before, "状態・内容に差分あり"), required=False)
say("総合: FAIL" if failure else "総合: PASS")
sys.exit(int(failure))
PY
