import argparse
import base64
import hashlib
import contextlib
import errno
from html.parser import HTMLParser
import http.client
import json
from pathlib import Path
import os
import pwd
import plistlib
import re
import secrets
import shutil
import signal
import socket
import stat
import subprocess
import tempfile
import tarfile
import time
import urllib.parse

parser = argparse.ArgumentParser()
parser.add_argument("cli", type=Path)
parser.add_argument("--archive", type=Path)
parser.add_argument("--gem-cache", type=Path)
parser.add_argument("--resume", action="store_true")
parser.add_argument("--fix1-only", action="store_true", help="既存試験サイトの停止・起動と LAN 公開条件を検証")
parser.add_argument("--b2-only", action="store_true", help="保存、別のローカル root への復元と中断回復を検証")
args = parser.parse_args()
if args.b2_only and args.fix1_only:
    parser.error("--b2-only と --fix1-only は同時に指定できません")
cli = args.cli.resolve(strict=True)

def required_path(name):
    # The test targets are always given explicitly; there are no defaults that
    # could point at a normal local root or data folder.
    value = os.environ.get(name, "")
    path = Path(value).expanduser()
    if not value or not path.is_absolute():
        raise SystemExit(f"FAIL {name} に試験用の絶対パスを指定してください")
    return path


local = required_path("LOCALREDMINE_REDMINE_VERIFY_HOME")
build = required_path("LOCALREDMINE_BUILD_ROOT")
shared = required_path("LOCALREDMINE_REDMINE_VERIFY_SHARED").resolve(strict=True)
preferences = build / "test-preferences.json"
marker = local / ".verify-redmine"
admin_password_file = local / ".verify-redmine-admin-password"
localization_root = Path(__file__).resolve().parents[1] / "Sources/LocalWebCore/Resources"
site = os.environ.get("LOCALREDMINE_REDMINE_VERIFY_SITE", "redmine-verify")
recorded = set()
process_tree_denied = False
errors = []
phase = "試験環境"

if (local.resolve() != local or build.resolve(strict=True) != build
        or (args.fix1_only and not args.resume)):
    raise SystemExit("FAIL 試験用ディレクトリの実体が想定と異なります")
environment = {**os.environ, "LOCALREDMINE_PREFERENCES_FILE": str(preferences), "LOCALREDMINE_HOME": str(local),
               "LOCALREDMINE_BUILD_ROOT": str(build), "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1"}


def say(message):
    print(message, flush=True)


def check(condition, explanation):
    if not condition:
        raise RuntimeError(explanation)


def localized_cli_messages(key):
    messages = set()
    pattern = re.compile(r'^"' + re.escape(key) + r'"\s*=\s*"((?:\\.|[^"\\])*)";', re.MULTILINE)
    for language in ("en", "ja"):
        strings = (localization_root / f"{language}.lproj/Localizable.strings").read_text(encoding="utf-8")
        match = pattern.search(strings)
        check(match is not None, f"{language} の CLI メッセージ {key} がありません")
        messages.add(match.group(1))
    return messages


def run(*words, success=True, timeout=90, reveal_error=False, stdin=None, env=None):
    command = subprocess.run([str(word) for word in words], env=environment if env is None else env, input=stdin,
                             capture_output=True, text=True, timeout=timeout)
    if (command.returncode == 0) != success:
        detail = command.stderr.strip()[:700] if reveal_error else ""
        raise RuntimeError(f"{Path(words[0]).name} 終了コード {command.returncode} {detail}")
    return command


def lws(*words, **options):
    return run(cli, "--home", local, *words, **options)


def redmine(action, *words, **options):
    return lws("redmine", action, "--site", site, *words, **options)


def status():
    result = json.loads(redmine("status", reveal_error=True).stdout)
    recorded.update(result["services"].values())
    if result.get("supervisorPID"):
        recorded.add(result["supervisorPID"])
    return result


def remember_descendants():
    global process_tree_denied
    if not recorded or process_tree_denied:
        return
    command = ["/bin/ps", "-axo", "pid=,ppid="]
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=4)
        check(result.returncode == 0, f"終了コード {result.returncode}")
        descendants = [tuple(map(int, line.split())) for line in result.stdout.splitlines() if line.strip()]
        while True:
            children = {pid for pid, parent in descendants if parent in recorded} - recorded
            if not children:
                break
            recorded.update(children)
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        process_tree_denied = True
        errors.append(f"子プロセスの確認 {command}: {error}")


def pick_ports(count):
    held = []
    try:
        while len(held) < count:
            sock = socket.socket()
            sock.bind(("127.0.0.1", 0))
            if sock.getsockname()[1] in {80, 443, 3306, 8080, 8888, 8889, 9000, 11111, 18079, 18080, 18378, 18379, 54305, 62423, 63698, 61349}:
                sock.close()
            else:
                held.append(sock)
        return [sock.getsockname()[1] for sock in held]
    finally:
        for sock in held:
            sock.close()


class LoginForm(HTMLParser):
    def __init__(self, body):
        super().__init__()
        self.fields = {}
        self.feed(body)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "input" and attrs.get("type") == "hidden" and attrs.get("name"):
            self.fields[attrs["name"]] = attrs.get("value", "")


