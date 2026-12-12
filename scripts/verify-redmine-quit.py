"""Exercise Redmine quit/save against a disposable app and synthetic data on macOS."""

import datetime
import fcntl
import gzip
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import pwd
import select
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import time
from urllib.parse import unquote, urlsplit

slot, products, log_dir = map(Path, sys.argv[1:4])
trial = sys.argv[4]
assert slot.parent == Path.home() / "lws-test" and slot.name.startswith("lq-")
assert not slot.is_symlink() and trial.startswith("quit-gui")
source = Path(__file__).resolve().parent.parent
site = "quit-test"
app = slot / "Local Redmine Server.app"
contents = app / "Contents"
binary = contents / "MacOS/LocalRedmineServer"
cli = contents / "MacOS/localredmine"
ax = slot / "window-helper"
shared = slot / "shared"
home = slot / "primary"
restore_home = slot / "restore"
work = home / "redmine" / site
generations = work / "state/generations"
published = shared / "redmine-backups" / site
maria = Path("/opt/homebrew/opt/mariadb@11.8/bin/mariadb")
pid = None
exit_queue = None
manual = None
tracked_pids = set()
log_streams = []

SUCCESS = ("Redmine save completed", "Redmine の保存完了")
FAILURE = ("Couldn’t finish before quitting", "終了前の処理を完了できませんでした")
REUSE = ("Reused the generation", "を再利用")
CONFIRM = ("Close", "閉じる")


def say(*words):
    print(datetime.datetime.now().astimezone().isoformat(timespec="seconds"), *words, flush=True)


def run(args, *, data=None, timeout=90, required=True):
    result = subprocess.run([str(arg) for arg in args], input=data, capture_output=True, timeout=timeout, cwd=slot)
    if required and result.returncode:
        raise RuntimeError(f"{Path(args[0]).name} exit={result.returncode}")
    return result


def until(callback, timeout=45, interval=0.12):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = callback()
        if value:
            return value
        time.sleep(interval)
    raise RuntimeError("Timed out waiting for isolated GUI/service")


def bundle():
    binary.parent.mkdir(parents=True)
    for target in (binary, cli):
        shutil.copy2(products / target.name, target)
    resources = contents / "Resources"
    resources.mkdir()
    core = "LocalRedmineServer_LocalWebCore.bundle"
    shutil.copytree(products / core, resources / core)
    for language in ("ja", "en"):
        name = f"{language}.lproj"
        shutil.copytree(source / "Sources/LocalWebStack/Resources" / name, resources / name)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "org.localredmineserver.app",
        "CFBundleName": "Local Redmine Server",
        "CFBundleExecutable": "LocalRedmineServer",
        "CFBundlePackageType": "APPL",
        "CFBundleDevelopmentRegion": "en",
        "CFBundleLocalizations": ["ja", "en"],
        "CFBundleShortVersionString": "1.0.0",
        "CFBundleVersion": "5.0.0",
        "LRSReleaseTag": "1.0.0",
    }))
    result = run(["/usr/bin/swiftc", "-module-cache-path", slot / "modules",
                  source / "scripts/verify-redmine-quit-window.swift", "-o", ax], required=False)
    if result.returncode:
        print(result.stderr.decode(errors="replace"), flush=True)
        raise RuntimeError("Accessibility helper did not compile")


def red(action, *args, root=home, **kwargs):
    return run([cli, "--home", root, "redmine", action, "--site", site, *args], **kwargs)


def status(root=home):
    return json.loads(red("status", "--json", root=root).stdout)


def ports():
    probes = []
    try:
        for port in range(40200, 41000):
            probe = socket.socket()
            try:
                probe.bind(("127.0.0.1", port))
            except OSError:
                probe.close()
                continue
            probes.append(probe)
            if len(probes) == 2:
                return [probe.getsockname()[1] for probe in probes]
    finally:
        for probe in probes:
            probe.close()
    raise RuntimeError("No isolated test ports")


def sql(current, statement):
    assert current["database"] == "lw_" + site
    location = urlsplit(current["dataDirectory"])
    assert location.scheme == "file" and not location.netloc
    data = Path(unquote(location.path))
    assert data.is_relative_to(slot) and data.parent.name == site
    return run([maria, "--no-defaults", "--protocol=socket", "--socket=" + current["databaseSocket"],
                "--user=" + pwd.getpwuid(os.getuid()).pw_name, "--batch", "--skip-column-names",
                current["database"]], data=statement.encode(), timeout=12).stdout.decode().strip()


