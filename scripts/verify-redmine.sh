#!/bin/bash
set -euo pipefail
umask 077
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
if [[ "${1:-}" == --import-only ]]; then
    shift
    exec /usr/bin/python3 "$repo/scripts/verify-redmine-import.py" "$@"
fi
if [[ "${1:-}" != --unregister-only && "${1:-}" != --scope-only ]]; then
    exec /usr/bin/python3 "$repo/scripts/verify-redmine.py" "$@"
fi
scenario_mode=$1
shift
exec /usr/bin/python3 - "$repo" "$scenario_mode" "$@" <<'PYTHON'
import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import pwd
import socket
import errno
import secrets
import sys
import time
import subprocess
from urllib.parse import unquote, urlsplit

parser = argparse.ArgumentParser()
parser.add_argument("cli", type=Path)
parser.add_argument("--archive", type=Path)
parser.add_argument("--gem-cache", type=Path)
sys.path.insert(0, str(Path(sys.argv.pop(1)) / "Tests/ScopeVerification"))
from cli_diagnostics import assert_clean, report_cli_failure

mode = sys.argv.pop(1)
args = parser.parse_args()
cli = args.cli.resolve(strict=True)
test_base = (Path.home() / "lws-test").resolve()


def under_test_root(name):
    value = os.environ.get(name)
    if not value:
        parser.error(f"{name} を指定してください")
    path = Path(value).expanduser()
    resolved = path.resolve()
    if not path.is_absolute() or path != resolved or test_base not in resolved.parents:
        parser.error(f"{name} は ~/lws-test/ 配下の実パスを指定してください")
    return resolved


home = under_test_root("LOCALREDMINE_REDMINE_VERIFY_HOME")
shared = under_test_root("LOCALREDMINE_REDMINE_VERIFY_SHARED")
preferences = under_test_root("LOCALREDMINE_PREFERENCES_FILE")
build = under_test_root("LOCALREDMINE_BUILD_ROOT")
if (home.exists() or preferences.exists() or not preferences.parent.is_dir()
        or not shared.is_dir() or any(shared.iterdir())
        or home in shared.parents or shared in home.parents or home == shared
        or not build.is_dir()):
    parser.error("未作成のローカル root と設定ファイル、既存のビルドルートと空の試験用共有フォルダを指定してください")