def request(port, path, expected=None, *, fields=None, cookies=None, headers=None):
    headers = dict(headers or {})
    if cookies:
        headers["Cookie"] = "; ".join(f"{name}={value}" for name, value in cookies.items())
    if fields is not None:
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=5)) as conn:
        conn.request("POST" if fields is not None else "GET", path,
                     urllib.parse.urlencode(fields) if fields is not None else None, headers)
        response = conn.getresponse()
        payload = response.read().decode("utf-8", errors="replace")
        if cookies is not None:
            for header, value in response.getheaders():
                if header.lower() == "set-cookie":
                    name, cookie = value.split(";", 1)[0].split("=", 1)
                    cookies[name] = cookie
        if expected is not None:
            check(response.status == expected, f"{port}{path} HTTP {response.status}、期待値 {expected}")
        return response.status, payload, response.getheader("Location")


def redmine_login(web, password):
    cookies = {}
    _, page, _ = request(web, "/login", 200, cookies=cookies)
    form = LoginForm(page).fields
    check("authenticity_token" in form, "Redmine ログインフォームの CSRF トークンがありません")
    form.update({"username": "admin", "password": password})
    code, _, redirect = request(web, "/login", fields=form, cookies=cookies)
    return cookies if code == 302 and redirect and "/my/page" in redirect else None