def change(current, revision, *, first=False):
    payload = f"synthetic attachment revision {revision}\n".encode()
    subject = f"synthetic ticket revision {revision}"
    description = f"synthetic description revision {revision}"
    sha256 = hashlib.sha256(payload).hexdigest()
    if first:
        sql(current, "INSERT INTO issues (tracker_id,project_id,subject,description,status_id,priority_id,author_id,created_on,updated_on) "
            f"VALUES (1,1,'{subject}','{description}',1,1,1,NOW(),NOW());"
            "INSERT INTO attachments (filename,disk_filename,filesize,digest,author_id,created_on,container_id,container_type) "
            f"VALUES ('quit.bin','quit.bin',{len(payload)},'{sha256}',1,NOW(),1,'Issue');")
    else:
        sql(current, f"UPDATE issues SET subject='{subject}',description='{description}',updated_on=NOW() WHERE id=1;"
            f"UPDATE attachments SET filesize={len(payload)},digest='{sha256}' WHERE disk_filename='quit.bin';")
    (work / "attachments/quit.bin").write_bytes(payload)
    return subject, description, len(payload), sha256


def verify_restored(current, expected):
    subject, description, size, sha256 = expected
    assert sql(current, "SELECT subject,description FROM issues WHERE id=1").split("\t") == [subject, description]
    assert sql(current, "SELECT CONCAT(filesize,':',digest) FROM attachments WHERE disk_filename='quit.bin'") == f"{size}:{sha256}"
    attached = restore_home / "redmine" / site / "attachments/quit.bin"
    assert attached.stat().st_size == size and hashlib.sha256(attached.read_bytes()).hexdigest() == sha256
    say("restored separate root", f"subject={subject!r} description={description!r} attachment_sha256={sha256}")


def assert_http(current, phase):
    parse = urlsplit(current["activeWebURL"])
    assert parse.hostname == "127.0.0.1" and 40200 <= parse.port < 41000
    connection = http.client.HTTPConnection(parse.hostname, parse.port, timeout=5)
    try:
        connection.request("GET", "/login")
        response = connection.getresponse()
        assert response.status == 200 and b"Redmine" in response.read()
        say(phase, "HTTP=200", "supervisor=" + str(current["supervisorPID"]), json.dumps(current["services"], sort_keys=True))
    finally:
        connection.close()


def gui_pid():
    procs = run(["/bin/ps", "-axww", "-o", "pid=,command="]).stdout.decode()
    found = [int(line.strip().split()[0]) for line in procs.splitlines()
             if line.strip().split(maxsplit=1)[1:] == [str(binary)]]
    assert len(found) <= 1
    return found[0] if found else None


def ui(action, *args, required=True):
    assert pid == gui_pid()
    return run([ax, pid, app, action, *args], required=required, timeout=8)


def text(*names, timeout=75):
    try:
        until(lambda: ui("text", *names, required=False).returncode == 0, timeout=timeout)
    except RuntimeError:
        say("missing UI label", names)
        raise


def activate_gui():
    global pid, exit_queue
    home_var = f"LOCALREDMINE_HOME={home}"
    prefs_var = f"LOCALREDMINE_PREFERENCES_FILE={slot / 'prefs.json'}"
    run(["/usr/bin/open", "-n", "--env", home_var, "--env", prefs_var, app])
    pid = until(gui_pid)
    args = run(["/bin/ps", "eww", "-o", "command=", "-p", pid]).stdout.split()
    assert home_var.encode() in args and prefs_var.encode() in args
    capture_logs(pid)
    exit_queue = select.kqueue()
    note_exitstatus = 0x04000000  # Darwin sys/event.h, omitted by Python's select.
    event = select.kevent(pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD,
                          fflags=select.KQ_NOTE_EXIT | note_exitstatus)
    exit_queue.control([event], 0, 0)
    until(lambda: ui("ready", required=False).returncode == 0)
    text("Quit Test", timeout=25)
    say("GUI PID", pid, "isolated home and preferences verified")