environment = dict(os.environ, LOCALREDMINE_HOME=str(home), LOCALREDMINE_PREFERENCES_FILE=str(preferences),
                   HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1")
site, other = "unregister-main", "unregister-other"
agent = None
created = set()
phase = "検証環境の事前確認"


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(argv, *, success=True, reason=None, input=None, timeout=90):
    result = subprocess.run([str(arg) for arg in argv], env=environment, input=input,
                            capture_output=True, text=True, timeout=timeout)
    if argv[0] == cli and result.returncode != (0 if success else 1):
        target = argv[argv.index("--site") + 1] if "--site" in argv and argv[3] == "redmine" else site
        report_cli_failure(cli, home, target, environment, result.stderr, lambda data: assert_clean(data, [input]))
        raise RuntimeError(f"localredmine {argv[3:5]}: exit {result.returncode}")
    check((result.returncode == 0) == success, f"{Path(argv[0]).name} {' '.join(map(str, argv[1:4]))}: 終了コード {result.returncode}")
    if reason:
        check(result.returncode > 0 and any(word in result.stderr for word in reason), "拒否理由が一致しません")
    return result.stdout


def lws(*words, **options):
    return run([cli, "--home", home, *words], **options)


def redmine(action, *words, target=site, **options):
    return lws("redmine", action, "--site", target, *words, **options)


def status(target=site):
    return json.loads(redmine("status", "--json", target=target))


def ports(count):
    held = []
    try:
        while len(held) < count:
            port = 49152 + secrets.randbelow(16384)
            if port in {53459, 54305, 61349, 62423, 63153, 63233, 63698}:
                continue
            sock = socket.socket()
            held.append(sock)
            try:
                sock.bind(("127.0.0.1", port))
                sock.listen()
            except OSError as error:
                if error.errno == errno.EADDRINUSE:
                    held.pop().close()
                    continue
                raise RuntimeError(f"socket.bind/listen (127.0.0.1): {error}") from error
            if sock.getsockname()[1] in {80, 443, 3306, 8080, 8888, 8889, 9000, 18079, 18080}:
                held.pop().close()
        return [sock.getsockname()[1] for sock in held]
    finally:
        for sock in held:
            sock.close()


def request(port, path):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
    try:
        connection.request("GET", path)
        response = connection.getresponse()
        check(response.status == 200, f"試験用 HTTP {port} {path}: {response.status}")
        return response.read()
    finally:
        connection.close()


def sql(statement):
    info = status()
    data = Path(unquote(urlsplit(info["dataDirectory"]).path))
    database_socket = Path(info["databaseSocket"])
    check(data == home / "redmine" / site / "mariadb" and info["databaseConnected"]
          and info["database"] == "lw_unregister-main" and database_socket.is_socket(),
          "対象の試験用 MariaDB の所有・接続を確認できません")
    return run(["/opt/homebrew/opt/mariadb@11.8/bin/mariadb", "--no-defaults", "--protocol=socket",
                f"--socket={database_socket}", f"--user={pwd.getpwuid(os.getuid()).pw_name}",
                "--batch", "--skip-column-names", info["database"]], input=statement).strip()


def fingerprint(directory):
    return {str(path.relative_to(directory)): hashlib.sha256(path.read_bytes()).hexdigest()
            for path in directory.rglob("*") if path.is_file()}


def expect_state(stage):
    current = status()
    check((current.get("unregistration") or {}).get("stage") == stage,
          f"登録解除の段階が一致しません ({stage})")
    if stage == "unregistered":
        check(not current["services"] and not current.get("supervisorPID") and not current["agentLoaded"]
              and not current["agentInstalled"] and not agent.exists(), "対象サービスまたは plist が残っています")
        combined = json.loads(lws("status", "--json"))
        check(combined["redmineUnregistrations"][site]["remaining"] == [], "全体の状態 JSON に完了が表示されません")
    return current


def scenario():
    global phase, agent
    chosen = ports(6)
    run(["/bin/ps", "-p", str(os.getpid()), "-o", "pid="])
    shell = Path.home() / "Library/LaunchAgents"
    available = shell if shell.exists() else shell.parent
    check(os.access(available, os.W_OK), f"試験用 LaunchAgent の作成・解除権限がありません ({available})")
    lws("init", "--shared-root", shared)
    install_options = []
    for flag, path in (("--archive", args.archive), ("--gem-cache", args.gem_cache)):
        if path is not None:
            install_options.extend((flag, path.resolve(strict=True)))

    phase = "2 つの試験用 Redmine の準備"
    for index, target in enumerate((site, other)):
        lws("site", "create", "--kind", "redmine", "--id", target)
        created.add(target)
        puma, web, db_admin = chosen[index * 3:index * 3 + 3]
        redmine("install", "--puma-port", puma, "--web-port", web, "--db-admin-port", db_admin,
                *install_options, target=target, timeout=3700)
    label = status()["launchdLabel"]
    expected_label = "org.localredmineserver.redmine." + hashlib.sha256(os.fsencode(home)).hexdigest()[:24] + "." + site
    check(label == expected_label, "対象の試験用 launchd ラベルが一致しません")
    plist = shell / f"{label}.plist"
    check(not plist.exists() and not plist.is_symlink(), "登録解除検証用 plist が既に存在します")
    agent = plist
    redmine("start", target=other)
    other_before = status(other)
    check(other_before["responding"], "比較用 Redmine を起動できません")

    def verify_neighbors():
        check(status(other)["services"] == other_before["services"], "別の Redmine の PID が変化しました")
        request(chosen[4], "/login")

    if mode == "--scope-only":
        phase = "別サイト照合と LaunchAgent の降格・再生成・解放"
        target = "redmine:" + site
        redmine("stop")
        neighbor = home / "redmine" / other
        journal = (neighbor / "state/install.json").read_bytes()
        record = (neighbor / "run/mariadb.json").read_bytes()
        data = (neighbor / "mariadb").stat().st_ino
        lws("db-admin", "db-start", "--target", target)
        check(status()["scope"] == "db", "専用 DB の単独起動を確認できません")
        verify_neighbors()
        check(record == (neighbor / "run/mariadb.json").read_bytes() and journal == (neighbor / "state/install.json").read_bytes()
              and data == (neighbor / "mariadb").stat().st_ino, "別サイトの記録またはデータ領域が変わりました")
        redmine("agent-register", success=False, reason=("DB", "保持", "administration", "MariaDB"))
        lws("db-admin", "db-stop", "--target", target)
        redmine("agent-register")
        full = status()
        lws("db-admin", "db-start", "--target", target)
        redmine("stop")
        db = status()
        check(db["agentLoaded"] and db["scope"] == "db" and db["services"] == {"mariadb": full["services"]["mariadb"]},
              "agent の降格で DB が変化しました")
        # Use the verified synthetic label, exactly as in the registration test.
        job = f"gui/{os.geteuid()}/{label}"
        run(["/bin/launchctl", "kill", "SIGTERM", job])
        deadline = time.monotonic() + 70
        while time.monotonic() < deadline:
            after = status()
            if after.get("scope") == "db" and after.get("supervisorPID") != db["supervisorPID"]:
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("同じログインで agent が db に戻りませんでした")
        check(set(after["services"]) == {"mariadb"}, "再生成時にサイトが起動しました")
        lws("db-admin", "db-stop", "--target", target)
        check(not status()["agentLoaded"] and not status()["services"], "最後の保持解放で agent が停止しませんでした")
        redmine("start")
        check(status().get("scope") == "full" and status()["responding"], "明示再開で full に戻りませんでした")
        verify_neighbors()
        print("PASS 2 サイトと通常 PHP の隔離、agent の降格、同じログインでの再生成、保持解放と明示再開", flush=True)
        return

    phase = "試験データの作成・保存"
    redmine("agent-register")
    check(status()["agentLoaded"] and status()["responding"], "試験対象の LaunchAgent が稼働していません")
    sql("CREATE TABLE lws_verify (value VARCHAR(30)); INSERT INTO lws_verify VALUES ('saved');")
    workspace = home / "redmine" / site
    attachment = workspace / "attachments" / "lws-test.bin"
    attachment.write_bytes(b"saved attachment")
    saved = json.loads(redmine("save", timeout=3700))
    check(saved["published"], "試験データを発行できません")
    generation = saved["generation"]["id"]
    sql("UPDATE lws_verify SET value = 'retained';")
    attachment.write_bytes(b"retained attachment")
    data_id = (workspace / "mariadb").stat().st_ino
    registry = (shared / "sites.json").read_bytes()
    generation_path = shared / "redmine-backups" / site
    generations = fingerprint(generation_path)
    check(bool(generations), "共有保存世代がありません")

    phase = "稼働中の登録解除とデータの再登録"
    redmine("unregister")
    expect_state("unregistered")
    check((workspace / "mariadb").stat().st_ino == data_id and attachment.read_bytes() == b"retained attachment"
          and fingerprint(generation_path) == generations and (shared / "sites.json").read_bytes() == registry,
          "登録解除でデータ領域、添付、保存世代、共有登録のいずれかが変化しました")
    lws("site", "create", "--kind", "redmine", "--id", site, success=False)
    redmine("install", success=False)
    redmine("start", success=False)
    redmine("reattach")
    expect_state(None)
    redmine("start")
    check(sql("SELECT value FROM lws_verify;") == "retained" and attachment.read_bytes() == b"retained attachment",
          "再登録後に元の試験データを読み取れません")
    verify_neighbors()
    print("PASS 稼働中の登録解除、同一 ID の新規導入拒否、再登録・元データの一致", flush=True)

    phase = "停止済み登録解除と保存世代からの復元"
    redmine("stop")
    redmine("unregister")
    expect_state("unregistered")
    restored = json.loads(redmine("restore", "--generation", generation, *install_options, timeout=3700))
    backup = Path(unquote(urlsplit(restored["backup"]).path)) / "workspace"
    check((backup / "mariadb").stat().st_ino == data_id
          and (backup / "attachments" / attachment.name).read_bytes() == b"retained attachment",
          "復元時に旧 DB または旧添付が保持されませんでした")
    expect_state(None)
    redmine("start")
    check(sql("SELECT value FROM lws_verify;") == "saved" and attachment.read_bytes() == b"saved attachment"
          and fingerprint(generation_path) == generations, "保存世代の復元結果が不一致です")
    verify_neighbors()
    redmine("stop")
    print("PASS 停止済みの登録解除、保存世代からの復元、復元前データの保持", flush=True)

    phase = "plist 削除失敗からの再試行と取消"
    for action in ("retry", "cancel"):
        redmine("agent-register")
        check(agent.is_file() and not agent.is_symlink(), "試験対象の plist がありません")
        run(["/usr/bin/chflags", "uchg", agent])
        redmine("unregister", success=False)
        current = expect_state("removingAgent")
        check(current["unregistration"]["completed"] == ["stopping"] and not current["agentLoaded"],
              "失敗直前の停止が記録されていません")
        if action == "cancel":
            redmine("unregister", "--cancel")
            expect_state(None)
            check(not status().get("supervisorPID") and agent.is_file(), "取消後の停止状態を確認できません")
        run(["/usr/bin/chflags", "nouchg", agent])
        if action == "retry":
            redmine("unregister")
            expect_state("unregistered")
            redmine("reattach")
        verify_neighbors()
    print("PASS plist 削除失敗からの再試行と取消、別 Redmine と PHP の非干渉", flush=True)


def cleanup_step(name, action):
    try:
        action()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"FAIL {name}: {error}", flush=True)
        return False
    return True