def saved_admin_password():
    try:
        fd = os.open(admin_password_file, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        password = "T9!" + secrets.token_urlsafe(32)
        fd = os.open(admin_password_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as file:
            file.write(password + "\n")
        return password
    with os.fdopen(fd) as file:
        info = os.fstat(file.fileno())
        check(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and info.st_uid == os.getuid(),
              "試験用パスワードファイルの所有者またはモードが不一致")
        return file.read().strip()


def secure_redmine_admin(web, lan):
    cookies = redmine_login(web, "admin")
    if cookies is not None:
        check(status()["importedFromBackup"] is False, "新規作成サイトがインポート由来と判定されました")
        _, _, redirect = request(web, "/my/page", 302, cookies=cookies)
        check(redirect and "/my/password" in redirect, "初期管理者のパスワード変更画面に遷移しません")
        redmine("stop", reveal_error=True)
        result = redmine("lan", "--address", "127.0.0.1", "--port", lan, "--allow", "127.0.0.1", success=False)
        check(any(message in result.stderr for message in localized_cli_messages(
            "redmine.initial-password-change-required")), "パスワード以外の理由で LAN が拒否されました")
        check(not status().get("lan"), "パスワード変更前に LAN が設定されました")
        say("PASS 初期パスワードの状態で LAN 公開を拒否")
        redmine("start", reveal_error=True)
        status()
        cookies = redmine_login(web, "admin")
        check(cookies is not None, "再起動後に初期管理者で認証できません")
        password = saved_admin_password()
        _, page, _ = request(web, "/my/password", 200, cookies=cookies)
        form = LoginForm(page).fields
        form.update({"password": "admin", "new_password": password, "new_password_confirmation": password})
        _, _, redirect = request(web, "/my/password", 302, fields=form, cookies=cookies)
        check(redirect and "/my/account" in redirect, "パスワード変更後の遷移先が不一致")
        check(redmine_login(web, "admin") is None, "変更後も初期パスワードで認証できました")
        say("PASS 初期管理者のパスワード変更と初期パスワードの認証拒否")
    else:
        check(admin_password_file.is_file(), "初期パスワードで認証できず、試験用パスワードファイルもありません")
        password = saved_admin_password()
        say("SKIP パスワード変更前の状態は検証済みの試験データから再現できません")
    cookies = redmine_login(web, password)
    check(cookies is not None, "変更後のパスワードで認証できません")
    request(web, "/my/page", 200, cookies=cookies)
    request(web, "/login", 421, headers={"Host": "unexpected.invalid"})
    request(web, "/login", 200, headers={"X-Forwarded-Host": "unexpected.invalid",
                                        "Forwarded": "host=unexpected.invalid;proto=https"})


def redmine_ports(current):
    ports = current.get("ports") or {}
    return [ports[key] for key in ("puma", "web") if key in ports]


def assert_stopped(before, ports):
    stopped = status()
    check(not stopped["services"] and not stopped.get("supervisorPID"), "停止後にプロセスが残っています")
    check(not Path(before["databaseSocket"]).exists(), "停止後にソケットが残っています")
    run_dir = local / "redmine" / site / "run"
    check(not list(run_dir.glob("*.pid")), "停止後に PID ファイルが残っています")
    for port in ports:
        with socket.socket() as sock:
            sock.settimeout(1)
            check(sock.connect_ex(("127.0.0.1", port)) != 0, f"停止後に TCP {port} が応答しています")


def validate_fix1():
    global phase
    check(marker.read_text().strip() == str(shared), "再試行用の試験環境マーカーがありません")
    before = status()
    check(before["installationStage"] == "complete", "試験サイトの導入が完了していません")
    check(Path(urllib.parse.unquote(urllib.parse.urlsplit(before["localRoot"]).path)) == local
          and Path(urllib.parse.unquote(urllib.parse.urlsplit(before["sharedRoot"]).path)).samefile(shared)
          and Path(urllib.parse.unquote(urllib.parse.urlsplit(before["dataDirectory"]).path)) == local / "redmine" / site / "mariadb",
          "CLI が想定したパスを参照していません")
    check(not before["agentInstalled"] and not before["agentLoaded"], "試験用 LaunchAgent が登録済みです")
    ports = redmine_ports(before)
    lan, = pick_ports(1)
    check(lan not in ports, "LAN ポートが試験サイトの既存ポートと重複しています")
    web = before["ports"]["web"]
    say(f"設定 local={local} shared={shared} build={build} db={before['dataDirectory']}")
    say(f"設定 ports={before['ports']} LAN={lan} label={before['launchdLabel']}")
    phase = "停止・起動"
    redmine("stop", reveal_error=True)
    if before.get("lan"):
        redmine("lan", "--off", reveal_error=True)
    assert_stopped(before, ports)
    redmine("start", reveal_error=True)
    current = status()
    remember_descendants()
    check(current["databaseConnected"] and current["responding"], "Redmine の DB または HTTP が応答しません")
    phase = "管理者パスワードと LAN 公開"
    secure_redmine_admin(web, lan)
    redmine("stop", reveal_error=True)
    redmine("lan", "--address", "127.0.0.1", "--port", lan, "--allow", "127.0.0.1", reveal_error=True)
    redmine("start", reveal_error=True)
    status()
    remember_descendants()
    request(lan, "/login", 200)
    say("PASS パスワード変更後に LAN 公開を許可し、HTTP 200")
    redmine("stop", reveal_error=True)
    assert_stopped(current, [*ports, lan])
    redmine("lan", "--off", reveal_error=True)
    say("PASS 停止後に TCP・ソケット・PID ファイルが消失")


def validate():
    global phase
    if args.resume:
        check(marker.read_text().strip() == str(shared), "再試行用の試験環境マーカーがありません")
    else:
        check(not local.exists() and not any(shared.iterdir()), "新規の試験用ローカル root と空の試験用データ保存フォルダが必要です")
        lws("init", "--shared-root", shared, reveal_error=True)
        marker.write_text(str(shared) + "\n")
        lws("site", "create", "--id", site, "--kind", "redmine", reveal_error=True)
    before = status()
    check(Path(urllib.parse.unquote(urllib.parse.urlsplit(before["localRoot"]).path)) == local
          and Path(urllib.parse.unquote(urllib.parse.urlsplit(before["sharedRoot"]).path)).samefile(shared)
          and Path(urllib.parse.unquote(urllib.parse.urlsplit(before["dataDirectory"]).path)) == local / "redmine" / site / "mariadb",
          "CLI が想定したパスを参照していません")
    allocated = before.get("ports")
    if allocated:
        puma, web = redmine_ports(before)
        lan, = pick_ports(1)
    else:
        puma, web, lan = pick_ports(3)
    if before.get("lan"):
        redmine("lan", "--off", reveal_error=True)
    say(f"設定 local={local} shared={shared} build={build} db={before['dataDirectory']}")
    say(f"設定 Puma={puma} HTTP={web} LAN={lan} label={before['launchdLabel']}")
    flags = ["--puma-port", puma, "--web-port", web]
    if args.archive:
        flags += ["--archive", args.archive.resolve(strict=True)]
    phase = "gem 導入での失敗と再試行"
    stage = before.get("installationStage")
    if stage in (None, "extracted") and not (local / "redmine" / site / "app/Gemfile.lock").exists():
        with tempfile.TemporaryDirectory(dir=local) as empty:
            redmine("install", *flags, "--gem-cache", empty, success=False, timeout=300)
        check(status()["installationStage"] == "extracted", "gem 導入前の段階記録がありません")
        extracted = (local / "redmine" / site / "app").stat().st_ino
    else:
        extracted = (local / "redmine" / site / "app").stat().st_ino
    cache = ["--gem-cache", args.gem_cache.resolve(strict=True)] if args.gem_cache else []
    redmine("install", *flags, *cache, reveal_error=True, timeout=3700)
    check(extracted == (local / "redmine" / site / "app").stat().st_ino, "再試行で展開済みディレクトリが置換されました")
    current = status()
    check(current["installationStage"] == "complete", "導入が完了していません")
    say("PASS gem 導入失敗後の段階記録と再試行")

    phase = "データ領域・サイト不一致"
    data = local / "redmine" / site / "mariadb"
    moved = data.with_name(".verify-moved-data")
    check(not moved.exists(), "移動先が使用中です")
    data.rename(moved)
    try:
        data.mkdir(mode=0o700)
        try:
            redmine("install", *flags, success=False, reveal_error=True)
        finally:
            data.rmdir()
    finally:
        moved.rename(data)
    other = site + "-other"
    registrations = json.loads((shared / "sites.json").read_text())
    if other not in {row["id"] for row in registrations}:
        lws("site", "create", "--id", other, "--kind", "redmine", reveal_error=True)
    other_local = local / "redmine" / other
    other_state = other_local / "state"
    check(not other_local.exists(), "別サイト用の試験ディレクトリが使用中です")
    other_local.mkdir(mode=0o700)
    other_state.mkdir(mode=0o700)
    other_journal = other_state / "install.json"
    try:
        other_journal.write_bytes((local / "redmine" / site / "state/install.json").read_bytes())
        other_journal.chmod(0o600)
        lws("redmine", "install", "--site", other, success=False, reveal_error=True)
    finally:
        other_journal.unlink()
        other_state.rmdir()
        other_local.rmdir()
    say("PASS サイト・DB・データ領域の不一致を拒否")

    phase = "LaunchDaemon 生成"
    with tempfile.TemporaryDirectory(dir=build) as work:
        output = Path(work) / "daemon.plist"
        plan = redmine("daemon-plan", "--output", output, reveal_error=True).stdout
        run("/usr/bin/plutil", "-lint", output, reveal_error=True)
        with output.open("rb") as file:
            plist = plistlib.load(file)
        check(plist["UserName"] == pwd.getpwuid(os.getuid()).pw_name and plist["Label"] == current["launchdLabel"], "plist のユーザー／ラベルが不一致")
        check(all(part in plan for part in ("root -g wheel -m 0644", "bootstrap system", "print", "bootout")), "手動操作コマンドが不足しています")
    say("PASS LaunchDaemon plist の lint と操作コマンド")

    phase = "起動・初期管理者ログイン"
    redmine("start", reveal_error=True)
    current = status()
    remember_descendants()
    check(current["databaseConnected"] and current["responding"], "Redmine の DB または HTTP が応答しません")
    secure_redmine_admin(web, lan)
    say("PASS httpd ログイン画面 200、変更後の管理者認証、Host 拒否")

    phase = "LAN 許可と拒否"
    try:
        redmine("stop", reveal_error=True)
        assert_stopped(current, [puma, web])
        redmine("lan", "--address", "127.0.0.1", "--port", lan, "--allow", "127.0.0.1", reveal_error=True)
        redmine("start", reveal_error=True)
        status()
        remember_descendants()
        request(lan, "/login", 200)
        request(lan, "/index.php?route=/", 404)
        request(lan, "/__localweb_redmine_health", 404)
        redmine("stop", reveal_error=True)
        redmine("lan", "--address", "127.0.0.1", "--port", lan, "--allow", "192.0.2.0/24", reveal_error=True)
        redmine("start", reveal_error=True)
        status()
        remember_descendants()
        request(lan, "/login", 403)
        redmine("stop", reveal_error=True)
        assert_stopped(current, [puma, web, lan])
        redmine("lan", "--off", reveal_error=True)
        say("PASS LAN 許可 200、許可外 403、LAN から DB 管理画面とヘルスへ到達不可")
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        errors.append(f"{phase}: {error}")
        redmine("stop", reveal_error=True)
        if status().get("lan"):
            redmine("lan", "--off", reveal_error=True)

    phase = "LaunchAgent 常時運転・停止・登録解除"
    redmine("agent-register", reveal_error=True)
    current = status()
    remember_descendants()
    check(current["agentLoaded"] and current["responding"], "LaunchAgent の稼働を確認できません")
    time.sleep(1)
    request(web, "/login", 200)
    check(status()["supervisorPID"] == current["supervisorPID"], "CLI 終了後に監視 PID が変わりました")
    redmine("stop", reveal_error=True)
    assert_stopped(current, [puma, web])
    check(status()["agentInstalled"] and not status()["agentLoaded"], "LaunchAgent の停止状態が不一致")
    redmine("start", reveal_error=True)
    status()
    remember_descendants()
    redmine("agent-unregister", reveal_error=True)
    assert_stopped(current, [puma, web])
    check(not status()["agentInstalled"] and not status()["agentLoaded"], "LaunchAgent の登録解除を確認できません")
    say("PASS LaunchAgent 常時運転、停止、再起動、登録解除")


def b2_http(port, method, path, expected, headers=None, data=None):
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=10)) as conn:
        conn.request(method, path, body=data, headers=headers or {})
        response = conn.getresponse()
        check(response.status == expected, f"{method} {path} HTTP {response.status}、期待値 {expected}")
        return response.read()