def request_quit(action):
    if action != "close":
        log = log_dir / f"{trial}-events-{pid}.log"
        if ui(action, required=False).returncode == 0:
            try:
                until(lambda: "applicationShouldTerminate received" in log.read_text(), timeout=2)
                say("quit delivered via", action)
                return
            except RuntimeError:
                pass
        say("quit input fell back to window close", action)
    ui("close")


def successful_quit(*, reused=False, evidence=None):
    text(*SUCCESS)
    if reused:
        text(*REUSE)
    if evidence:
        ui("snapshot", log_dir.parent / f"{trial}-{evidence}.png")
    ui("press", *CONFIRM)
    wait_for_exit(f"reused={reused}")


def wait_for_exit(outcome):
    global pid, exit_queue
    events = exit_queue.control(None, 1, 20)
    assert len(events) == 1 and events[0].ident == pid, events
    assert events[0].fflags & 0x04000000 and events[0].data == 0, events
    until(lambda: gui_pid() is None)
    say("normal GUI quit", f"pid={pid} kqueue_exit_status={events[0].data}", outcome)
    exit_queue.close()
    exit_queue = None
    pid = None


def validate_generation(generation, expected):
    receipt = json.loads((published / f"{generation}.json").read_text())
    local_dir = generations / "retained" / generation
    local = local_dir / f"{generation}.redmine.tar.gz"
    remote = published / local.name
    for artifact in (local, remote):
        blob = artifact.read_bytes()
        assert receipt["archive"]["size"] == len(blob)
        assert receipt["archive"]["sha256"] == hashlib.sha256(blob).hexdigest()
        with tarfile.open(artifact, "r:gz") as tar:
            manifest = json.load(tar.extractfile("manifest.json"))
            assert manifest["generation"]["id"] == generation and manifest["generation"]["version"] == 1
            assert len(manifest["contentDigest"]) == 64
            for name, details in manifest["files"].items():
                data = tar.extractfile(name).read()
                assert details["sha256"] == hashlib.sha256(data).hexdigest() and details["size"] == len(data)
            dump = gzip.decompress(tar.extractfile("db.sql.gz").read())
            assert all(value.encode() in dump for value in expected[:2])
            import io
            with tarfile.open(fileobj=io.BytesIO(tar.extractfile("files.tar.gz").read()), mode="r:gz") as attachments:
                payload = attachments.extractfile("./quit.bin").read()
                assert len(payload) == expected[2] and hashlib.sha256(payload).hexdigest() == expected[3]
    assert [folder.name for folder in local_dir.parent.iterdir()] == [generation]
    say("local and shared generation verified", generation, "archive_sha256=" + receipt["archive"]["sha256"],
        "attachment_sha256=" + expected[3], "shared_count=" + str(len(list(published.glob("*.json")))))


def last_result():
    return json.loads((work / "state/save-status.json").read_text())["lastResult"]


def stopped():
    current = status()
    assert not current.get("supervisorPID") and not current["services"] and not current["databaseConnected"]
    assert not current["agentLoaded"] and not current["agentInstalled"]


def verify_share_failure(current, previous_generation):
    expected = change(current, 3)
    published.chmod(0o500)
    try:
        activate_gui()
        ui("close")
        text(*FAILURE)
        text("Saved locally", "ローカルに保存済み")
        assert ui("text", *SUCCESS, required=False).returncode != 0
        ui("snapshot", log_dir.parent / f"{trial}-share-failed.png")
        failed_result = last_result()
        failed_generation = failed_result["generation"]["id"]
        assert failed_result["published"] is False
        say("shared publication failure reason", failed_result["publicationError"])
        assert (generations / "pending" / failed_generation).is_dir()
        assert (generations / "retained" / previous_generation).is_dir()
        assert (published / f"{previous_generation}.json").is_file()
        ui("press", "Cancel Quit", "終了をキャンセル")
        until(lambda: ui("text", *FAILURE, required=False).returncode != 0)
        assert gui_pid() == pid
        assert_http(status(), "share failure and canceled quit")
        ui("close")
        text(*FAILURE)
    finally:
        published.chmod(0o700)
    ui("press", "Retry", "再試行")
    successful_quit(reused=True)
    validate_generation(failed_generation, expected)
    return failed_generation


