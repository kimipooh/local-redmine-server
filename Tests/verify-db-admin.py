"""Run the shared DB administration acceptance checks with offline fixtures on macOS."""

import errno
import fcntl
import argparse
from datetime import datetime
from contextlib import closing
from html.parser import HTMLParser
import gzip
import hashlib
import http.client
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import secrets
import select
import shutil
import socket
import stat
import statistics
import threading
import subprocess
import tempfile
import time
import sys
from urllib.parse import urlencode, urlsplit

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "Tests/ScopeVerification"))
from cli_diagnostics import assert_clean, report_cli_failure

BREW = Path("/opt/homebrew")
EXCLUDED = {80, 443, 3306, 8080, 8888, 8889, 9000, 11111, 18079, 18080, 18378, 18379,
            54305, 62423, 63698, 61349, 63153, 63233, 53459}


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def ports(address, count, excluded=()):
    held = []
    try:
        while len(held) < count:
            with closing(socket.socket()) as listener:
                port = 49152 + secrets.randbelow(16384)
                if port in EXCLUDED.union(excluded):
                    continue
                try:
                    listener.bind((address, port))
                except OSError as error:
                    if error.errno == errno.EADDRINUSE:
                        continue
                    raise
                listener.listen()
                if listener.getsockname()[1] not in EXCLUDED.union(excluded):
                    held.append(listener.dup())
        return [listener.getsockname()[1] for listener in held]
    finally:
        for listener in held:
            listener.close()


class Form(HTMLParser):
    def __init__(self, html):
        super().__init__()
        self.inputs = {}
        self.feed(html)

    def handle_starttag(self, tag, attrs):
        if tag != "input":
            return
        attrs = dict(attrs)
        if attrs.get("type") == "hidden" and attrs.get("name"):
            self.inputs[attrs["name"]] = attrs.get("value", "")


def request(port, path, *, address="127.0.0.1", params=None, cookies=None, host=None):
    headers = {}
    if host:
        headers["Host"] = host
    if cookies:
        headers["Cookie"] = "; ".join(f"{key}={value}" for key, value in cookies.items())
    if params is not None:
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    with closing(http.client.HTTPConnection(address, port, timeout=6)) as connection:
        connection.request("POST" if params is not None else "GET", path,
                           urlencode(params) if params is not None else None, headers)
        response = connection.getresponse()
        if cookies is not None:
            for key, value in response.getheaders():
                if key.lower() == "set-cookie":
                    name, _, data = value.split(";", 1)[0].partition("=")
                    cookies[name] = data
        return response.status, response.read().decode("utf-8", "replace"), response.getheader("Location")


def follow(port, response, cookies):
    for _ in range(4):
        code, _, destination = response
        if code not in (301, 302, 303) or not destination:
            return response
        location = urlsplit(destination)
        check(location.hostname in (None, "127.0.0.1", "localhost") and location.port in (None, port),
              "Unexpected redirect host or port")
        response = request(port, (location.path or "/") + ("?" + location.query if location.query else ""),
                           cookies=cookies)
    raise RuntimeError("Excess redirects")


def make_prefix(root):
    prefix = root / "brew"
    opt = prefix / "opt"
    opt.mkdir(parents=True)
    for formula in ("ruby", "mariadb@11.8", "httpd", "openssl@3"):
        (opt / formula).symlink_to((BREW / "opt" / formula).resolve(strict=True), target_is_directory=True)
    (prefix / "etc").mkdir()
    (prefix / "etc/httpd").symlink_to((BREW / "etc/httpd").resolve(strict=True), target_is_directory=True)
    return prefix


def write_prefix(local, prefix):
    local_config = local / "config/local.json"
    settings = json.loads(local_config.read_text())
    settings["brewPrefix"] = prefix.as_uri()
    local_config.write_text(json.dumps(settings))


