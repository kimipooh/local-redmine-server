"""Additional checks on the completed, synthetic --scope-only fixture."""
from pathlib import Path
import argparse
import errno
import json
import os
import secrets
import signal
import socket
import subprocess
import time
from cli_diagnostics import assert_clean, report_cli_failure

test_secrets = []

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("fixture", type=Path, help="completed case under ~/lws-test/dbadmin-<run>")
fixture = parser.parse_args().fixture.absolute()
base = fixture.parent
assert fixture.resolve(strict=True) == fixture and base.parent == Path.home() / "lws-test"
assert base.name == "gui-2200" or (base.name.startswith("dbadmin-") and base.name[8:].isdigit())
home = fixture / "redmine-home"
bins = fixture / "bin"
cli = bins / "localredmine"
site = "unregister-main"
target = "redmine:" + site
workspace = home / "redmine" / site
run = workspace / "run"
environment = dict(os.environ, LOCALREDMINE_HOME=str(home), LOCALREDMINE_PREFERENCES_FILE=str(fixture / "test-preferences.json"),
                   HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1", LOCALREDMINE_LANGUAGE="en")

def lws(*args, ok=True, input=None):
    got = subprocess.run([cli, "--home", home, *args], env=environment, capture_output=True,
                         input=input, text=True, timeout=125)
    if got.returncode != (0 if ok else 1):
        report_cli_failure(cli, home, site, environment, got.stderr, lambda data: assert_clean(data, test_secrets))
        raise RuntimeError(f"{args[:2]} returned {got.returncode}")
    return got.stdout if ok else got.stderr

def require_reason(reason, *terms):
    if not any(term in reason.lower() for term in terms):
        report_cli_failure(cli, home, site, environment, reason, lambda data: assert_clean(data, test_secrets))
        raise AssertionError(f"expected refusal mentioning {terms}")

def red(action, *args, **kw):
    return lws("redmine", action, "--site", site, *args, **kw)

def db(action, **kw):
    return lws("db-admin", action, "--target", target, **kw)

def status():
    return json.loads(red("status","--json"))

def app_probe(*args):
    subprocess.run([bins / "quit-probe", home, *args], env=environment, check=True, timeout=100,
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

def supervisor_signal(process, sig):
    exact = f"{cli} --home {home} redmine supervise --site {site} --mode direct"
    assert json.loads((run/"supervisor-direct.json").read_text())["process"] == process
    assert process["executable"] == str(cli)
    assert subprocess.check_output(["/bin/ps", "-ww", "-p", str(process["pid"]), "-o", "command="],text=True).strip() == exact
    os.kill(process["pid"], sig)

assert home.resolve() == home and cli.resolve() == cli
assert not status()["services"] and not status()["agentInstalled"]
try:
    app_probe("db-start")
    original = json.loads((run/"mariadb.json").read_text())["process"]
    red("restart")
    assert status()["scope"] == "full" and json.loads((run/"mariadb.json").read_text())["process"] == original
    print(f"PASS restart promoted dedicated DB pid={original['pid']} start={original['start']}", flush=True)
    db("db-start")
    pids = status()["services"]
    process = json.loads((run/"supervisor-direct.json").read_text())["process"]
    supervisor_signal(process, signal.SIGSTOP)
    try:
        started = time.monotonic()
        detail = red("stop", ok=False)
        require_reason(detail, "cancel", "取り消")
        assert not (run/"scope-request.json").exists()
        print(f"PASS paused supervisor returned cancellation in {time.monotonic()-started:.2f}s", flush=True)
    finally:
        supervisor_signal(process, signal.SIGCONT)
    time.sleep(1)
    assert status()["services"] == pids and status()["scope"] == "full"
    app_probe()
    assert status()["services"] == pids and status()["scope"] == "full" and not (run/"db-admin-hold.json").exists()
    print("PASS no late demotion and quit releases only the full-scope hold", flush=True)
    db("db-start")
    # The runtime configuration still names an address removed since launch.
    apache_config = workspace / "config/httpd.conf"
    saved_config = apache_config.read_bytes()
    with socket.socket() as listener:
        while True:
            port = 49152 + secrets.randbelow(16384)
            if port in {53459, 54305, 61349, 62423, 63153, 63233, 63698}:
                continue
            try:
                listener.bind(("0.0.0.0", port))
                break
            except OSError as error:
                if error.errno != errno.EADDRINUSE:
                    raise
        listener.listen()
        old_port = listener.getsockname()[1]
        apache_config.write_bytes(saved_config + f"\nListen 192.0.2.199:{old_port}\n".encode())
        try:
            red("stop", ok=False)
            partial = status()
            assert partial["supervisorPID"] == process["pid"] and partial.get("scope") is None
            assert set(partial["services"]) == {"mariadb"}
            db("db-start", ok=False)
            db("db-stop", ok=False)
            red("start", ok=False)
            listener.close()
            red("stop")
            assert status()["scope"] == "db" and (run / "db-admin-hold.json").exists()
            assert json.loads((run / "mariadb.json").read_text())["process"] == original
        finally:
            apache_config.write_bytes(saved_config)
    print("PASS vanished LAN address with and without a wildcard listener", flush=True)
    print("PASS repeated demotion retained the same held database after partial closure", flush=True)
    red("start")
    app_probe("interrupt-apache")
    for _ in range(100):
        state = status()
        if state.get("scope") == "db":
            break
        time.sleep(.25)
    assert set(state["services"]) == {"mariadb"} and state["startupFailure"]
    assert json.loads((run / "mariadb.json").read_text())["process"] == original
    red("start")
    app_probe()
    print("PASS loss of the owned site Apache closed Web and preserved the held database generation", flush=True)
    password=secrets.token_urlsafe(35)
    test_secrets.append(password)
    lws("db-admin","set-password","--target",target,"--password-stdin",input=password+"\n")
    red("stop")
    db("open")
    assert not list((home/"run").glob("php-fpm*.json"))
    assert not any((home/"run"/(service+".json")).exists() for service in ("apache","mariadb"))
    assert status()["scope"] == "db" and set(status()["services"]) == {"mariadb"}
    admin_run = home / "run/db-admin/run"
    web = json.loads((admin_run / "instance.json").read_text())
    processes = [json.loads((admin_run / (name + ".json")).read_text())["process"]
                 for name in ("apache", "php-fpm")]
    assert {p["pid"] for p in processes} == {p["pid"] for p in web["webProcesses"].values()}
    with socket.create_connection(("127.0.0.1", web["port"]), timeout=2):
        pass
    app_probe()
    for p in processes:
        observed = subprocess.run(["/bin/ps", "-p", str(p["pid"]), "-o", "pid="], capture_output=True)
        assert observed.returncode == 1 and not observed.stdout.strip(), "management child still present"
    with socket.socket() as probe:
        probe.settimeout(2)
        assert probe.connect_ex(("127.0.0.1", web["port"])) == errno.ECONNREFUSED
    assert not status()["services"] and not status().get("supervisorPID") and not (run/"db-admin-hold.json").exists()
    print("PASS stopped open and quit stop dedicated DB, supervisor and management Web", flush=True)
    red("start")
    db("open")
    assert not (run/"db-admin-hold.json").exists()
    red("stop")
    assert status()["scope"] == "db"
    lws("db-admin","stop")
    reason = red("save", ok=False)
    require_reason(reason, "maintenance", "保守")
    db_before = json.loads((run/"mariadb.json").read_text())["process"]
    red("restart")
    assert status()["scope"] == "full" and json.loads((run/"mariadb.json").read_text())["process"] == db_before
    print("PASS restart from unheld db scope also preserved the same generation", flush=True)
    db("open")
    red("stop")
    lws("db-admin","stop")
    env_file = workspace / "app/config/environment.rb"
    original = env_file.read_bytes()
    try:
        env_file.write_text("raise 'synthetic Puma boot failure'")
        reason = red("start", ok=False)
        require_reason(reason, "puma")
    finally:
        env_file.write_bytes(original)
    for _ in range(30):
        if not status()["services"] and not status().get("supervisorPID"):
            break
        time.sleep(.2)
    assert not status()["services"] and not status().get("supervisorPID")
    print("PASS Web-only demotion, maintenance refusal and promotion failure without hold cleans all children", flush=True)
    red("agent-register")
    try:
        active = json.loads((run / "lan.json").read_text())
        assert active["configuration"]["settings"]["enabled"] is False
        next_interface = "en998" if active["configuration"]["settings"].get("interface") == "en999" else "en999"
        red("lan", "--off", "--auto", "--interface", next_interface)
        assert status()["lanChangesPending"]
        before = json.loads((run / "mariadb.json").read_text())["process"]
        app_probe("interrupt-database")
        end = time.monotonic() + 100
        while time.monotonic() < end:
            state = status()
            if state.get("scope") == "full" and state["services"].get("mariadb") != before["pid"] and state["responding"]:
                break
            time.sleep(.4)
        assert state["scope"] == "full" and state["services"]["mariadb"] != before["pid"]
        assert json.loads((run / "lan.json").read_text()) == active and state["lanChangesPending"]
        print("PASS same agent recovered a dead dedicated database using the original disabled LAN settings", flush=True)
        db("open")
        red("stop")
        lws("db-admin","stop")
        try:
            env_file.write_text("raise 'synthetic agent Puma failure'")
            reason = red("start", ok=False)
            require_reason(reason, "puma")
        finally:
            env_file.write_bytes(original)
        state = status()
        assert not state["agentLoaded"] and not state["services"] and not state.get("supervisorPID")
        print("PASS failed unheld agent promotion boots out the synthetic KeepAlive job", flush=True)
    finally:
        # An interrupted demotion can leave the administration Web using this DB.
        lws("db-admin", "stop")
        red("agent-unregister")
finally:
    lws("db-admin","stop")
    red("stop")
    if status().get("scope") == "db":
        db("db-stop")