def verify_discard(current, previous_generation):
    change(current, 4)
    published.chmod(0o500)
    try:
        activate_gui()
        ui("close")
        text(*FAILURE)
        ui("press", "Quit Without Saving…", "保存せずに終了…")
        text("Quit without saving?", "保存せずに終了しますか？")
        assert ui("text", *SUCCESS, required=False).returncode != 0
        ui("press", "Quit Without Saving", "保存せずに終了")
        wait_for_exit("confirmed quit without saving after publication failure")
        assert (published / f"{previous_generation}.json").is_file()
        assert last_result()["published"] is False
    finally:
        published.chmod(0o700)


def capture_logs(process):
    assert process not in tracked_pids
    tracked_pids.add(process)
    predicate = (f'processIdentifier == {process} AND '
                 '((subsystem == "org.localredmineserver.app" AND category == "quit") OR '
                 '(subsystem == "org.localredmineserver.core" AND category == "redmine-backup"))')
    with (log_dir / f"{trial}-events-{process}.log").open("wb") as output:
        stream = subprocess.Popen(["/usr/bin/log", "stream", "--style", "compact", "--level", "info",
                                   "--predicate", predicate], cwd=slot, stdout=output, stderr=output)
    log_streams.append(stream)


def cleanup():
    if manual is not None and manual.poll() is None:
        manual.terminate()
        manual.wait(timeout=45)
    if pid is not None and gui_pid() == pid:
        # Only terminate the test process after verifying the exact bundled executable.
        os.kill(pid, signal.SIGTERM)
        try:
            until(lambda: gui_pid() is None, timeout=12)
        except RuntimeError:
            assert gui_pid() == pid
            os.kill(pid, signal.SIGKILL)
            until(lambda: gui_pid() is None, timeout=10)
    for root in (restore_home, home):
        if not (root / "redmine" / site / "state/install.json").exists():
            continue
        current = status(root)
        if current.get("installed") or current["installationStage"] == "complete":
            red("stop", root=root, timeout=95)
            if current["agentInstalled"]:
                red("agent-unregister", root=root, timeout=95)
            current = status(root)
        assert not current["services"] and not current.get("supervisorPID") and not current["agentLoaded"] and not current["agentInstalled"]
        say("cleanup verified", root.name, "services=0 agents=0")
    for stream in log_streams:
        if stream.poll() is None:
            stream.send_signal(signal.SIGINT)
        stream.wait(timeout=15)