class MatchingForm(HTMLParser):
    def __init__(self, page, action):
        super().__init__()
        self.action = action
        self.active = False
        self.token = None
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "form":
            self.active = attrs.get("action") == self.action
        if self.active and tag == "input" and attrs.get("name") == "authenticity_token":
            self.token = attrs.get("value")

    def handle_endtag(self, tag):
        if tag == "form":
            self.active = False


def validate_b2():
    global phase
    target = required_path("LOCALREDMINE_REDMINE_VERIFY_RESTORE_HOME")
    check(os.environ.get("LOCALREDMINE_REDMINE_VERIFY_SITE"), "LOCALREDMINE_REDMINE_VERIFY_SITE を指定してください")
    target_marker = target / ".verify-redmine-b2"
    resumable = args.resume and target_marker.is_file() and target_marker.read_text().strip() == str(shared)
    check(target.resolve() == target and target != local and (not target.exists() or resumable)
          and not target.is_relative_to(shared) and not local.is_relative_to(target)
          and not target.is_relative_to(local), "B には未使用の別のローカル root を指定してください")
    check(marker.read_text().strip() == str(shared) and admin_password_file.is_file(),
          "A の試験マーカーまたは試験用管理者パスワードがありません")
    before = status()
    check(before["installationStage"] == "complete" and not before["agentInstalled"] and not before["agentLoaded"]
          and not before["services"] and not before.get("supervisorPID"), "A は導入済みかつ停止済みである必要があります")
    for port in redmine_ports(before):
        with socket.socket() as sock:
            # Like the services, ignore TIME_WAIT left by the previous run.
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(("127.0.0.1", port))

    def cli_env(home, name):
        return {**environment, "LOCALREDMINE_HOME": str(home), "LOCALREDMINE_PREFERENCES_FILE": str(build / name)}

    def remote(home, env, *words, **kwargs):
        return run(cli, "--home", home, "redmine", words[0], "--site", site, *words[1:],
                   env=env, reveal_error=True, **kwargs)

    def remote_status(home, env):
        state = json.loads(remote(home, env, "status").stdout)
        recorded.update(state["services"].values())
        if state.get("supervisorPID"):
            recorded.add(state["supervisorPID"])
        return state

    def cleanup(home, env):
        if not (home / "redmine" / site).exists():
            return True
        try:
            remote(home, env, "stop")
            result = remote_status(home, env)
            ports = redmine_ports(result)
            if result.get("lan"):
                ports.append(result["lan"]["port"])
                remote(home, env, "lan", "--off")
            check(not result["agentLoaded"] and not result["agentInstalled"]
                  and not result["services"] and not result.get("supervisorPID"), "試験用サービスまたは LaunchAgent が残っています")
            check(not Path(result["databaseSocket"]).exists(),
                  "試験用ソケットが残っています")
            for port in ports:
                with socket.socket() as sock:
                    check(sock.connect_ex(("127.0.0.1", port)) != 0, f"停止後に TCP {port} が応答しています")
            say("PASS 事後確認 停止・TCP・ソケット・LaunchAgent")
            return True
        except (RuntimeError, OSError, subprocess.SubprocessError) as error:
            errors.append(f"事後確認 {home}: {error}")
            return False

    def database_ready(database_socket):
        if not database_socket.is_socket():
            return False
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(0.2)
            try:
                sock.connect(str(database_socket))
                greeting = sock.recv(5, socket.MSG_WAITALL)
                return len(greeting) == 5 and greeting[4] == 10
            except OSError:
                return False

    password = saved_admin_password()
    auth = "Basic " + base64.b64encode(("admin:" + password).encode()).decode()

    def api(port, method, path, code=200, payload=None, content_type="application/json"):
        data = json.dumps(payload).encode() if isinstance(payload, dict) else payload
        return b2_http(port, method, path, code, {"Authorization": auth, "Content-Type": content_type}, data)

    phase = "A の起動と合成データ作成"
    redmine("start", reveal_error=True)
    a_running = status()
    remember_descendants()
    web_a = a_running["ports"]["web"]
    cookies = redmine_login(web_a, password)
    check(cookies is not None, "A の試験用管理者でログインできません")
    settings_path = "/settings/edit?tab=integrations"
    _, page, _ = request(web_a, "/settings?tab=integrations", 200, cookies=cookies)
    token = MatchingForm(page, settings_path).token
    check(token, "REST API 設定のフォームがありません")
    request(web_a, settings_path, 302, fields={"authenticity_token": token, "settings[rest_api_enabled]": "1"}, cookies=cookies)
    project = "b2-" + secrets.token_hex(6)
    description = "段階B2 合成チケット本文"
    wiki_text = "段階B2 合成 Wiki 本文"
    binary = bytes(range(256)) * 8
    result = json.loads(api(web_a, "POST", "/projects.json", 201, {"project": {
        "name": project, "identifier": project, "is_public": False, "enabled_module_names": ["issue_tracking", "wiki"]
    }}))
    project_id = result["project"]["id"]
    tracker = json.loads(api(web_a, "GET", "/trackers.json"))["trackers"][0]["id"]
    upload = json.loads(api(web_a, "POST", "/uploads.json", 201, binary, "application/octet-stream"))["upload"]["token"]
    issue_id = json.loads(api(web_a, "POST", "/issues.json", 201, {"issue": {
        "project_id": project_id, "tracker_id": tracker, "subject": project, "description": description,
        "uploads": [{"token": upload, "filename": "synthetic.bin", "content_type": "application/octet-stream"}]
    }}))["issue"]["id"]
    wiki = f"/projects/{project}/wiki/Wiki"
    api(web_a, "PUT", wiki + ".json", 201, {"wiki_page": {"text": wiki_text}})

    def verify_content(port):
        session = redmine_login(port, password)
        check(session is not None, "復元先で試験用管理者のログインに失敗")
        issue = json.loads(api(port, "GET", f"/issues/{issue_id}.json?include=attachments"))["issue"]
        check(issue["description"] == description and len(issue["attachments"]) == 1, "チケット本文または添付件数が不一致")
        attachment = urllib.parse.urlsplit(issue["attachments"][0]["content_url"]).path
        digest = hashlib.sha256(api(port, "GET", attachment)).hexdigest()
        check(digest == hashlib.sha256(binary).hexdigest(), "バイナリ添付の SHA-256 が不一致")
        check(wiki_text in request(port, wiki, 200, cookies=session)[1], "Wiki の表示本文が不一致")
        return digest

    expected_digest = verify_content(web_a)
    phase = "A で保存・共有発行"
    saved = json.loads(redmine("save", timeout=3700, reveal_error=True).stdout)
    generation = saved["generation"]["id"]
    check(saved["published"], saved.get("publicationError") or "A で発行できません")
    generations = shared / "redmine-backups" / site
    archive = generations / f"{generation}.redmine.tar.gz"
    receipt = generations / f"{generation}.json"
    payload = json.loads(receipt.read_text())["archive"]
    check(archive.stat().st_size == payload["size"] and hashlib.sha256(archive.read_bytes()).hexdigest() == payload["sha256"],
          "発行後のアーカイブが外部マニフェストと不一致")
    with tarfile.open(archive) as tar:
        manifest = json.load(tar.extractfile("manifest.json"))
    check(status()["services"]["mariadb"] == a_running["services"]["mariadb"], "保存中に A の専用 MariaDB が再起動しました")
    say(f"PASS A で合成データ作成・保存・発行・MariaDB 継続 世代 {generation}")

    install_options = []
    if args.archive:
        install_options.extend(("--archive", args.archive.resolve(strict=True)))
    if args.gem_cache:
        install_options.extend(("--gem-cache", args.gem_cache.resolve(strict=True)))
    env_b = cli_env(target, "test-preferences-restore.json")
    phase = "B で復元・同時起動・認証"
    try:
        if not resumable:
            run(cli, "--home", target, "init", "--shared-root", shared, env=env_b, reveal_error=True)
            target_marker.write_text(str(shared) + "\n")
        restored = json.loads(remote(target, env_b, "restore", "--generation", generation,
                                     *install_options, timeout=7400).stdout)
        b = remote_status(target, env_b)
        check(not b.get("lan") and not set(redmine_ports(a_running)).intersection(redmine_ports(b)),
              "B の初期 LAN 設定または待受ポートが不正")
        check(restored["counts"] == manifest["counts"], "マニフェストと復元後の件数が不一致")
        remote(target, env_b, "start", timeout=120)
        remote_status(target, env_b)
        remember_descendants()
        check(verify_content(b["ports"]["web"]) == expected_digest and verify_content(web_a) == expected_digest,
              "A と B の添付 SHA-256 が不一致")
        say(f"PASS A/B 同時起動・認証・チケット・Wiki・添付 SHA-256・件数 {manifest['counts']}")
        remote(target, env_b, "stop")
        lan = pick_ports(1)[0]
        remote(target, env_b, "lan", "--address", "127.0.0.1", "--port", lan, "--allow", "127.0.0.1")
        remote(target, env_b, "start", timeout=120)
        remote_status(target, env_b)
        remember_descendants()
        request(lan, "/login", 200)
        say("PASS 復元先の管理者パスワード変更判定と LAN 公開")
    finally:
        cleanup(target, env_b)

    phase = "隔離コピーで共有オフライン・再発行・復元失敗"
    root = Path(tempfile.mkdtemp(prefix="redmine-b2-", dir=build))
    recovery_home, recovery_shared = root / "local", root / "shared"
    env_c = cli_env(recovery_home, "test-preferences-recovery.json")
    run(cli, "--home", recovery_home, "init", "--shared-root", recovery_shared, env=env_c, reveal_error=True)
    registration = next(row for row in json.loads((shared / "sites.json").read_text()) if row["id"] == site)
    (recovery_shared / "sites.json").write_text(json.dumps([registration]))
    recovery_generations = recovery_shared / "redmine-backups" / site
    recovery_generations.mkdir(parents=True)
    for file in [archive, receipt]:
        shutil.copyfile(file, recovery_generations / file.name)
    try:
        remote(recovery_home, env_c, "restore", "--generation", generation, *install_options, timeout=7400)
        phase = "停止中の保存を強制終了した後の一時 MariaDB 回収"
        stopped = remote_status(recovery_home, env_c)
        workspace = recovery_home / "redmine" / site
        database_socket = Path(stopped["databaseSocket"])
        database_pid = workspace / "run" / "mariadb.pid"
        check(not stopped["services"] and not database_socket.exists(), "停止中のサイトが必要です")
        save_argv = [str(word) for word in
                     (cli, "--home", recovery_home, "redmine", "save", "--site", site)]
        with subprocess.Popen(save_argv, env=env_c, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as saving:
            try:
                deadline = time.monotonic() + 35
                while saving.poll() is None and time.monotonic() < deadline:
                    if database_pid.is_file() and database_ready(database_socket):
                        pid = database_pid.read_text().strip()
                        if pid.isdecimal() and int(pid) > 1:
                            recorded.add(int(pid))
                            saving.kill()
                            break
                    time.sleep(0.02)
                check(saving.wait(timeout=5) == -signal.SIGKILL, "一時 MariaDB 起動中に保存を強制終了できません")
            finally:
                if saving.poll() is None:
                    saving.kill()
                    saving.wait(timeout=5)
        reaped = remote_status(recovery_home, env_c)
        check(not reaped["services"] and not database_socket.exists() and not database_pid.exists(),
              "status の実行後に一時 MariaDB またはソケットが残っています")
        say("PASS 停止中の保存を強制終了し、次の status で一時 MariaDB・ソケットを回収")

        phase = "Puma の再開が一度失敗した場合の再試行"
        recovery_lan = pick_ports(1)[0]
        remote(recovery_home, env_c, "lan", "--address", "127.0.0.1", "--port", recovery_lan, "--allow", "127.0.0.1")
        remote(recovery_home, env_c, "start", timeout=120)
        c = remote_status(recovery_home, env_c)
        remember_descendants()
        web_c = c["ports"]["web"]
        rackup = workspace / "config" / "redmine.ru"
        original_rackup = rackup.read_text()
        failure = workspace / "tmp" / "verify-redmine-resume"
        failure.touch()
        try:
            rackup.write_text(
                "failure = File.join(ENV.fetch('TMPDIR'), 'verify-redmine-resume')\n"
                "if File.exist?(failure)\n  File.unlink(failure)\n  abort 'synthetic restart failure'\nend\n"
                + original_rackup
            )
            failed_save = remote(recovery_home, env_c, "save", success=False, timeout=3700)
            check(any(message in failed_save.stderr for message in localized_cli_messages(
                "redmine.backup-resume-failed")) and not failure.exists(),
                  "保存コマンドが再開の失敗を報告しません")
            deadline = time.monotonic() + 65
            while True:
                resumed = remote_status(recovery_home, env_c)
                for service in ("mariadb", "apache"):
                    check(resumed["services"].get(service) == c["services"][service], f"{service} の PID が変わりました")
                check(resumed["supervisorPID"] == c["supervisorPID"], "監視プロセスの PID が変わりました")
                if resumed["responding"]:
                    break
                check(time.monotonic() < deadline, "再開の再試行でサイトが復帰しません")
                time.sleep(0.2)
            request(recovery_lan, "/login", 200)
            say("PASS Puma の再開失敗を保存が報告し、MariaDB・httpd を維持して LAN 応答が復帰")
        finally:
            rackup.write_text(original_rackup)
            failure.unlink(missing_ok=True)

        phase = "共有ルートが見える状態で登録ファイルだけが取得できない場合の保存"
        registration_file = recovery_shared / "sites.json"
        registration_bytes = registration_file.read_bytes()
        try:
            for missing in (True, False):
                if missing:
                    registration_file.unlink()
                else:
                    registration_file.write_text("[")
                pending = json.loads(remote(recovery_home, env_c, "save", timeout=3700).stdout)
                pending_id = pending["generation"]["id"]
                offline_status = remote_status(recovery_home, env_c)
                check(not pending["published"] and offline_status["lastLocalSaveAt"]
                      and pending_id in {g["id"] for g in offline_status["pendingGenerations"]},
                      "登録が取得できない場合の未発行世代を確認できません")
                check(verify_content(web_c) == expected_digest, "登録が取得できない場合の保存後に Redmine が応答しません")
        finally:
            registration_file.write_bytes(registration_bytes)
        remote(recovery_home, env_c, "publish", timeout=3700)
        check(not remote_status(recovery_home, env_c)["pendingGenerations"], "登録復帰後に発行できません")
        say("PASS sites.json 欠落・不完全 JSON でローカル保存と status、登録復帰後に発行")

        phase = "隔離コピーで共有オフライン・再発行・復元失敗"
        offline = root / "shared-offline"
        recovery_shared.rename(offline)
        try:
            pending = json.loads(remote(recovery_home, env_c, "save", timeout=3700).stdout)
            pending_id = pending["generation"]["id"]
            offline_status = json.loads(remote(recovery_home, env_c, "status").stdout)
            check(not pending["published"] and offline_status["lastLocalSaveAt"]
                  and pending_id in {g["id"] for g in offline_status["pendingGenerations"]},
                  "オフライン保存の未発行世代を確認できません")
            check(verify_content(web_c) == expected_digest, "オフライン保存後に Redmine が応答しません")
        finally:
            offline.rename(recovery_shared)
        remote(recovery_home, env_c, "publish", "--generation", pending_id, timeout=3700)
        published = json.loads(remote(recovery_home, env_c, "status").stdout)
        check(published["lastPublishedAt"] and not published["pendingGenerations"]
              and pending_id in {g["id"] for g in published["availableGenerations"]}, "再発行を確認できません")
        say("PASS 隔離コピーをオフラインにした保存・サービス継続・再発行")

        db = recovery_home / "redmine" / site / "mariadb"
        files = db.with_name("attachments")
        identities = [db.stat().st_ino, files.stat().st_ino]
        corrupt_archive = recovery_generations / archive.name
        corrupt_receipt = recovery_generations / receipt.name
        corrupt_archive.write_bytes(b"corrupt synthetic backup")
        remote(recovery_home, env_c, "restore", "--generation", generation, success=False)
        altered = json.loads(corrupt_receipt.read_text())
        altered["archive"] = {"size": corrupt_archive.stat().st_size,
                              "sha256": hashlib.sha256(corrupt_archive.read_bytes()).hexdigest()}
        corrupt_receipt.write_text(json.dumps(altered))
        remote(recovery_home, env_c, "restore", "--generation", generation, success=False)
        check([db.stat().st_ino, files.stat().st_ino] == identities and verify_content(web_c) == expected_digest,
              "外部ハッシュ不一致または壊れたアーカイブで元データが変化しました")
        say("PASS 外部ハッシュ不一致と壊れたアーカイブの拒否・元データ保持")
        for file in [archive, receipt]:
            shutil.copyfile(file, recovery_generations / file.name)

        journal = db.with_name("state") / "restore.json"
        argv = [cli, "--home", recovery_home, "redmine", "restore", "--site", site, "--generation", generation]
        phase = "復元の testing 中に入口を閉じたまま中断・回復"
        with subprocess.Popen([str(word) for word in argv], env=env_c, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL) as restoring:
            try:
                deadline = time.monotonic() + 150
                while restoring.poll() is None and time.monotonic() < deadline:
                    if (journal.is_file() and json.loads(journal.read_text()).get("phase") == "testing"
                            and database_ready(database_socket)):
                        restoring.send_signal(signal.SIGSTOP)
                        check(json.loads(journal.read_text()).get("phase") == "testing", "testing の停止を確認できません")
                        for port in redmine_ports(c) + [recovery_lan]:
                            with socket.socket() as sock:
                                sock.settimeout(1)
                                check(sock.connect_ex(("127.0.0.1", port)) == errno.ECONNREFUSED,
                                      f"testing 中に TCP {port} が閉じていません")
                        restoring.kill()
                        break
                    time.sleep(0.02)
                check(restoring.wait(timeout=5) == -9, "切り替え途中の中断を再現できません")
            finally:
                if restoring.poll() is None:
                    restoring.send_signal(signal.SIGCONT)
                    restoring.terminate()
                    restoring.wait(timeout=30)
        remote(recovery_home, env_c, "recover", timeout=150)
        check([db.stat().st_ino, files.stat().st_ino] == identities and verify_content(web_c) == expected_digest
              and not journal.exists(), "中断後に元の DB・添付または認証が戻りません")
        request(recovery_lan, "/login", 200)
        say("PASS testing 中に Web・Puma・LAN の待受が閉じ、中断後に DB・添付・サービスを回復")
        remote(recovery_home, env_c, "restore", "--generation", generation, timeout=3700)
        committed = remote_status(recovery_home, env_c)
        check(committed["responding"] and not committed.get("lan") and not journal.exists()
              and verify_content(web_c) == expected_digest, "確定した復元データで Web 入口が復帰しません")
        say("PASS 稼働中のサイトを確定後に再開し、復元データを確認")
    finally:
        if cleanup(recovery_home, env_c):
            shutil.rmtree(root)


try:
    if args.b2_only:
        validate_b2()
    elif args.fix1_only:
        validate_fix1()
    else:
        validate()
except (RuntimeError, OSError, subprocess.SubprocessError, ValueError) as error:
    errors.append(f"{phase}: {error}")
finally:
    if marker.is_file() and marker.read_text().strip() == str(shared):
        for action in (("stop",) if args.b2_only else ("agent-unregister", "stop")):
            try:
                redmine(action, reveal_error=True)
            except (RuntimeError, OSError, subprocess.SubprocessError) as error:
                errors.append(f"事後処理 {action}: {error}")
        try:
            current = status()
            if args.fix1_only and current.get("lan"):
                redmine("lan", "--off", reveal_error=True)
            check(not current["agentInstalled"] and not current["agentLoaded"], "LaunchAgent が残っています")
            ports = redmine_ports(current) + ([current["lan"]["port"]] if current.get("lan") else [])
            assert_stopped(current, ports)
            say("PASS 事後確認 launchd・TCP・ソケット・PID ファイル")
        except (RuntimeError, OSError, subprocess.SubprocessError) as error:
            errors.append(f"事後確認: {error}")
        if recorded:
            ps_args = ["/bin/ps", "-p", ",".join(map(str, sorted(recorded))), "-o", "pid="]
            try:
                result = subprocess.run(ps_args, capture_output=True, text=True, timeout=4)
                check(result.returncode == 1 and not result.stdout.strip() and not result.stderr.strip(),
                      f"事後確認 {ps_args}: 終了コード {result.returncode}")
                say("PASS 事後確認 プロセス")
            except (RuntimeError, OSError, subprocess.SubprocessError) as error:
                errors.append(f"事後確認 {ps_args}: {error}")
for error in errors:
    say(f"FAIL {error}")
raise SystemExit(bool(errors))
