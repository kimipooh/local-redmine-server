"""Offline, local-only full backup round trips. Keep the two synthetic environments for reinspection."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import select
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import uuid
import zipfile

spec = importlib.util.spec_from_file_location("db_fixture", Path(__file__).with_name("verify-db-admin.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
cli, run = [Path(value).resolve(strict=True) for value in sys.argv[1:3]]
base = run.parent
assert base in {(Path.home() / "lws-test" / name).resolve() for name in ("dbadmin-0101", "dbadmin-2101")}
subset = sys.argv[3] if len(sys.argv) > 3 else "all"
assert subset in ("all", "stage-one", "lineage", "interrupt-static", "interrupt-db", "redmine-standard", "redmine-interrupt", "redmine-keyed", "multisite", "wordpress-single")
assert run.is_relative_to(base) and cli.is_relative_to(run)
root = Path(tempfile.mkdtemp(prefix="bk-", dir=base))
secret_values = []
observed = []


def digest(path):
    with path.open("rb") as source:
        hasher = hashlib.sha256()
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            hasher.update(chunk)
        return hasher.hexdigest()


def inventory(path):
    if not path.exists():
        return {}
    files = [path] if path.is_file() else sorted(p for p in path.rglob("*") if p.is_file())
    return {str(p.relative_to(path.parent)): (p.stat().st_size, p.stat().st_mtime_ns, digest(p)) for p in files}


def clean(data):
    assert not any(value.encode() in data for value in secret_values if value), "Credential in output"


class Environment:
    def __init__(self, suffix, ports):
        self.home = root / suffix
        self.shared = root / (suffix + "s")
        self.port = ports[0]
        self.env = dict(os.environ, LOCALREDMINE_HOME=str(self.home), LOCALREDMINE_PREFERENCES_FILE=str(root / (suffix + ".json")),
                        HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1")
        self.call("init", "--shared-root", self.shared)
        self.call("ports", "--site", ports[0], "--health", ports[1])

    def call(self, *args, fail=False):
        result = subprocess.run([cli, "--home", self.home, *map(str, args)], env=self.env, capture_output=True, timeout=600)
        clean(result.stdout + result.stderr)
        observed.append(result.stdout + result.stderr)
        if bool(result.returncode) != fail:
            raise RuntimeError(f"{args[0:2]} exit {result.returncode}: {result.stderr.decode()[:500]}")
        return result.stderr if fail else result.stdout

    def backup(self, *args):
        return json.loads(self.call("site-backup", *args, "--json"))

    def folder(self, name):
        return self.shared / "htdocs" / name

    def sql(self, site, text):
        accounts = json.loads((self.home / "config/accounts.json").read_bytes())
        password = accounts["sites"][site]
        secret_values.extend([accounts["admin"], accounts["monitor"], password])
        config = root / ("conn-" + uuid.uuid4().hex)
        try:
            with config.open("x") as f:
                f.write("[client]\npassword=" + password + "\n")
            result = subprocess.run([fixture.BREW / "opt/mariadb@11.8/bin/mariadb", "--defaults-file=" + str(config),
                "--protocol=socket", "--socket=" + str(self.home / "run/mariadb.sock"), "--user=lw_" + site,
                "--database=lw_" + site, "--batch", "--skip-column-names"], input=text.encode(), capture_output=True)
            assert result.returncode == 0, "Fixture SQL failed"
            return result.stdout.decode().strip()
        finally:
            config.unlink(missing_ok=True)


def manifest(path):
    with path.open("rb") as f:
        assert f.read(6) == b"LWSB1\n"
        size = int.from_bytes(f.read(8), "big")
        data = f.read(size)
        assert f.read(32) == hashlib.sha256(data).digest()
        clean(data)
        return json.loads(data)


def setup_wp(env, cache):
    site = env.folder("blog")
    dest = env.home.parent / ("core-" + env.home.name)
    dest.mkdir()
    if cache.suffix == ".zip":
        with zipfile.ZipFile(cache) as archive:
            assert all(not p.startswith("/") and ".." not in Path(p).parts for p in archive.namelist())
            archive.extractall(dest)
    else:
        with tarfile.open(cache) as archive:
            assert all((m.isfile() or m.isdir()) and not m.name.startswith("/") and ".." not in Path(m.name).parts for m in archive)
            archive.extractall(dest)
    src = next(dest.rglob("wp-settings.php")).parent
    shutil.copytree(src, site)
    # Exercise the app-generated managed connection stanza verbatim.
    source = (Path(__file__).resolve().parents[1] / "Sources/LocalWebCore/WordPressConfiguration.swift").read_text()
    import textwrap
    block = textwrap.dedent(source.split('"""', 2)[1]).strip()
    salt = secrets.token_hex(32)
    secret_values.append(salt)
    (site / "wp-config.php").write_text("<?php\n" + block + "\n" +
        "define('AUTH_KEY','" + salt + "');\ndefine('WP_HTTP_BLOCK_EXTERNAL',true);\ndefine('DISABLE_WP_CRON',true);\n"
        "$table_prefix='wp_';\nif (!defined('ABSPATH')) { define('ABSPATH',__DIR__.'/'); }\nrequire_once ABSPATH.'wp-settings.php';\n")
    env.call("site", "add", "--kind", "wordpress", "--id", "blog", "--path", "blog", "--db", "--php", php)
    env.call("start", "blog")
    admin = secrets.token_hex(24)
    secret_values.append(admin)
    args = [fixture.BREW / ("opt/php@" + php) / "bin/php", fixture.BREW / "bin/wp", "--skip-packages", "--path=" + str(site),
            "core", "install", "--url=http://localhost:" + str(env.port) + "/blog", "--title=BackupFixture",
            "--admin_user=fixture", "--admin_email=fixture@example.invalid", "--skip-email", "--prompt=admin_password"]
    result = subprocess.run(args, timeout=180, env=dict(env.env, HOME=str(env.home), WP_CLI_DISABLE_AUTO_CHECK_UPDATE="1",
        LOCALREDMINE_SITE_CONFIG=str(env.home / "config/db-blog.php")), input=(admin + "\n").encode(),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    assert result.returncode == 0, "Offline WordPress install failed"


def one(name, ext, has_db=False):
    page = "marker." + ext
    for env in (a,):
        if name != "blog":
            site = env.folder(name)
            site.mkdir()
            env.call("site", "add", "--kind", "php" if ext == "php" else "static", "--id", name, "--path", name,
                     *(["--php", php] if ext == "php" else []), *(["--db"] if has_db else []))
        body = env.folder(name) / page
        body.write_text("<?php echo 'backup-A';" if ext == "php" else "backup-A")
        body.chmod(0o711)
    a.call("start", name)
    if has_db:
        a.sql(name, "CREATE TABLE bk_rows (n INT PRIMARY KEY); INSERT INTO bk_rows VALUES(41); "
                    "CREATE VIEW bk_view AS SELECT n FROM bk_rows; CREATE TRIGGER bk_trigger BEFORE INSERT ON bk_rows "
                    "FOR EACH ROW SET NEW.n=NEW.n+1;")
    before = inventory(a.shared / "sites.json"), inventory(a.shared / "db-dumps"), inventory(a.folder("peer"))
    failures = []
    requests = []
    busy = []
    end = threading.Event()
    def poll():
        while not end.is_set():
            try:
                r = fixture.request(a.port, "/peer/index.html")
                requests.append(r[0])
                if r[:2] != (200, "peer"): failures.append(r[0])
            except OSError: failures.append("transport")
            end.wait(0.08)
    def observe():
        while not end.wait(0.12):
            reply = json.loads(a.call("db-admin", "db-status", "--observe", "--json"))
            busy.append(reply.get("state") == "busy")
    watcher = threading.Thread(target=poll)
    observer = threading.Thread(target=observe)
    watcher.start()
    observer.start()
    try:
        started = time.monotonic()
        generation = a.backup("create", "--site", name)["generations"][0]["generation"]
        elapsed = time.monotonic() - started
    finally:
        end.set()
        watcher.join()
        observer.join()
    assert requests and not failures, "Peer HTTP failure"
    assert any(busy), "Observer missed capture lock"
    a.backup("verify", "--generation", generation)
    exported = root / (name + ".lws")
    a.backup("export", "--generation", generation, "--output", exported)
    m = manifest(exported)
    storage = a.home / "backups/full" / generation
    stored_bytes = sum(p.stat().st_size for p in storage.iterdir() if p.is_file())
    print(f"{name}: {stored_bytes} vault bytes, {exported.stat().st_size} export bytes, {elapsed:.3f}s create, {len(requests)} peer HTTP, 0 failed", flush=True)
    assert fixture.request(a.port, "/" + name + "/" + page)[:2] == (200, "backup-A")
    assert m["hasDatabase"] == has_db and m["creationId"]
    source_inventory = inventory(a.folder(name))
    if name == "plain":
        clone = a.backup("import", "--from", exported, "--site", "clone", "--path", "clone", "--confirm")
        assert not clone["dryRun"] and inventory(a.folder(name)) == source_inventory
        assert digest(a.folder("clone") / page) == digest(body)
        before = inventory(a.shared / "sites.json"), before[1], before[2]
    collision = a.backup("import", "--from", exported)
    assert collision["dryRun"] and collision["conflicts"] and inventory(a.folder(name)) == source_inventory
    plan = b.backup("import", "--from", exported)
    assert plan["dryRun"] and plan["registry"] == str(b.shared / "sites.json") and not b.folder(name).exists()
    old_rows = json.loads((b.shared / "sites.json").read_bytes())
    b.backup("import", "--from", exported, "--confirm")
    rows = json.loads((b.shared / "sites.json").read_bytes())
    assert rows[:-1] == old_rows and rows[-1]["creationId"] != m["creationId"]
    assert digest(b.folder(name) / page) == digest(body) and (b.folder(name) / page).stat().st_mode & 0o111 == 0o111
    b.call("start", name)
    assert fixture.request(b.port, "/" + name + "/" + page)[:2] == (200, "backup-A")
    if has_db:
        assert b.sql(name, "SELECT n FROM bk_view") == "41"
        assert b.sql(name, "INSERT INTO bk_rows VALUES(51); SELECT COUNT(*) FROM bk_rows WHERE n=52") == "1"
        if name == "blog":
            assert "BackupFixture" in fixture.request(b.port, "/blog/")[1]
            assert b.sql(name, "SELECT option_value FROM wp_options WHERE option_name='home'") == f"http://localhost:{b.port}/blog"
    b.call("stop")
    body.write_text("B")
    if has_db:
        a.sql(name, "INSERT INTO bk_rows VALUES(61)")
        a.call("save", name)
        head = json.loads((a.home / ("state/" + name + ".json")).read_bytes())["generation"]
        a.call("start", name)
        before = before[0], inventory(a.shared / "db-dumps"), before[2]
    a.call("site-backup", "restore", "--site", name, "--generation", generation, fail=True)
    a.backup("restore", "--site", name, "--generation", generation, "--confirm-shared-files")
    assert body.read_bytes() == (b.folder(name) / page).read_bytes()
    assert any(row["purpose"] == "pre-restore" for row in a.backup("list", "--site", name)["generations"])
    assert before == (inventory(a.shared / "sites.json"), inventory(a.shared / "db-dumps"), inventory(a.folder("peer")))
    assert a.sql("control", "SELECT n FROM sentinel") == "314159"
    if has_db:
        assert a.sql(name, "SELECT n FROM bk_view") == "41"
        assert json.loads((a.home / ("state/" + name + ".json")).read_bytes())["unsaved"]
        a.call("save", name)
        new = json.loads((a.home / ("state/" + name + ".json")).read_bytes())["generation"]
        assert new != head
        generation_file = a.shared / "db-dumps" / name / (new + ".json")
        assert json.loads(generation_file.read_bytes())["parent"] == head
    a.call("stop")
    a.backup("create", "--site", name)
    assert all(not (a.home / "run" / (service + ".pid")).exists() for service in ("mariadb", "apache", "php-fpm-" + php))
    a.call("start", "peer")
    return generation


def single_file():
    path = a.folder("one.php")
    path.write_text("<?php echo 71;")
    path.chmod(0o700)
    a.call("site", "add", "--kind", "php", "--id", "one", "--path", "one.php", "--php", php)
    a.call("start", "one")
    selected = a.backup("create", "--site", "one")["generations"][0]["generation"]
    exported = root / "one.lws"
    a.backup("export", "--generation", selected, "--output", exported)
    assert [m["path"] for m in manifest(exported)["members"]] == ["site"]
    b.backup("import", "--from", exported, "--confirm")
    b.call("start", "one")
    assert fixture.request(b.port, "/one.php")[:2] == (200, "71")
    b.call("stop")
    sibling = inventory(a.folder("peer"))
    path.write_text("B")
    a.backup("restore", "--site", "one", "--generation", selected, "--confirm-shared-files")
    assert path.stat().st_mode & 0o111 == 0o100 and fixture.request(a.port, "/one.php")[:2] == (200, "71")
    assert sibling == inventory(a.folder("peer"))
    a.call("stop")
    a.call("start", "peer")
    print("PASS single PHP file, sibling inventory and executable bit", flush=True)


def interrupted(name, generation, database=False):
    # The separate probe pauses after the journal write, while its actual locks
    # are held. Kill it externally, then recover in an independent CLI process.
    probe = run / "bin/backup-interrupt"
    page = a.folder(name) / ("marker.php" if database else "marker.html")
    original = page.read_bytes()
    for phase in ("quiescing", "evacuating", "prepared", "switching-files", "switching-database", "checked"):
        for recovery in ("resume", "rollback"):
            a.call("start", name)
            page.write_bytes(b"interrupted-current")
            if database:
                a.sql(name, "DELETE FROM bk_rows; INSERT INTO bk_rows VALUES (80)")
            a.call("stop")
            with subprocess.Popen([probe, a.home, name, generation, phase], stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=a.env) as child:
                try:
                    assert select.select([child.stdout], [], [], 300)[0], "Checkpoint timed out"
                    if child.stdout.readline().strip() != phase.encode():
                        clean(child.stderr.read())
                        raise RuntimeError("Checkpoint not reached: " + phase)
                    observation = json.loads(a.call("db-admin", "db-status", "--observe", "--json"))
                    assert observation.get("state") == "busy", "Observer missed restore lock"
                finally:
                    child.kill()
                    child.wait()
            a.call("start", name, fail=True)
            a.call("save", name, fail=True)
            a.call("site-backup", "create", "--site", name, fail=True)
            a.backup("restore", "--site", name, "--" + recovery, "--confirm-shared-files")
            assert page.read_bytes() == (original if recovery == "resume" else b"interrupted-current")
            assert not (a.home / "run/dbsave.pid").exists(), "Temporary DB left running"
            if database:
                a.call("start", name)
                assert a.sql(name, "SELECT n FROM bk_view") == ("41" if recovery == "resume" else "81")
                a.call("stop")
            print(f"PASS interruption {name} {phase} {recovery}", flush=True)
    a.backup("restore", "--site", name, "--generation", generation, "--confirm-shared-files")
    a.call("start", "peer")


def held_and_cross_parent():
    a.call("stop")
    with subprocess.Popen([run / "bin/service-parent", a.home, cli, "records"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=a.env, text=True) as parent:
        def send(action):
            parent.stdin.write(action + "\n")
            parent.stdin.flush()
            assert select.select([parent.stdout], [], [], 120)[0] and parent.stdout.readline().strip() == "OK"
        try:
            send("db-start")
            files = list((a.home / "run").rglob("*hold*.json")) + list((a.home / "state").glob("*hold*.json"))
            assert files, "Missing DB hold"
            held = [inventory(p) for p in files]
            a.backup("create", "--site", "records")
            assert held == [inventory(p) for p in files]
            a.call("db-admin", "db-stop")
            send("site-start")
            a.backup("create", "--site", "records")
            a.call("stop")
            a.call("start", "records")
            send("site-stop")
            print("PASS DB hold and separate long-lived parent", flush=True)
        finally:
            parent.stdin.close()
            parent.wait(timeout=120)


os.umask(0o077)
ports = fixture.ports("127.0.0.1", 4)
php = next(s for s in ["8.5", "8.3", "8.6"] if (fixture.BREW / ("opt/php@" + s) / "bin/php").exists())
a = Environment("a", ports[:2])
b = Environment("b", ports[2:])
try:
    peer = a.folder("peer")
    peer.mkdir()
    (peer / "index.html").write_text("peer")
    a.call("site", "add", "--kind", "static", "--id", "peer", "--path", "peer")
    a.call("start", "peer")
    a.folder("control").mkdir()
    a.call("site", "add", "--kind", "php", "--id", "control", "--path", "control", "--php", php, "--db")
    a.call("start", "control")
    a.sql("control", "CREATE TABLE sentinel(n INT); INSERT INTO sentinel VALUES (314159)")
    a.call("stop")
    a.call("start", "peer")
    if subset in ("all", "redmine-keyed"):
        from full_redmine_keyed import verify_keyed
        verify_keyed(cli, run, root, fixture, code=True)
        verify_keyed(cli, run, root, fixture, code=False)
    if subset in ("all", "redmine-standard", "redmine-interrupt"):
        from full_redmine_fixture import verify_standard
        verify_standard(a, b, root, run, cli, fixture, secret_values, manifest, inventory,
                        interruptions=subset in ("all", "redmine-interrupt"))
    if subset in ("all", "stage-one", "interrupt-static"):
        plain = one("plain", "html")
    if subset in ("all", "stage-one", "lineage"):
        single_file()
    if subset in ("all", "stage-one"):
        one("script", "php")
    if subset in ("all", "stage-one", "lineage", "interrupt-db"):
        records = one("records", "php", True)
    if subset in ("all", "stage-one", "wordpress-single"):
        caches = sorted((Path.home() / ".wp-cli/cache/core").glob("wordpress-*"), reverse=True)
        if caches:
            setup_wp(a, caches[0])
            one("blog", "php", True)
        else:
            print("WordPress 未実行（オフラインキャッシュなし）")
    if subset in ("all", "stage-one"):
        held_and_cross_parent()
    if subset in ("all", "stage-one", "interrupt-static"):
        interrupted("plain", plain)
    if subset in ("all", "stage-one", "interrupt-db"):
        interrupted("records", records, database=True)
    if subset in ("all", "multisite"):
        from full_multisite_fixture import verify_network
        caches = sorted((Path.home() / ".wp-cli/cache/core").glob("wordpress-*"), reverse=True)
        assert caches, "Offline core cache required for multisite verification"
        (root / "network").mkdir()
        net_ports = fixture.ports("127.0.0.1", 4, (a.port, b.port))
        verify_network(Environment("network/a", net_ports[:2]), Environment("network/b", net_ports[2:]),
                       run, root, fixture, php, setup_wp, caches[0], manifest)
    for env in (a, b):
        for path in (env.home / "logs").rglob("*"):
            if path.is_file(): clean(path.read_bytes())
    for data in observed: clean(data)
    print("PASS full backup round trips and secret checks", flush=True)
finally:
    for env in (a, b):
        env.call("stop")
        if (env.home / "state/.db-admin-hold.json").is_file():
            env.call("db-admin", "db-stop")
    print("Retained fixture", root, flush=True)