try:
    bundle()
    for root in (home, restore_home):
        run([cli, "--home", root, "init", "--shared-root", shared])
    run([cli, "--home", home, "site", "create", "--kind", "redmine", "--id", site, "--name", "Quit Test"])
    puma_port, web_port = ports()
    installed = red("install", "--locale", "en", "--puma-port", puma_port, "--web-port", web_port,
                    timeout=1100, required=False)
    say("install", f"exit={installed.returncode}")
    if installed.returncode:
        # Emit only product installation phases, never shell or DB diagnostic output.
        say("installation_stage", status().get("installationStage"))
        raise RuntimeError("Isolated Redmine installation failed")
    red("start", timeout=155)
    first = status()
    for folder in (work.parent, shared):
        (folder / ".DS_Store").write_bytes(b"synthetic")
    (work.parent / "ordinary-file").write_bytes(b"synthetic")
    change(first, 0, first=True)
    expected = change(first, 1)
    assert_http(first, "before window close")
    activate_gui()
    target = log_dir.parent / f"{trial}-saving.png"
    shot = ui("close-capture", target, required=False)
    say("window close screenshot", shot.stdout.decode().strip(), f"helper_exit={shot.returncode}")
    assert shot.returncode == 0 and target.stat().st_size > 10000
    successful_quit()
    first_generation = last_result()["generation"]["id"]
    validate_generation(first_generation, expected)
    current = status()
    assert current["supervisorPID"] == first["supervisorPID"]
    assert all(current["services"][service] == first["services"][service] for service in ("mariadb", "apache"))
    assert_http(current, "after GUI exit")
    if trial.endswith("-share"):
        retried = verify_share_failure(current, first_generation)
        verify_discard(status(), retried)
        raise SystemExit(0)

    restored = json.loads(red("restore", "--generation", first_generation, root=restore_home, timeout=1100).stdout)
    assert restored["generation"]["id"] == first_generation
    red("start", root=restore_home, timeout=155)
    verify_restored(status(restore_home), expected)
    red("stop", root=restore_home, timeout=95)

    expected = change(current, 2)
    red("stop", timeout=95)
    stopped()
    database_log = work / "logs/mariadb.log"
    before = database_log.read_bytes()
    activate_gui()
    request_quit("shortcut")
    text("Skipped because the site was stopped.", "停止中のため保存対象外")
    ui("press", *CONFIRM)
    wait_for_exit("stopped site skipped")
    assert before == database_log.read_bytes() and last_result()["generation"]["id"] == first_generation
    stopped()
    say("stopped site was skipped on quit; MariaDB log identical", f"bytes={len(before)}")

    saved = json.loads(red("save", timeout=180).stdout)
    stopped_generation = saved["generation"]["id"]
    assert stopped_generation != first_generation and saved["published"] and not saved["reused"]
    validate_generation(stopped_generation, expected)
    stopped()

    # Keep Finder metadata for every quit. The ordinary file was needed only
    # to exercise quit enumeration, so it need not affect port discovery on start.
    (work.parent / "ordinary-file").unlink()
    red("start", timeout=155)
    current = status()
    verify_share_failure(current, stopped_generation)

    current = status()
    previous = change(current, 4)
    activate_gui()
    directory_fd = os.open(published, os.O_RDONLY)
    try:
        fcntl.flock(directory_fd, fcntl.LOCK_EX)
        before = set((generations / "pending").iterdir())
        manual = subprocess.Popen([str(cli), "--home", str(home), "redmine", "save", "--site", site],
                                  cwd=slot, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        capture_logs(manual.pid)
        until(lambda: set((generations / "pending").iterdir()) - before, timeout=45)
        expected = change(current, 5)
        request_quit("menu")
        gui_log = log_dir / f"{trial}-events-{pid}.log"
        until(lambda: "save preparation frame drawn" in gui_log.read_text(), timeout=10)
        assert manual.poll() is None and ui("text", *SUCCESS, required=False).returncode != 0
        say("quit waits for active CLI save", f"cli_pid={manual.pid}")
    finally:
        os.close(directory_fd)
    stdout, _ = manual.communicate(timeout=75)
    assert manual.returncode == 0
    earlier = json.loads(stdout)["generation"]["id"]
    successful_quit()
    latest = last_result()["generation"]["id"]
    assert earlier != latest
    with tarfile.open(published / f"{earlier}.redmine.tar.gz", "r:gz") as tar:
        earlier_sql = gzip.decompress(tar.extractfile("db.sql.gz").read())
        assert previous[0].encode() in earlier_sql and expected[0].encode() not in earlier_sql
    validate_generation(latest, expected)
    assert_http(status(), "after waiting and saving again")

    red("stop", timeout=95)
    run([cli, "--home", home, "db-admin", "db-start", "--target", f"redmine:{site}"])
    db_only = status()
    assert db_only["scope"] == "db" and set(db_only["services"]) == {"mariadb"}
    assert (work / "run/db-admin-hold.json").is_file()
    change(db_only, 6)
    activate_gui()
    ui("close")
    text("Skipped because the site was stopped.", "停止中のため保存対象外")
    ui("press", *CONFIRM)
    wait_for_exit("DB-only site skipped")
    stopped()
    assert not (work / "run/db-admin-hold.json").exists()
    assert last_result()["generation"]["id"] == latest
    say("DB-only site skipped on quit; database administration hold released")

    disconnected = shared.with_name("shared-disconnected")
    shared.rename(disconnected)
    try:
        restored = json.loads(red("restore", "--generation", latest, timeout=1100).stdout)
        assert restored["generation"]["id"] == latest
        say("offline restore from retained local generation", latest)
    finally:
        disconnected.rename(shared)

    red("agent-register", timeout=95)
    red("start", timeout=155)
    agent = status()
    assert agent["agentLoaded"] and agent["agentInstalled"]
    assert_http(agent, "before LaunchAgent quit")
    activate_gui()
    ui("close")
    successful_quit()
    after = status()
    assert after["agentLoaded"] and after["supervisorPID"] == agent["supervisorPID"]
    assert all(after["services"][service] == agent["services"][service] for service in ("mariadb", "apache"))
    assert_http(after, "after LaunchAgent quit")
    assert not list(work.glob(".work-*")) and not list(published.glob("*.upload*"))
finally:
    cleanup()