class Scenario:
    def __init__(self, options, root):
        self.options = options
        self.root = root
        self.local = root / "local"
        self.shared = root / "shared"
        self.shared.mkdir()
        self.cli = options.cli.resolve(strict=True)
        self.env = dict(os.environ, LOCALREDMINE_PREFERENCES_FILE=str(root / "preferences.json"),
                        LOCALREDMINE_LANGUAGE="en", HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1",
                        PYTHONDONTWRITEBYTECODE="1")
        self.subcommands = []
        self.install = ["--archive", options.archive.resolve(strict=True), "--gem-cache", options.gem_cache.resolve(strict=True)]
        self.runtime = self.local / "run/db-admin"
        self.admin_port = None
        self.site = "issues"
        self.wordpress = "wp"
        self.passwords = {}
        self.test_secrets = []
        self.canary = secrets.token_hex(16)
        self.cli_pids = []
        self.started_at = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    def new_password(self):
        value = self.canary + secrets.token_urlsafe(24)
        self.test_secrets.append(value)
        return value

    def assert_clean(self, data):
        assert_clean(data, self.test_secrets)

    def target(self, site):
        return "redmine:" + site if site == self.site else "stack"

    def set_password(self, site, *, fail=False):
        password = self.new_password()
        result = self.lws("db-admin", "set-password", "--target", self.target(site),
                          "--password-stdin", stdin=password + "\n", fail=fail)
        if not fail:
            self.passwords[site] = password
        return result

    def lws(self, *words, fail=False, timeout=100, stdin=None):
        expected = fail if isinstance(fail, tuple) else ()
        if fail is True and words[0] == "db-admin":
            target = words[words.index("--target") + 1] if "--target" in words else "stack"
            state = json.loads(self.lws("db-admin", "db-status", "--target", target, "--json"))
            action = words[1]
            if action in ("db-start", "db-stop"):
                expected = (state.get("startBlock" if action == "db-start" else "stopBlock"),)
            elif action == "set-password":
                expected = (state.get("connectionBlock"),)
            elif action == "open":
                status = self.admin_status(self.site if target != "stack" else self.wordpress)
                expected = (state.get("reason") or status.get("phpMyAdminBlock"),)
        if fail:
            expected = tuple(reason for reason in expected if reason)
            check(expected, f"Missing expected refusal reason for {words[:2]}")
        with subprocess.Popen([self.cli, "--home", self.local, *map(str, words)], env=self.env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
            self.cli_pids.append(child.pid)
            try:
                stdout, stderr = child.communicate(stdin, timeout=timeout)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate()
                raise
            self.assert_clean((stdout + stderr).encode())
            if child.returncode != (1 if fail else 0) or (fail and not any(reason in stderr for reason in expected)):
                report_cli_failure(self.cli, self.local, self.site, self.env, stderr, self.assert_clean)
                if fail:
                    self.assert_clean(repr(expected).encode())
                    print(f"Expected refusal: {expected}", file=sys.stderr, flush=True)
                raise RuntimeError(f"localredmine {words[:2]} unexpected result (exit {child.returncode})")
            if fail:
                check(stderr.strip().startswith("localredmine: "), f"Missing CLI diagnostic for {words[:2]}")
            return stderr.strip() if fail else stdout.strip()

    def redmine(self, action, *words, **options):
        return self.lws("redmine", action, "--site", self.site, *words, **options)

    def redmine_status(self):
        return json.loads(self.redmine("status", "--json"))

    def admin_status(self, site):
        return json.loads(self.lws("db-admin", "status", "--target", self.target(site), "--json"))

    def observe_while_locked(self):
        with (self.local / ".lock").open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            started = time.monotonic()
            result = json.loads(self.lws("db-admin", "db-status", "--observe", "--json", timeout=2))
            check(result.get("state") == "busy" and time.monotonic() - started < 1, "Observer waited for lock")
        print("PASS busy observation returned within one second", flush=True)

    def observation_inventory(self):
        entries = {}
        for root in (self.local, self.shared):
            for path in (root, *root.rglob("*")):
                info = path.lstat()
                relative = path.relative_to(self.root)
                entries[relative] = (stat.S_IFMT(info.st_mode), info.st_size, info.st_mtime_ns)
        return entries

    def observation_services(self):
        # Match fixture arguments and include children which overwrite their process title.
        lines = subprocess.check_output(["/bin/ps", "-axo", "pid=,ppid=,comm=,args="], text=True).splitlines()
        # Use pid/ppid and argv for membership, then sample executable names separately.
        # Supervisor health checks spawn short-lived SQL/lsof clients during normal idle time.
        rows = [line.split(maxsplit=2) for line in lines if len(line.split(maxsplit=2)) == 3]
        owned = {pid for pid, _, args in rows
                 if str(self.local) + "/" in args or str(self.local) + " " in args}
        while True:
            children = {pid for pid, parent, _ in rows if parent in owned}
            if children <= owned:
                break
            owned.update(children)
        commands = subprocess.check_output(["/bin/ps", "-axo", "pid=,comm="], text=True).splitlines()
        services = set()
        for line in commands:
            pid, name = line.strip().split(maxsplit=1)
            if pid in owned and Path(name).name in ("mariadbd", "mysqld", "httpd", "php-fpm", "ruby", "puma", "localredmine"):
                services.add((pid, Path(name).name))
        prefix = "org.localredmineserver.redmine." + hashlib.sha256(str(self.local).encode()).hexdigest()[:24] + "."
        jobs = subprocess.check_output(["/bin/launchctl", "list"], text=True).splitlines()
        return services, {line.split()[-1] for line in jobs if line.split() and line.split()[-1].startswith(prefix)}

    def observe_repeatedly(self, site, state, *, scope=None, reason=None, web=False):
        target = self.target(site)
        data = self.local if target == "stack" else self.local / "redmine" / site
        sock = (self.local / "run/mariadb.sock" if target == "stack"
                else Path(self.redmine_status()["databaseSocket"]))
        def grants():
            if state == "running":
                rows = [self.sql(sock, "mysql", f"SELECT * FROM {table} ORDER BY Host, User" +
                                 (", Db" if table == "db" else "") + ";") for table in ("user", "db")]
                return hashlib.sha256(json.dumps(rows).encode()).digest()
            # Offline comparison avoids starting MariaDB merely to query it.
            return {p.name: hashlib.sha256(p.read_bytes()).digest() for p in (data / "mariadb/mysql").iterdir()
                    if p.is_file() and p.name.split(".")[0] in ("global_priv", "db", "user")}
        before_grants = grants()
        check(bool(before_grants), "No privilege tables to compare")
        services = self.observation_services()
        before = self.observation_inventory()
        logs = {path: hashlib.sha256((self.root / path).read_bytes()).digest() for path, meta in before.items()
                if meta[0] == stat.S_IFREG and path.suffix == ".log"}
        for _ in range(20):
            result = json.loads(self.lws("db-admin", "db-status", "--observe", "--target", target, "--json"))
            permission = result["permissions"]
            check(permission["state"] == state and permission.get("scope") == scope, "Unexpected observed state")
            check(result["instanceRunning"] == web, "Unexpected observed phpMyAdmin state")
            for allowed, block in (("canStart", "startBlock"), ("canStop", "stopBlock")):
                check(permission[allowed] == (permission.get(block) is None), "Inconsistent database action reason")
            check(bool(result.get("closePHPMyAdminBlock")) != web, "Inconsistent phpMyAdmin close reason")
            if web:
                check("phpMyAdmin" in permission["users"] and site in permission["users"] and
                      not result.get("phpMyAdminBlock"), "Missing active site or phpMyAdmin permission")
            if state == "running" and not web and scope != "full":
                check(bool({"DB 管理の保持", "DB administration hold"}.intersection(permission["users"])),
                      "Missing administration hold")
            if reason:
                check(permission.get("reason") in reason, "Missing observation refusal reason")
        after = self.observation_inventory()
        check(before.keys() == after.keys(), "Observation added or removed fixture entries")
        for path, meta in before.items():
            if after[path] == meta:
                continue
            if path in logs and after[path][0] == meta[0] and after[path][1] > meta[1]:
                with (self.root / path).open("rb") as log:
                    if hashlib.sha256(log.read(meta[1])).digest() == logs[path]:
                        continue
            raise RuntimeError(f"Observation changed {path}")
        check(before_grants == grants(), "Observation changed database privileges")
        after_services = self.observation_services()
        check(services == after_services, f"Service process delta={services[0] ^ after_services[0]}; "
              f"launchd label delta={services[1] ^ after_services[1]}")
        print(f"PASS 20 unchanged observations {target} {state} scope={scope} web={web} "
              f"entries={len(before)} servicePIDs={len(services[0])} jobs={len(services[1])}", flush=True)

    def sql(self, path, schema, statement):
        check(path.is_socket() and (path.is_relative_to(self.local) or path == Path(self.redmine_status()["databaseSocket"])),
              "SQL socket is outside the synthetic instance")
        result = subprocess.run([BREW / "opt/mariadb@11.8/bin/mariadb", "--no-defaults", "--protocol=socket",
                                 f"--socket={path}", f"--user={pwd.getpwuid(os.getuid()).pw_name}",
                                 "--batch", "--skip-column-names", schema],
                                input=statement, capture_output=True, text=True, timeout=10, env=self.env)
        check(result.returncode == 0, "Fixture SQL failed")
        return result.stdout.strip()

    def change_redmine_password(self, port):
        cookies = {}
        code, html, _ = request(port, "/login", cookies=cookies)
        check(code == 200, "Redmine login did not respond")
        form = Form(html).inputs
        # Upstream Redmine web administrator, before enabling its separate LAN service.
        form.update(username="admin", password="admin")
        response = request(port, "/login", params=form, cookies=cookies)
        request(port, "/my/account", cookies=cookies)
        code, html, _ = request(port, "/my/password", cookies=cookies)
        check(code == 200, f"Could not access synthetic admin password form, login HTTP {response[0]}")
        password = secrets.token_urlsafe(28)
        form = Form(html).inputs
        form.update(password="admin", new_password=password, new_password_confirmation=password)
        code, _, _ = request(port, "/my/password", params=form, cookies=cookies)
        check(code == 302, "Synthetic administrator password change failed")

    def redmine_without_php(self, prefix, puma, web, legacy):
        self.lws("site", "create", "--id", self.site, "--kind", "redmine")
        self.subcommands.append(self.site)
        write_prefix(self.local, prefix)
        self.redmine("install", "--puma-port", puma, "--web-port", web, "--db-admin-port", legacy,
                     *self.install, timeout=3700)
        workspace = self.local / "redmine" / self.site
        old = workspace / "phpmyadmin"
        check(not old.exists(), "Redmine copied phpMyAdmin during creation")
        check(not self.admin_status(self.site)["phpMyAdminInstalled"], "Missing phpMyAdmin was not detected")
        self.redmine("stop")
        self.lws("db-admin", "open", "--target", self.target(self.site),
                 fail=("phpMyAdmin is not installed.", "phpMyAdmin が未導入です。"))
        error = self.set_password(self.site, fail=True)
        check(any(text in error for text in ("not running", "稼働していません")), "Stopped Redmine error not distinguished")
        check(not self.redmine_status()["databaseConnected"], "DB administration started stopped Redmine")
        self.redmine("start")
        self.redmine("restart")
        current = self.redmine_status()
        check(current["responding"] and current["databaseConnected"]
              and set(current["services"]) == {"apache", "puma", "mariadb"}, "Redmine services did not respond")
        self.redmine("stop")
        old.mkdir()
        (old / "index.php").write_text("legacy test fixture\n")
        self.redmine("start")
        check(self.redmine_status()["responding"], "Could not start Redmine with the legacy directory")
        config = (workspace / "config/httpd.conf").read_text()
        check(f":{legacy}" not in config and "proxy_fcgi" not in config, "Redmine still configures DB administration")
        self.set_password(self.site)
        check(self.admin_status(self.site)["connection"]["configured"], "Redmine account was not configured before save")
        saved = json.loads(self.redmine("save", timeout=600))
        check(saved["published"], "Synthetic Redmine save did not publish")
        self.redmine("stop")
        self.redmine("restore", "--generation", saved["generation"]["id"], *self.install, timeout=3700)
        check((old / "index.php").read_text() == "legacy test fixture\n", "Restore changed the legacy directory")
        self.redmine("start")
        check(self.redmine_status()["responding"], "Restored Redmine did not start")
        check(not self.admin_status(self.site)["connection"]["configured"], "Freshly restored Redmine retained the account")
        self.lws("db-admin", "open", "--target", self.target(self.site), fail=True)
        print("PASS Redmine restore requires a new administration password", flush=True)
        print("PASS Redmine install/start/restart/stop/save/restore without phpMyAdmin and PHP-FPM, legacy workspace kept", flush=True)
        return web

    def login(self, port, username, password, schema, table):
        cookies = {}
        status, html, _ = request(port, "/", cookies=cookies)
        form = Form(html).inputs
        check(status == 200 and "pma_username" in html and "token" in form, "phpMyAdmin login unavailable")
        form.update(pma_username=username, pma_password=password)
        status, html, _ = follow(port, request(port, "/index.php?route=/", params=form, cookies=cookies), cookies)
        check(status == 200 and "pma_username" not in html, "phpMyAdmin login failed")
        page = request(port, "/index.php?" + urlencode({"route": "/database/structure", "db": schema}),
                       cookies=cookies)
        status, html, _ = follow(port, page, cookies)
        check(status == 200 and table in html, "phpMyAdmin did not show the target table")
        return cookies, html

    def reject_login(self, port, username, password):
        cookies = {}
        status, page, _ = request(port, "/", cookies=cookies)
        form = Form(page).inputs
        check(status == 200 and "token" in form, "Login form missing")
        form.update(pma_username=username, pma_password=password)
        _, page, _ = follow(port, request(port, "/index.php?route=/", params=form, cookies=cookies), cookies)
        check("pma_username" in page, "Unexpected successful login")

    def scan_files(self):
        overlap = max(map(len, self.test_secrets))
        for directory in (self.local, self.shared):
            for path in directory.rglob("*"):
                if path.is_symlink() or not path.is_file():
                    continue
                with path.open("rb") as handle:
                    tail = b""
                    while block := handle.read(1024 * 1024):
                        self.assert_clean(tail + block)
                        tail = block[-overlap:]

    def schema_access(self, site, allowed, forbidden, info=None):
        if info is None:
            info = self.admin_status(site)["connection"]
        # The verification client receives credentials on stdin. Its queries return only booleans.
        php = BREW / "opt/php@8.3/bin/php"
        code = """
        mysqli_report(MYSQLI_REPORT_OFF);
        [$socket,$user,$pass,$allowed,$denied] = json_decode(stream_get_contents(STDIN), true);
        $db = mysqli_connect("localhost",$user,$pass,null,0,$socket);
        if (!$db) exit(1);
        $visible = array_column(mysqli_fetch_all(mysqli_query($db,"SHOW DATABASES")),0);
        foreach ($allowed as $schema) if (!in_array($schema,$visible,true) || !mysqli_select_db($db,$schema)) exit(2);
        foreach ($denied as $schema) if (in_array($schema,$visible,true) || mysqli_select_db($db,$schema)) exit(3);
        """
        socket_path = Path(urlsplit(info["socket"]).path)
        data = json.dumps([str(socket_path), info["username"], self.passwords[site], allowed, forbidden])
        result = subprocess.run([php, "-n", "-r", code], input=data, text=True, capture_output=True, timeout=10)
        self.assert_clean((result.stderr + result.stdout).encode())
        check(result.returncode == 0, "Unexpected SQL schema access")

    def protect_snapshot(self):
        path = self.local / "run/mariadb.sock"
        accounts = json.loads((self.local / "config/accounts.json").read_text())
        protected = ["root", "lw_admin", "lw_monitor", pwd.getpwuid(os.getuid()).pw_name,
                     *["lw_" + site for site in accounts["sites"]]]
        result = [self.sql(path, "mysql", "SELECT Host,User,Priv FROM global_priv WHERE User != '_lws_db_admin' ORDER BY Host,User;")]
        result += [self.sql(path, "mysql", f"SHOW GRANTS FOR '{user}'@'localhost';") for user in protected]
        configs = [self.local / "config/accounts.json", *sorted((self.local / "config").glob("db-*.php"))]
        return self.stack_fingerprint(), [hashlib.sha256(p.read_bytes()).digest() for p in configs], result

    def exercise_failure(self):
        # Observe only the synthetic client, with a prefix entirely inside this run.
        prefix = self.root / "observe"
        opt = prefix / "opt"
        opt.mkdir(parents=True)
        for name in ("httpd", "php", "php@8.3", "php@8.5", "php@8.6", "phpmyadmin", "ruby", "openssl@3"):
            (opt / name).symlink_to(BREW / "opt" / name)
        (prefix / "etc").symlink_to(BREW / "etc")
        real = BREW / "opt/mariadb@11.8"
        maria = opt / "mariadb@11.8"
        (maria / "bin").mkdir(parents=True)
        for item in real.iterdir():
            if item.name != "bin":
                (maria / item.name).symlink_to(item)
        for item in (real / "bin").iterdir():
            if item.name != "mariadb":
                (maria / "bin" / item.name).symlink_to(item)
        control = prefix / "mode"
        seen = prefix / "observed"
        wrapper = maria / "bin/mariadb"
        wrapper.write_text(f"""#!{sys.executable}
import os, subprocess, sys
from pathlib import Path
data = sys.stdin.buffer.read()
needle = {self.canary.encode()!r}
args = subprocess.check_output(['/bin/ps', '-p', str(os.getpid()) + ',' + str(os.getppid()), '-o', 'command='])
if any(needle in part for part in [args,data,*map(os.fsencode,sys.argv),*os.environb.values()]):
    Path({str(seen)!r}).write_text('leak')
    sys.exit(2)
mode = Path({str(control)!r}).read_text()
if mode == 'unresponsive' and data.startswith(b'SELECT @@datadir'):
    sys.stderr.write('ERROR 2002 (HY000): fixture unavailable\\n')
    sys.exit(1)
if b'CREATE OR REPLACE USER' in data:
    if not Path({str(seen)!r}).exists(): Path({str(seen)!r}).write_text('observed')
    if mode == 'fail grant':
        data = data.split(b'\\n',1)[0] + b'\\nGRANT INVALID_FIXTURE_PRIVILEGE;'
sys.exit(subprocess.run([{str(real/"bin/mariadb")!r},*sys.argv[1:]],input=data).returncode)
""")
        wrapper.chmod(0o700)
        write_prefix(self.local, prefix)
        try:
            control.write_text("normal")
            baseline = self.protect_snapshot()
            control.write_text("fail grant")
            self.set_password(self.wordpress, fail=("socket and grant schema privileges", "スキーマ権限の付与"))
            check(self.protect_snapshot() == baseline, "Failed setup modified protected accounts, site files or PIDs")
            check(not self.admin_status(self.wordpress)["connection"]["configured"], "Partial account was usable")
            check("set-password" in self.lws("db-admin", "open", fail=True), "Partial setup accepted open")
            control.write_text("unresponsive")
            for site in [self.wordpress, self.site]:
                for error in [self.lws("db-admin", "open", "--target", self.target(site), fail=True),
                              self.set_password(site, fail=True)]:
                    check(any(text in error for text in ("could not be reached", "応答しない")), "Unresponsive error not distinguished")
            control.write_text("normal")
            self.set_password(self.wordpress)
            check(self.protect_snapshot() == baseline and seen.read_text() == "observed",
                  "Recovery changed protected state or leaked a credential")
            print("PASS interrupted provisioning, recovery, unresponsive instance, observed ps arguments, client environment and SQL stdin", flush=True)
        finally:
            write_prefix(self.local, BREW)

    def exercise_redmine_scope(self, web):
        target = self.target(self.site)
        workspace = self.local / "redmine" / self.site
        regular = self.stack_fingerprint()
        self.lws("db-admin", "stop")
        full = self.redmine_status()["services"]
        self.lws("db-admin", "open", "--target", target)
        self.lws("db-admin", "stop")
        check(self.redmine_status()["services"] == full, "Web administration replaced a full-scope process")
        self.observe_repeatedly(self.site, "running", scope="full")
        # A mismatched native PID must leave the original supervisor available
        # to verify and stop the remaining children on a second request.
        native = workspace / "run/puma.pid"
        original = native.read_bytes()
        before = self.redmine_status()
        check(int(original) == before["services"]["puma"], "Missing original Puma generation")
        try:
            native.write_text(str(os.getpid()))
            reason = self.redmine("stop", fail=("puma",))
            partial = self.redmine_status()
            print(f"  stop refused: {reason}; supervisor={partial.get('supervisorPID')}, "
                  f"Puma receipt={before['services']['puma']}, injected native PID={os.getpid()}, "
                  f"remaining={partial['services']}, scope={partial.get('scope')}", flush=True)
            check("puma" in reason and partial.get("scope") is None and partial.get("startupFailure")
                  and partial["supervisorPID"] == before["supervisorPID"]
                  and partial["services"] == {name: before["services"][name] for name in ("puma", "mariadb")},
                  "Failed stop lost its parent or reported the site stopped")
        finally:
            native.write_bytes(original)
        check(json.loads(self.redmine("stop", "--json"))["scope"] == "stopped", "Retry did not finish the stop")
        after = self.redmine_status()
        check(not after["services"] and not after.get("supervisorPID")
              and all(not (workspace / "run" / (name + ext)).exists()
                      for name in full for ext in (".pid", ".json")), "Retry left child records")
        print("  verified failed stop, surviving Puma and database, and completed stop on retry", flush=True)
        self.observe_repeatedly(self.site, "stopped")
        data = workspace / "mariadb"
        displaced = workspace / "displaced"
        data.rename(displaced)
        try:
            data.mkdir(mode=0o700)
            self.lws("db-admin", "db-start", "--target", target, fail=True)
            check(not any(data.iterdir()), "An exchanged DB directory was initialized")
        finally:
            data.rmdir()
            displaced.rename(data)
        journal = workspace / "state/install.json"
        original = journal.read_bytes()
        journal.write_text(json.dumps(dict(json.loads(original), stage=0)))
        try:
            self.lws("db-admin", "db-start", "--target", target, fail=True)
        finally:
            journal.write_bytes(original)
        restore = workspace / "state/restore.json"
        with restore.open("x") as record:
            record.write("{}")
        try:
            self.lws("db-admin", "db-start", "--target", target, fail=True)
        finally:
            restore.unlink()
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(lambda _: self.lws("db-admin", "db-start", "--target", target), range(2)))
        current = self.redmine_status()
        check(current["scope"] == "db" and set(current["services"]) == {"mariadb"} and not current["responding"],
              "The DB-only start published the site")
        process = (workspace / "run/mariadb.json").read_bytes()
        supervisor = current["supervisorPID"]
        self.observe_repeatedly(self.site, "running", scope="db")
        admin = urlsplit(self.lws("db-admin", "open", "--target", target)).port
        self.login(admin, "_lws_db_admin", self.passwords[self.site], "lw_issues", "trackers")
        self.lws("db-admin", "db-stop", "--target", target, fail=True)
        rails = workspace / "app/config/environment.rb"
        original = rails.read_bytes()
        try:
            rails.write_text("raise 'synthetic Puma boot failure'")
            self.redmine("start", fail=("Puma", "puma"))
            check(self.redmine_status()["scope"] == "db" and (workspace / "run/mariadb.json").read_bytes() == process,
                  "Failed promotion lost the held DB")
        finally:
            rails.write_bytes(original)
        self.redmine("start")
        current = self.redmine_status()
        check(current["scope"] == "full" and current["supervisorPID"] == supervisor and request(web, "/login")[0] == 200
              and (workspace / "run/mariadb.json").read_bytes() == process, "Promotion replaced the DB or supervisor")
        self.lws("db-admin", "db-stop", "--target", target, fail=True)
        kept = json.loads(self.redmine("stop", "--json"))
        current = self.redmine_status()
        check(kept["scope"] == "db" and kept["reason"] and set(current["services"]) == {"mariadb"}
              and current["supervisorPID"] == supervisor and (workspace / "run/mariadb.json").read_bytes() == process,
              "Demotion did not retain the original generation")
        reason = self.redmine("stop").strip()
        check(reason == kept["reason"], "Plain-text stop did not explain the retained MariaDB")
        print("  redmine stop:", reason, flush=True)
        for port in (web, current["ports"]["puma"]):
            with closing(socket.socket()) as probe:
                check(probe.connect_ex(("127.0.0.1", port)) == errno.ECONNREFUSED, "Redmine port remained open")
        self.lws("db-admin", "stop")
        self.lws("db-admin", "db-stop", "--target", target)
        current = self.redmine_status()
        check(not current["services"] and not current.get("supervisorPID") and self.stack_fingerprint() == regular,
              "Redmine DB stop left processes or disturbed the regular stack")
        self.lws("db-admin", "open", "--target", target)
        check(self.redmine_status()["scope"] == "db" and self.stack_fingerprint() == regular,
              "Stopped open published the site or changed the regular stack")
        self.lws("db-admin", "stop")
        self.lws("db-admin", "db-stop", "--target", target)
        self.redmine("start")
        print("PASS concurrent db-start, stopped open/login, failed Puma rollback, promotion/demotion PID and start, closed ports, scoped cleanup", flush=True)

    def check_redmine_identity_failures(self):
        target = self.target(self.site)
        db_socket = Path(self.redmine_status()["databaseSocket"])
        native = self.local / "redmine" / self.site / "run/mariadb.pid"
        record = native.with_suffix(".json")
        evidence = record.read_bytes()
        original_pid = native.read_bytes()
        account = self.sql(db_socket, "mysql", "SHOW GRANTS FOR '_lws_db_admin'@'localhost'")

        def refused():
            status = self.admin_status(self.site)
            check(status["permissions"]["state"] == "unverified", "Conflicting identity accepted")
            self.set_password(self.site, fail=True)
            self.lws("db-admin", "open", "--target", target, fail=True)
            self.lws("db-admin", "db-stop", "--target", target, fail=True)
            check(record.read_bytes() == evidence and db_socket.is_socket(), "Refusal removed DB evidence")
        try:
            native.write_text(str(os.getpid()))
            refused()
        finally:
            native.write_bytes(original_pid)
        token = self.sql(db_socket, "lw_issues", "SELECT HEX(token) FROM _localweb_install")
        check(re.fullmatch(r"[A-F0-9]+", token), "Invalid synthetic ownership token")
        try:
            self.sql(db_socket, "lw_issues", "UPDATE _localweb_install SET token='unverified-fixture'")
            refused()
        finally:
            self.sql(db_socket, "lw_issues", f"UPDATE _localweb_install SET token=UNHEX('{token}')")
        check(self.sql(db_socket, "mysql", "SHOW GRANTS FOR '_lws_db_admin'@'localhost'") == account,
              "Refusal modified the account")
        print("PASS conflicting native PID and schema token refused changes and retained evidence", flush=True)

    def write_stopped_site_marker(self):
        credentials = [str(self.local / "run/mariadb.sock"), self.passwords[self.wordpress]]
        query = """
        mysqli_report(MYSQLI_REPORT_OFF);
        [$socket,$pass] = json_decode(stream_get_contents(STDIN), true);
        $db = mysqli_connect("localhost","_lws_db_admin",$pass,"lw_second",0,$socket);
        if (!$db || !mysqli_query($db,"CREATE TABLE lws_acceptance (n INT PRIMARY KEY)")
                 || !mysqli_query($db,"INSERT INTO lws_acceptance VALUES (1840)")) exit(1);
        """
        result = subprocess.run([BREW / "opt/php@8.3/bin/php", "-n", "-r", query], input=json.dumps(credentials),
                                capture_output=True, text=True, timeout=10, env=self.env)
        self.assert_clean((result.stdout + result.stderr).encode())
        check(result.returncode == 0, "The DB administrator could not update the stopped site's schema")

    def check_other_database_on_stack_socket(self):
        regular = self.local / "run/mariadb.sock"
        dedicated = Path(self.redmine_status()["databaseSocket"])
        stack_record = self.local / "run/mariadb.json"
        redmine_record = self.local / "redmine" / self.site / "run/mariadb.json"
        evidence = [p.read_bytes() for p in (stack_record, redmine_record)]
        grants = self.sql(dedicated, "mysql", "SHOW GRANTS FOR '_lws_db_admin'@'localhost'")
        original = regular.with_name("verified.sock")
        regular.rename(original)
        try:
            os.link(dedicated, regular)
            check(self.sql(regular, "mysql", "SELECT @@socket") == str(dedicated), "Replacement listener is not the second DB")
            check(self.admin_status(self.wordpress)["permissions"]["state"] == "unverified", "Another DB was accepted")
            self.lws("db-admin", "open", fail=True)
            self.set_password(self.wordpress, fail=True)
            self.lws("db-admin", "db-stop", fail=True)
            check(os.path.samefile(regular, dedicated), "Observation unlinked the other DB")
        finally:
            regular.unlink(missing_ok=True)
            original.rename(regular)
        check(evidence == [p.read_bytes() for p in (stack_record, redmine_record)], "DB process records changed")
        check(self.sql(dedicated, "mysql", "SHOW GRANTS FOR '_lws_db_admin'@'localhost'") == grants,
              "The other DB's account changed")
        print("PASS another real MariaDB on the expected socket refused changes and retained both processes", flush=True)

    def exercise_accounts(self):
        site = self.wordpress
        admin = self.admin_status(site)["connection"]["username"]
        sock = self.local / "run/mariadb.sock"
        def account_count():
            return self.sql(sock, "mysql", f"SELECT COUNT(*) FROM mysql.global_priv WHERE User='{admin}' AND Host='localhost'")
        check(account_count() == "0" and not self.admin_status(site)["connection"]["configured"], "Expected fresh account")
        check("set-password" in self.lws("db-admin", "open", fail=True), "Unset open lacked setup instructions")
        check(not (self.runtime / "www/config.inc.php").exists() and not list((self.runtime / "run").glob("*.pid")),
              "Unset target created a runtime")
        with closing(socket.socket()) as probe:
            check(probe.connect_ex(("127.0.0.1", self.admin_port)) != 0, "Unset target had a listener")
        registration = self.local / "state/.db-admin-directory.json"
        registration.unlink()
        data_inode = (self.local / "mariadb").stat().st_ino
        self.set_password(site)
        check(registration.is_file(), "Legacy running DB did not establish trust")
        self.lws("stop")
        self.lws("start", site)
        check((self.local / "mariadb").stat().st_ino == data_inode and
              self.sql(sock, "lw_wp", "SHOW TABLES LIKE 'wp_options'") == "wp_options",
              "Legacy DB restart lost the original data")
        print("PASS legacy running DB registered before administration and restarted with its data", flush=True)
        check(account_count() == "1", "Setup did not create the account")
        port = urlsplit(self.lws("db-admin", "open")).port
        old_password = self.passwords[site]
        old_cookies, _ = self.login(port, admin, old_password, "lw_wp", "wp_options")
        # Replace only the public socket name. An authenticated session must still
        # talk to its original listener and send no connection to this new vnode.
        moved = sock.with_name("original.sock")
        sock.rename(moved)
        try:
            with closing(socket.socket(socket.AF_UNIX)) as replacement:
                replacement.bind(str(sock))
                replacement.listen(1)
                page = request(port, "/index.php?" + urlencode({"route": "/database/structure", "db": "lw_wp"}),
                               cookies=old_cookies)
                check("wp_options" in follow(port, page, old_cookies)[1], "Original DB session lost its socket pin")
                check(not select.select([replacement], [], [], 0)[0], "Old session reached the replacement DB socket")
        finally:
            sock.unlink(missing_ok=True)
            moved.rename(sock)
        print("PASS authenticated session remained bound to original socket after listener replacement", flush=True)
        accounts = json.loads((self.local / "config/accounts.json").read_text())
        for name, password in [("lw_wp", accounts["sites"][site]), ("lw_admin", accounts["admin"]),
                               ("lw_monitor", accounts["monitor"]), ("root", old_password),
                               (pwd.getpwuid(os.getuid()).pw_name, old_password)]:
            self.reject_login(port, name, password)
        self.set_password(site)
        port = urlsplit(self.lws("db-admin", "open")).port
        self.reject_login(port, admin, old_password)
        check("pma_username" in follow(port, request(port, "/", cookies=old_cookies), old_cookies)[1],
              "Old session survived password change")
        self.login(port, admin, self.passwords[site], "lw_wp", "wp_options")
        self.scan_files()  # Include the live config and authenticated PHP sessions before cleanup.
        # Model an interrupted write to a child record in this synthetic instance.
        # Keep the independent receipt, native PID and socket so explicit release can verify ownership.
        child_record = self.runtime / "run/php-fpm.json"
        original_child = child_record.read_bytes()
        child_record.unlink()
        try:
            state = json.loads(self.lws("db-admin", "db-status", "--json"))
            check(state["state"] == "unverified" and not state["canStop"], "Partial Web evidence permitted DB stop")
            self.lws("db-admin", "stop")
        finally:
            if (self.runtime / "run/instance.json").exists() and not child_record.exists():
                child_record.write_bytes(original_child)
        check(not (self.runtime / "run/instance.json").exists(), "Explicit Web release retained its verified receipt")
        self.lws("db-admin", "open")
        print("PASS incomplete Web record refused DB stop and explicit release verified the recorded child", flush=True)
        self.sql(sock, "lw_wp", "CREATE DATABASE outside_fixture")
        forbidden = ["mysql", "sys", "performance_schema", "outside_fixture"]
        self.schema_access(site, ["lw_wp", "lw_second"], forbidden)
        registry = self.shared / "sites.json"
        registered = registry.read_bytes()
        connection = self.admin_status(site)["connection"]
        try:
            registry.write_text(json.dumps([row for row in json.loads(registered) if row["id"] != "second"]))
            self.schema_access(site, ["lw_wp", "lw_second"], forbidden, connection)
            self.observe_repeatedly(site, "running", web=True)
            self.schema_access(site, ["lw_wp", "lw_second"], forbidden, connection)
            self.lws("db-admin", "db-status", "--json")
            self.schema_access(site, ["lw_wp"], forbidden + ["lw_second"], connection)
            self.lws("db-admin", "open")
            self.schema_access(site, ["lw_wp"], forbidden + ["lw_second"])
        finally:
            registry.write_bytes(registered)
        self.lws("db-admin", "open")
        self.schema_access(site, ["lw_wp", "lw_second"], forbidden)
        self.set_password(self.site)
        self.schema_access(self.site, ["lw_issues"], forbidden + ["lw_wp"])
        print("PASS unset refusal, password rotation, cookie invalidation, schema reconciliation and account isolation", flush=True)

    def stack_fingerprint(self):
        def summarize(result):
            return {item["service"]: item.get("pid") for item in result["services"] if item.get("pid")}
        states = summarize(json.loads(self.lws("status", "--json")))
        configs = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                   for p in (self.local / "config").glob("*.conf")}
        return states, configs, (self.shared / "sites.json").read_bytes()

    def check_runtime(self, port, version, fpm, site, table, other_table, previous_cookie=None):
        current = self.admin_status(site)
        selected = next(item for item in current["phpOptions"] if item["series"] == current["selectedPHP"])
        check(selected["compatibility"] == "verified" and selected["version"] == version, "Compatibility was not persisted")
        records = self.runtime / "run"
        master = json.loads((records / "php-fpm.json").read_text())["process"]
        executable = Path(master["executable"])
        check(executable == fpm and executable == Path(urlsplit(selected["fpm"]).path).resolve(), "Different FPM executable selected")
        self.check_live(master["pid"], executable)
        apache = json.loads((records / "apache.json").read_text())["process"]["pid"]
        listening = subprocess.run(["/usr/sbin/lsof", "-anP", "-p", str(apache), "-iTCP", "-sTCP:LISTEN"],
                                   check=True, capture_output=True, text=True).stdout
        check(f"TCP 127.0.0.1:{port} (LISTEN)" in listening and "TCP *:" not in listening, "Apache DB administration is not loopback-only")
        check(request(port, "/", host="unexpected.invalid")[0] == 421, "Unexpected Host was allowed")
        for route in ("/setup/", "/libraries/", "/vendor/", "/sql/", "/examples/", "/config.inc.php", "/.hidden"):
            check(request(port, route)[0] == 403, f"Protected path was not denied: {route}")
        if previous_cookie:
            old = dict(previous_cookie)
            reused = follow(port, request(port, "/", cookies=old), old)
            check("pma_username" in reused[1], "Cookie from the previous site remained authenticated")
        if self.options.lan_address:
            with closing(socket.socket()) as connection:
                connection.settimeout(3)
                check(connection.connect_ex((str(self.options.lan_address), port)) != 0,
                      "LAN IP accepted a connection on the DB administration port")

        account = current["connection"]["username"]
        cookies, page = self.login(port, account, self.passwords[site], "lw_" + site, table)
        other = self.site if site == self.wordpress else self.wordpress
        self.reject_login(port, account, self.passwords[other])
        if site == self.site:
            for username, filename in [("lw_redmine_app", "app"), ("lw_redmine_read", "read"), ("lw_redmine_maint", "maintenance")]:
                password = (self.local / "redmine" / self.site / "secrets" / filename).read_text().strip()
                self.reject_login(port, username, password)
        check(other_table not in page, "The other database table is visible")
        codes = request(port, "/index.php?" + urlencode({"route": "/database/structure",
                        "db": "lw_issues" if site == self.wordpress else "lw_wp"}), cookies=dict(cookies))
        check(other_table not in codes[1], "The other database directly exposed its table")
        warnings = sorted(set(re.findall(r"(?i)\b(?:warning|fatal error|deprecated|parse error)\b", page)))
        print(f"{site}\t{current['phpMyAdminVersion']}\t{executable}\t{version}\t200\t"
              f"login OK\t{table}\tpage={','.join(warnings) or 'none'}", flush=True)
        return cookies

    @staticmethod
    def check_live(pid, expected):
        lines = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "command="], check=True,
                               capture_output=True, text=True).stdout
        check("php-fpm" in lines or expected.name in lines, "FPM PID is not running")

    @staticmethod
    def report_php_log(path, *, offset=0, label):
        pattern = re.compile(r"(?i)\b(?:warning|fatal error|deprecated|parse error)\b")
        if not path.exists():
            print(f"  {label} {path.name}: no log", flush=True)
            return
        with path.open(errors="replace") as handle:
            handle.seek(offset if path.stat().st_size >= offset else 0)
            count = sum(1 for line in handle if pattern.search(line))
        print(f"  {label} {path.name}: {count} matching lines", flush=True)

    def matrix(self):
        for series in ("8.3", "8.5", "8.6"):
            self.lws("db-admin", "php", "--series", series)
            info = self.admin_status(self.wordpress)
            installation = next(row for row in info["phpOptions"] if row["series"] == series)
            fpm = Path(urlsplit(installation["fpm"]).path).resolve()
            probe = subprocess.run([fpm, "-n", "-v"], capture_output=True, text=True, check=True).stdout
            version = installation["version"]
            check(probe.startswith(f"PHP {version} ") and version.startswith(series + "."), "FPM series mismatch")
            cookie = None
            for site, table, other in [(self.wordpress, "wp_options", "trackers"),
                                       (self.site, "trackers", "wp_options")]:
                logs = self.runtime / "logs"
                files = [logs / name for name in ("php.log", "php-fpm.log")]
                sizes = [path.stat().st_size if path.exists() else 0 for path in files]
                url = self.lws("db-admin", "open", "--target", self.target(site))
                port = urlsplit(url).port
                check(port == self.admin_port and urlsplit(url).hostname == "127.0.0.1", "Unexpected DB administration URL")
                cookie = self.check_runtime(port, version, fpm, site, table, other, cookie)
                check(self.lws("db-admin", "open", "--target", self.target(site)) == url, "Repeated open changed the URL")
                for path, offset in zip(files, sizes):
                    self.report_php_log(path, offset=offset, label=f"PHP {series} / {site}")
        port = urlsplit(self.lws("db-admin", "open")).port
        check("pma_username" in follow(port, request(port, "/", cookies=cookie), cookie)[1],
              "Redmine session survived switching back to the regular stack")
        self.lws("db-admin", "stop")
        check(not self.admin_status(self.wordpress)["instanceRunning"], "DB administration did not stop")

    def preflight_failures(self, prefix):
        regular = self.stack_fingerprint()
        redmine = self.redmine_status()["services"]
        self.lws("db-admin", "php", "--series", "8.5")

        def reject(reason):
            self.lws("db-admin", "open", "--target", "stack", fail=True)
            status = self.admin_status(self.wordpress)
            check(status.get("blocked") == reason and not status["instanceRunning"], f"Expected {reason}")

        write_prefix(self.local, prefix)
        try:
            reject("distributionMissing")
            opt = prefix / "opt"
            package = opt / "phpmyadmin/share/phpmyadmin"
            package.mkdir(parents=True)
            (package / "index.php").write_text("<?php echo 'Synthetic non-login response';\n")
            (package / "RELEASE-DATE-99.1.0").touch()
            reject("requirementsUnavailable")
            manifest = package / "composer.json"
            manifest.write_text(json.dumps({"require": {"php": "^8.0"}}))
            reject("phpMissing")
            php = opt / "php@8.5"
            php.symlink_to((BREW / "opt/php@8.5").resolve(strict=True), target_is_directory=True)
            manifest.write_text(json.dumps({"require": {"php": "^8.0", "ext-lws-test-missing": "*"}}))
            reject("incompatible")
            manifest.write_text(json.dumps({"require": {"php": "^8.0"}}))
            self.lws("db-admin", "open", "--target", "stack", fail=("login page", "ログイン画面"))
            status = self.admin_status(self.wordpress)
            result = next(entry for entry in status["phpOptions"] if entry["series"] == "8.5")
            check(not status["instanceRunning"] and result["compatibility"] == "startupError" and result.get("lastError"),
                  "Login response failure was not recorded or cleaned up")
            check(not list((self.runtime / "run").glob("*.pid")), "A DB administration PID file remained")
        finally:
            write_prefix(self.local, BREW)
        check(self.stack_fingerprint() == regular and self.redmine_status()["services"] == redmine,
              "A DB administration error affected site services")
        print("PASS missing distribution/PHP/requirements, incompatible PHP, login failure persistence and isolation", flush=True)

    def execute(self):
        # Check whether sandbox or network rules would prevent the tests before any service starts.
        puma, web, legacy, site, health, self.admin_port = ports("127.0.0.1", 6)
        subprocess.run(["/bin/ps", "-p", str(os.getpid()), "-o", "pid="], check=True, capture_output=True)
        self.lws("init", "--shared-root", self.shared)
        self.lws("ports", "--site", site, "--health", health)
        (self.local / "config/db-admin.json").write_text(json.dumps({"port": self.admin_port, "results": []}))
        prefix = make_prefix(self.root)
        write_prefix(self.local, prefix)
        static = self.shared / "htdocs" / "static"
        static.mkdir()
        (static / "index.html").write_text("Synthetic static page")
        self.lws("site", "add", "--id", "static", "--path", "static", "--kind", "static")
        self.lws("start", "static")
        check("Synthetic static page" in request(site, "/static/")[1], "Static site needs optional DB admin software")
        self.lws("stop")
        web = self.redmine_without_php(prefix, puma, web, legacy)

        if self.options.lan_address:
            address = str(self.options.lan_address)
            lan, = ports(address, 1, [puma, web, legacy, site, health, self.admin_port])
            self.change_redmine_password(web)
            self.redmine("lan", "--address", address, "--port", lan, "--allow", address)
            self.redmine("restart")
            check(request(lan, "/login", address=address)[0] == 200
                  and request(lan, "/index.php?route=/", address=address)[0] == 404,
                  "Redmine LAN routes exposed phpMyAdmin or failed to serve Redmine")
        self.redmine("stop")
        write_prefix(self.local, BREW)
        self.redmine("start")
        body = self.shared / "htdocs" / self.wordpress
        body.mkdir()
        (body / "index.php").write_text("<?php echo 'Synthetic WordPress';\n")
        self.lws("site", "add", "--id", self.wordpress, "--path", self.wordpress, "--kind", "wordpress", "--php", "8.3", "--db")
        self.observe_while_locked()
        ready = self.admin_status(self.wordpress)
        check(ready["selectedPHP"] == "8.5" and ready["permissions"]["state"] == "stopped", "Unexpected initial choice or stopped DB state")
        self.lws("start", self.wordpress)
        self.sql(self.local / "run/mariadb.sock", "lw_wp", "CREATE TABLE wp_options (option_id INT PRIMARY KEY);")
        self.lws("site", "create", "--id", "second", "--kind", "php", "--php", "8.3", "--db")
        check("Synthetic WordPress" in request(site, "/wp/")[1], "Site page unavailable")
        self.exercise_accounts()
        self.exercise_redmine_scope(web)
        self.check_redmine_identity_failures()
        self.check_other_database_on_stack_socket()
        record = self.local / "redmine" / self.site / "run/supervisor-direct.json"
        original = record.read_bytes()
        changed = json.loads(original)
        changed["process"]["executable"] += ".old-bundle"
        record.write_text(json.dumps(changed))
        try:
            status = self.admin_status(self.site)
            permissions = status["permissions"]
            check(status["databaseRunning"] and permissions["canConnect"] and not permissions["canStop"]
                  and not permissions["canStart"] and
                  any(user in ("Redmine (state unverified)", "Redmine（状態を確認できません）") for user in permissions["users"]),
                  "Moved supervisor permissions or possible use were incorrect")
            self.set_password(self.site)
            self.lws("db-admin", "info", "--target", self.target(self.site))
            port = urlsplit(self.lws("db-admin", "open", "--target", self.target(self.site))).port
            self.login(port, "_lws_db_admin", self.passwords[self.site], "lw_issues", "trackers")
            self.lws("db-admin", "db-stop", "--target", self.target(self.site), fail=True)
            self.redmine("stop", fail=("supervisor", "監視プロセス"))
        finally:
            record.write_bytes(original)
            self.lws("db-admin", "stop")
        self.exercise_failure()
        baseline = self.stack_fingerprint()
        self.matrix()
        check(self.stack_fingerprint() == baseline, "The regular stack changed when using DB administration")
        print("PASS DB administration PHP changes kept stack PIDs, Apache and FPM configurations, and site PHP", flush=True)
        self.preflight_failures(prefix)
        self.lws("save", self.wordpress)
        state = json.loads((self.local / "state" / (self.wordpress + ".json")).read_text())
        self.lws("stop")
        self.lws("restore", self.wordpress, "--generation", state["generation"])
        self.lws("start", self.wordpress)
        check(self.admin_status(self.wordpress)["connection"]["configured"], "Regular restore lost the account")
        port = urlsplit(self.lws("db-admin", "open")).port
        self.login(port, "_lws_db_admin", self.passwords[self.wordpress], "lw_wp", "wp_options")
        self.lws("db-admin", "stop")
        self.lws("stop")
        prefs = self.local / "config/db-admin.json"
        original = prefs.read_bytes()
        try:
            prefs.write_bytes(b"{")
            self.lws("db-admin", "status", fail=("format", "フォーマット", "形式", "JSON"))
            self.lws("start", self.wordpress)
            check("Synthetic WordPress" in request(site, "/wp/")[1], "Corrupt DB admin preferences blocked the site")
            self.lws("stop")
        finally:
            prefs.write_bytes(original)
        self.set_password(self.wordpress, fail=True)
        check(self.admin_status(self.wordpress)["blocked"] == "databaseStopped", "Stopped DB was not detected")
        trust = self.local / "state/.db-admin-directory.json"
        self.redmine("stop")
        services, jobs = self.observation_services()
        check(not services and not jobs, "Expected both targets to be fully stopped")
        self.observe_repeatedly(self.wordpress, "stopped")
        self.observe_repeatedly(self.site, "stopped")
        saved = trust.read_bytes()
        trust.unlink()
        try:
            self.observe_repeatedly(self.wordpress, "unverified", reason=(
                "Start a site once to enable standalone database startup.",
                "一度サイトから起動すると、DB 単独の起動が使えるようになります。",
            ))
            self.lws("db-admin", "open", "--target", "stack", fail=True)
            check(not self.admin_status(self.wordpress)["instanceRunning"], "An unverified target launched the Web runtime")
            check(not (self.local / "run/mariadb.json").exists(), "An unverified target started MariaDB")
        finally:
            trust.write_bytes(saved)
            trust.chmod(0o600)
        self.lws("db-admin", "db-start")
        check(set(self.stack_fingerprint()[0]) == {"mariadb"} and not self.admin_status(self.wordpress)["instanceRunning"],
              "Explicit DB start launched other services")
        self.observe_repeatedly(self.wordpress, "running")
        self.lws("db-admin", "db-stop")
        self.lws("db-admin", "open", "--target", "stack")
        status = self.admin_status(self.wordpress)
        check(status["databaseRunning"] and status["instanceRunning"], "Verified open did not start DB and Web")
        check(set(self.stack_fingerprint()[0]) == {"mariadb"}, "Site services started with the managed DB")
        process = (self.local / "run/mariadb.json").read_bytes()
        self.lws("db-admin", "db-start")
        self.lws("db-admin", "db-start")
        self.lws("db-admin", "db-stop", fail=True)
        self.lws("restore", self.wordpress, "--generation", state["generation"], fail=("phpMyAdmin",))
        self.write_stopped_site_marker()
        self.lws("save", self.wordpress)
        self.lws("htdocs", "start")
        self.lws("db-admin", "stop")
        self.lws("stop")
        check((self.local / "run/mariadb.json").read_bytes() == process, "Ordinary stop replaced or stopped held MariaDB")
        self.lws("db-admin", "db-stop")
        check(not (self.local / "run/mariadb.json").exists(), "Explicit DB stop left MariaDB running")
        self.lws("save", "second")
        second = self.local / "state/second.json"
        generation = json.loads(second.read_bytes())["generation"]
        dump = self.shared / "db-dumps" / "second" / f"{generation}.sql.gz"
        with gzip.open(dump, "rb") as archived:
            check(b"(1840)" in archived.read(), "The stopped site's saved dump lacks the admin write")
        self.lws("save", "second")
        check(json.loads(second.read_bytes())["generation"] == generation, "Unchanged stopped site got a new generation")
        print("PASS stopped site admin write survived htdocs and DB stop, saved dump verified and generation reused", flush=True)
        if self.options.service_parent:
            self.cross_process_stops(self.options.service_parent)
        if self.options.measure_observation:
            self.measure_observation_contention()
        self.scan_files()
        for start in range(0, len(self.cli_pids), 60):
            ids = ",".join(str(pid) for pid in self.cli_pids[start:start+60])
            predicate = 'subsystem == "org.localredmineserver.app" AND processIdentifier IN {' + ids + '}'
            log = subprocess.run(["/usr/bin/log", "show", "--start", self.started_at, "--info", "--debug",
                                  "--predicate", predicate], capture_output=True, timeout=90)
            self.assert_clean(log.stdout + log.stderr)
            check(log.returncode == 0, "Could not inspect the synthetic CLI unified log")
        print("PASS regular restore retained credentials, stopped instance refused operations, no plaintext in files or CLI output", flush=True)

    def measure_observation_contention(self):
        from concurrent.futures import ThreadPoolExecutor
        target = self.target(self.site)
        def compare(label, destination, prepare, operation, verify):
            times = {False: [], True: []}
            counts = []
            busy_times = []
            for round_number in range(5):
                for observe in ((False, True) if round_number % 2 == 0 else (True, False)):
                    prepare()
                    started_poll = threading.Event()
                    finished = threading.Event()
                    def poll():
                        elapsed = []
                        while not finished.is_set():
                            started_poll.set()
                            began = time.monotonic()
                            result = json.loads(self.lws("db-admin", "db-status", "--target", destination, "--observe", "--json"))
                            elapsed.append((result.get("state") == "busy", time.monotonic() - began))
                            check("permissions" in result or result.get("state") == "busy", "Invalid observer response")
                            # Poll throughout the operation without busy-spawning CLI processes.
                            finished.wait(0.1)
                        return elapsed
                    with ThreadPoolExecutor(max_workers=1) as pool:
                        worker = pool.submit(poll) if observe else None
                        if worker:
                            check(started_poll.wait(2), "Observer did not start")
                        began = time.monotonic()
                        try:
                            operation()
                            times[observe].append(time.monotonic() - began)
                        finally:
                            finished.set()
                        if worker:
                            elapsed = worker.result()
                            check(elapsed, "Observation loop did not sample the operation")
                            counts.append(len(elapsed))
                            busy_times.extend(seconds for busy, seconds in elapsed if busy)
                    verify()
            for mode, values in times.items():
                print(f"TIMING {label} observe={mode} seconds={values} median={statistics.median(values):.3f}", flush=True)
            print(f"PASS {label} identical operation outcomes; concurrent sample counts {counts}; "
                  f"busy replies={len(busy_times)} max={max(busy_times, default=0):.3f}s", flush=True)

        state_file = self.local / "state" / (self.wordpress + ".json")
        self.lws("start", self.wordpress)
        self.lws("save", "--keep-running", self.wordpress)
        generation = json.loads(state_file.read_bytes())["generation"]
        def check_generation():
            check(json.loads(state_file.read_bytes())["generation"] == generation, "Unexpected generation after operation")
        compare("save", "stack", lambda: None, lambda: self.lws("save", "--keep-running", self.wordpress), check_generation)
        self.lws("stop")
        compare("restore", "stack", lambda: None,
                lambda: self.lws("restore", self.wordpress, "--generation", generation), check_generation)
        def check_stopped():
            check(not self.redmine_status()["services"], "Redmine did not stop")
        compare("redmine-stop", target, lambda: self.redmine("start"), lambda: self.redmine("stop"), check_stopped)
        self.lws("db-admin", "db-start", "--target", target)
        def check_scope(scope):
            check(self.redmine_status()["scope"] == scope, f"Expected Redmine scope {scope}")
        def promote():
            self.redmine("start")
            check_scope("full")
        def demote():
            self.redmine("stop")
            check_scope("db")
        compare("full-to-db", target, promote, lambda: self.redmine("stop"), lambda: check_scope("db"))
        compare("db-to-full", target, demote, lambda: self.redmine("start"), lambda: check_scope("full"))
        demote()
        self.lws("db-admin", "db-stop", "--target", target)

    def cross_process_stops(self, probe):
        self.redmine("stop")
        with subprocess.Popen([probe, self.local, self.cli, self.site], env=self.env, text=True,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as parent:
            def app(action):
                parent.stdin.write(action + "\n")
                parent.stdin.flush()
                check(select.select([parent.stdout], [], [], 120)[0] and parent.stdout.readline() == "OK\n",
                      f"Core helper failed: {action}")

            def cli(action):
                if action.startswith("redmine-"):
                    self.redmine(action.removeprefix("redmine-"))
                else:
                    self.lws("db-admin", {"close": "stop"}.get(action, action))

            try:
                for launch, stop in [(app, cli), (cli, app)]:
                    for label, start_action, stop_action, records in [
                            ("MariaDB", "db-start", "db-stop", [self.local / "run/mariadb.json"]),
                            ("admin Web", "open", "close", [self.runtime / "run" / (name + ".json")
                                                         for name in ("apache", "php-fpm")]),
                            ("Redmine", "redmine-start", "redmine-stop",
                             [self.local / "redmine" / self.site / "run" / (name + ".json")
                              for name in ("supervisor-direct", "mariadb", "puma", "apache")])]:
                        launch(start_action)
                        pids = [json.loads(path.read_bytes())["process"]["pid"] for path in records]
                        stop(stop_action)
                        if start_action == "open":
                            check(not self.admin_status(self.wordpress)["instanceRunning"]
                                  and not (self.runtime / "run/instance.json").exists(), "Admin Web still running")
                            stop("db-stop")
                        deadline = time.monotonic() + 3
                        for pid in pids:
                            while True:
                                try:
                                    os.kill(pid, 0)
                                except ProcessLookupError:
                                    break
                                check(time.monotonic() < deadline, f"{label} child not reaped")
                                time.sleep(.05)
                        check(all(not path.exists() for path in records), "Stopped process receipt remains")
                        check(self.admin_status(self.wordpress)["blocked"] == "databaseStopped" and
                              json.loads(self.lws("db-admin", "db-status", "--json"))["state"] == "stopped" and
                              not self.redmine_status()["services"], "Unexpected service status after stop")
                        print(f"PASS {label} cross-process stop ({launch.__name__} to {stop.__name__})", flush=True)
            finally:
                parent.stdin.close()
                check(parent.wait(timeout=10) == 0, "Core helper failed on exit")

    def cleanup(self):
        if not (self.local / "config/local.json").exists():
            return
        errors = []
        for action in [("db-admin", "stop"), *(("redmine", "stop", "--site", site) for site in self.subcommands), ("stop",)]:
            try:
                self.lws(*action)
            except (RuntimeError, subprocess.SubprocessError) as error:
                errors.append(str(error))
        for site in self.subcommands:
            if (self.local / "redmine" / site / "run/db-admin-hold.json").exists():
                self.lws("db-admin", "db-stop", "--target", "redmine:" + site)
        if (self.local / "state/.db-admin-hold.json").exists():
            self.lws("db-admin", "db-stop")
        # Staged restore workspaces may need a short socket path outside the
        # scratch tree. Derive only this fixture's directories from its receipts.
        for original in (self.local / "backups/redmine").glob("restore-*/original-install.json"):
            journal = json.loads(original.read_bytes())
            if journal["site"] != self.site:
                continue
            workspace = original.parent / "workspace"
            key = f"{workspace}/{self.site}/{journal['creationId'].upper()}"
            digest = hashlib.sha256(key.encode()).hexdigest()[:24]
            short = Path("/private/tmp") / f"lrs-r-{os.geteuid()}-{digest}"
            if short.exists():
                check(not short.is_symlink() and short.stat().st_uid == os.geteuid(), "Unknown short socket directory")
                short.rmdir()
        check(not errors, "Cleanup failed: " + "; ".join(errors))


def verify_import(options):
    filename = REPO / "scripts/verify-redmine-import.py"
    spec = importlib.util.spec_from_file_location("redmine_import_fixture", filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    class OfflineImport(module.ImportTest):
        def lws(self, *args, **kwargs):
            output = super().lws(*args, **kwargs)
            if args[0] == "init":
                write_prefix(self.local, make_prefix(self.local.parent))
            return output

    # The existing import fixture requires its scratch paths under ~/lws-test.
    with tempfile.TemporaryDirectory(prefix="db-admin-import-", dir=os.environ.get("LOCALREDMINE_SERVICE_TEST_DIR", Path.home() / "lws-test")) as scratch:
        root = Path(scratch)
        shared = root / "shared"
        shared.mkdir()
        module.RESERVED_PORTS.update(EXCLUDED)
        os.environ.update(LOCALREDMINE_REDMINE_VERIFY_HOME=str(root / "local"),
                          LOCALREDMINE_REDMINE_VERIFY_SHARED=str(shared),
                          LOCALREDMINE_PREFERENCES_FILE=str(root / "preferences.json"),
                          LOCALREDMINE_BUILD_ROOT=str(root))
        OfflineImport(options).execute()


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--archive", type=Path, required=True, help="Cached Redmine archive")
    parser.add_argument("--gem-cache", type=Path, required=True, help="Offline Redmine gem cache")
    parser.add_argument("--lan-address", type=ipaddress.IPv4Address, help="This Mac's own LAN IPv4")
    parser.add_argument("--service-parent", type=Path, help="Long-lived Core test executable")
    parser.add_argument("--measure-observation", action="store_true", help="Measure five paired operation timings")
    parser.add_argument("--verify-import", action="store_true")
    options = parser.parse_args()
    if options.lan_address and (options.lan_address.is_loopback or options.lan_address.is_unspecified
                                or options.lan_address.is_multicast or options.lan_address.is_reserved):
        parser.error("--lan-address must be the local Mac's LAN IPv4")
    if not options.archive.is_file() or not options.gem_cache.is_dir():
        parser.error("Supply an existing offline archive and gem cache")
    scratch = Path(tempfile.mkdtemp(prefix="lws-admin-", dir=os.environ.get("LOCALREDMINE_SERVICE_TEST_DIR", "/private/tmp")))
    scenario = Scenario(options, scratch)
    try:
        scenario.execute()
    except Exception:
        for name in ("php.log", "php-fpm.log"):
            scenario.report_php_log(scenario.runtime / "logs" / name, label="failure before cleanup")
        raise
    finally:
        try:
            scenario.cleanup()
        except RuntimeError:
            print(f"Cleanup records retained at {scratch}", flush=True)
            raise
        shutil.rmtree(scratch)
    if options.verify_import:
        verify_import(options)


if __name__ == "__main__":
    main()