def unprotect_agent():
    if agent.is_file() and not agent.is_symlink():
        run(["/usr/bin/chflags", "nouchg", agent])


def verify_agent_removed():
    check(not agent.exists() and not agent.is_symlink() and not status()["agentLoaded"],
          "試験用 LaunchAgent が残っています")


failed = False
try:
    scenario()
except (OSError, KeyError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
    failed = True
    print(f"FAIL {phase}: {error}", flush=True)
finally:
    if mode == "--scope-only" and site in created and (home / "redmine" / site / "run/db-admin-hold.json").is_file():
        failed |= not cleanup_step("保持中のサイトを降格", lambda: redmine("stop"))
        failed |= not cleanup_step("試験用 DB の保持解放", lambda: lws("db-admin", "db-stop", "--target", "redmine:" + site))
    if agent is not None:
        failed |= not cleanup_step("試験用 plist の保護解除", unprotect_agent)
        state = None
        try:
            state = (status().get("unregistration") or {}).get("stage")
            if state and state != "unregistered":
                redmine("unregister", "--cancel")
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            failed = True
            print(f"FAIL 試験用 Redmine の登録解除の取消: {error}", flush=True)
        if state != "unregistered":
            failed |= not cleanup_step("試験用 LaunchAgent の解除", lambda: redmine("agent-unregister"))
        failed |= not cleanup_step("試験用 LaunchAgent の確認", verify_agent_removed)
    for target in sorted(created):
        failed |= not cleanup_step(f"試験用 Redmine の停止 ({target})", lambda: redmine("stop", target=target))
raise SystemExit(failed)
PYTHON
