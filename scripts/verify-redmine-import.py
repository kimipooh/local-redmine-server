"""Build a synthetic external backup and exercise import on isolated local sites."""

import argparse
import gzip
import hashlib
import http.client
import io
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import signal
import socket
import subprocess
import tarfile
from urllib.parse import unquote, urlsplit


ARCHIVES = ("db.sql.gz", "files.tar.gz", "config.tar.gz")
COUNTS = (
    "projects", "issues", "journals", "wiki_pages", "wiki_contents", "attachments", "users",
    "members", "enabled_modules", "custom_fields", "schema_migrations", "repositories",
    "auth_sources", "webhooks",
)
RESERVED_PORTS = {80, 443, 3306, 8080, 8888, 8889, 9000, 11111, 18079, 18080, 18378, 18379}


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def under_test_root(variable):
    value = os.environ.get(variable)
    path = Path(value).resolve() if value else None
    require(path and (Path.home() / "lws-test").resolve() in path.parents, f"Set {variable} under ~/lws-test")
    return path


def run(args, env, *, input=None, success=True, timeout=90, expected_error=None):
    result = subprocess.run(
        [str(arg) for arg in args], input=input, env=env, capture_output=True, timeout=timeout
    )
    require((result.returncode == 0) == success,
            f"{Path(args[0]).name} {args[1:4]} returned {result.returncode}: "
            f"{result.stderr.decode(errors='replace')[:500]}")
    if expected_error is not None:
        messages = (expected_error,) if isinstance(expected_error, str) else expected_error
        require(any(message.encode() in result.stderr for message in messages), f"Expected error: {messages}")
    return result.stdout


def hashes(folder):
    (folder / "SHA256SUMS").write_text(
        "".join(f"{hashlib.sha256((folder / name).read_bytes()).hexdigest()}  {name}\n" for name in ARCHIVES)
    )


def unused_ports(count, address="127.0.0.1", excluded=()):
    held = []
    try:
        while len(held) < count:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as candidate:
                candidate.bind((address, 0))
                candidate.listen()
                if candidate.getsockname()[1] not in RESERVED_PORTS and candidate.getsockname()[1] not in excluded:
                    held.append(candidate.dup())
        return [sock.getsockname()[1] for sock in held]
    finally:
        for sock in held:
            sock.close()


class ImportTest:
    def __init__(self, options):
        self.cli = options.cli.resolve(strict=True)
        self.local = under_test_root("LOCALREDMINE_REDMINE_VERIFY_HOME")
        self.shared = under_test_root("LOCALREDMINE_REDMINE_VERIFY_SHARED")
        self.preferences = under_test_root("LOCALREDMINE_PREFERENCES_FILE")
        self.build = under_test_root("LOCALREDMINE_BUILD_ROOT")
        require(self.build.is_dir() and self.shared.is_dir() and not any(self.shared.iterdir()),
                "The build must exist and the test shared folder must be empty")
        require(not self.local.exists() and not self.preferences.exists(),
                "Use a fresh test local root and preferences file")
        require(self.local != self.shared and self.local not in self.shared.parents
                and self.shared not in self.local.parents, "Local and shared roots must be distinct")
        self.env = dict(os.environ, LOCALREDMINE_HOME=str(self.local), LOCALREDMINE_PREFERENCES_FILE=str(self.preferences),
                        HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1", LOCALREDMINE_LANGUAGE="en")
        self.install = []
        for key, path in (("--archive", options.archive), ("--gem-cache", options.gem_cache)):
            if path:
                self.install.extend((key, path.resolve(strict=True)))
        self.restart_sites = []
        self.source = "import_source"
        self.target = "import_target"
        self.folder = self.local / "synthetic-backup"

    def lws(self, *args, **kwargs):
        return run([self.cli, *args], self.env, **kwargs)

    def redmine(self, command, site, *args, **kwargs):
        return self.lws("redmine", command, "--site", site, *args, **kwargs)

    def status(self, site):
        return json.loads(self.redmine("status", site, "--json"))

    def receipt(self, site):
        status = json.loads(self.lws("status", "--json"))
        return next((x for x in status.get("redmineImports", []) if x["site"] == site), None)

    def create(self, site):
        self.lws("site", "create", "--kind", "redmine", "--id", site)

    def start(self, site):
        if site not in self.restart_sites:
            self.restart_sites.append(site)
        self.redmine("start", site)

    def db_command(self, site, executable):
        state = self.status(site)
        datadir = Path(unquote(urlsplit(state["dataDirectory"]).path))
        check_socket = Path(state["databaseSocket"])
        require(datadir == self.local / "redmine" / site / "mariadb" and
                state["databaseConnected"] and state["database"] == f"lw_{site}" and check_socket.is_socket(),
                "The test MariaDB instance does not match its isolated site")
        binary = Path("/opt/homebrew/opt/mariadb@11.8/bin") / executable
        return [binary, "--no-defaults", "--protocol=socket", f"--socket={check_socket}",
                f"--user={pwd.getpwuid(os.getuid()).pw_name}"]

    def sql(self, site, statement):
        return run([*self.db_command(site, "mariadb"), "--batch", "--skip-column-names", f"lw_{site}"],
                   self.env, input=statement.encode()).decode().strip()

    def counts(self, site):
        cols = ",".join(f"(SELECT COUNT(*) FROM `{table}`)" for table in COUNTS)
        return [int(value) for value in self.sql(site, f"SELECT {cols};").split()]

    def user_hashes(self, site):
        rows = self.sql(site, "SELECT id, HEX(login), HEX(hashed_password), admin FROM users ORDER BY id;")
        return [hashlib.sha256(row.encode()).digest() for row in rows.splitlines()]

    def make_backup(self, ports):
        self.create(self.source)
        self.redmine("install", self.source, "--puma-port", ports[0], "--web-port", ports[1],
                     "--db-admin-port", ports[2], *self.install, timeout=3700)
        self.start(self.source)
        payload = b"synthetic Redmine attachment\n"
        digest = hashlib.sha256(payload).hexdigest()
        files = self.local / "redmine" / self.source / "attachments"
        attachment = files / "2026/01/sample.bin"
        attachment.parent.mkdir(parents=True)
        attachment.write_bytes(payload)
        self.sql(self.source, f"""
            ALTER DATABASE `lw_{self.source}` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
            INSERT INTO attachments (filename,disk_filename,disk_directory,filesize,digest,author_id)
              VALUES ('sample.bin','sample.bin','2026/01',{len(payload)},'{digest}',1);
            DELETE FROM settings WHERE name IN ('webhooks_enabled','autofetch_changesets');
            INSERT INTO repositories (url) VALUES ('');
            INSERT INTO settings (name,value,updated_on) VALUES ('autofetch_changesets','1',NOW());
            INSERT INTO webhooks (url,user_id,active,created_at,updated_at)
              VALUES ('http://127.0.0.1:1/sample',1,0,NOW(),NOW());
            INSERT INTO settings (name,value,updated_on) VALUES ('webhooks_enabled','1',NOW());
        """)
        self.folder.mkdir()
        args = [*self.db_command(self.source, "mariadb-dump"), "--default-character-set=utf8mb4", "--hex-blob",
                f"--ignore-table=lw_{self.source}._localweb_install", "--databases", f"lw_{self.source}"]
        dump = run(args, self.env)
        (self.folder / "db.sql.gz").write_bytes(gzip.compress(dump))
        with tarfile.open(self.folder / "files.tar.gz", "w:gz", format=tarfile.GNU_FORMAT) as archive:
            archive.add(files, arcname=".")
        compose = b"services:\n  redmine:\n    image: redmine:7.0.4\n  db:\n    image: mariadb:11.8\n"
        with tarfile.open(self.folder / "config.tar.gz", "w:gz", format=tarfile.GNU_FORMAT) as archive:
            member = tarfile.TarInfo("compose.yaml")
            member.size = len(compose)
            archive.addfile(member, io.BytesIO(compose))
        hashes(self.folder)
        original_counts = self.counts(self.source)
        self.redmine("stop", self.source)
        return dump, original_counts, digest

    def check(self, site, success=True, issue=None):
        report = json.loads(self.redmine("import", site, "--from", self.folder, "--check-only", success=success))
        if issue is not None:
            require(any(x["item"] == issue and not x["passed"] for x in report["checks"]),
                    f"Expected preflight failure in {issue}")
        return report

    def invalid_input(self, dump):
        missing = self.folder / "config.tar.gz"
        alternate = self.folder / "saved-config"
        missing.rename(alternate)
        try:
            self.check(self.target, False, "input")
        finally:
            alternate.rename(missing)
        database = self.folder / "db.sql.gz"
        original_db = database.read_bytes()
        try:
            database.write_bytes(b"checksum mismatch")
            self.check(self.target, False, "hashes")
            for sql, issue in (
                (re.sub(rb"(?m)^USE `[^`]+`;", b"USE `other`;", dump), "dump"),
                (dump.replace(b"-- Dump completed", b"CREATE VIEW denied AS SELECT 1;\n-- Dump completed"), "dump"),
                (dump.replace(b"-- Dump completed",
                              b"INSERT INTO `schema_migrations` VALUES ('20991231235959');\n-- Dump completed"), "migrations"),
                (dump.replace(b"-- Dump completed",
                              b"INSERT INTO `schema_migrations` VALUES ('1-synthetic');\n-- Dump completed"), "plugins"),
            ):
                require(sql != dump, f"Synthetic mutation did not change the dump for {issue}")
                database.write_bytes(gzip.compress(sql))
                hashes(self.folder)
                self.check(self.target, False, issue)
        finally:
            database.write_bytes(original_db)
            hashes(self.folder)
        files = self.folder / "files.tar.gz"
        original_files = files.read_bytes()
        try:
            for name, kind in (("link", tarfile.SYMTYPE), ("../escape", tarfile.REGTYPE),
                               ("/absolute", tarfile.REGTYPE)):
                with tarfile.open(files, "w:gz", format=tarfile.GNU_FORMAT) as archive:
                    member = tarfile.TarInfo(name)
                    member.type = kind
                    if kind == tarfile.SYMTYPE:
                        member.linkname = "somewhere"
                    archive.addfile(member)
                hashes(self.folder)
                self.check(self.target, False, "archive")
        finally:
            files.write_bytes(original_files)
            hashes(self.folder)
        self.check(self.source, False, "site")
        self.redmine("unregister", self.source)
        self.check(self.source, False, "site")
        self.redmine("reattach", self.source)
        local = self.local / "redmine" / "retained_candidate"
        shared = self.shared / "db-dumps" / ".redmine" / "retained_candidate"
        local.mkdir(mode=0o700)
        try:
            self.check("retained_candidate", False, "site")
        finally:
            local.rmdir()
        shared.mkdir(parents=True)
        try:
            self.check("retained_candidate", False, "site")
        finally:
            shared.rmdir()
        print("PASS required files, hashes, SQL, migrations, tar and retained site collisions", flush=True)

    def assert_running(self, expected_counts, expected_digest):
        state = self.status(self.target)
        port = state["ports"]["web"]
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        try:
            connection.request("GET", "/login")
            response = connection.getresponse()
            require(response.status == 200, "Redmine login did not respond")
            response.read()
        finally:
            connection.close()
        require(state["responding"] and urlsplit(state["webURL"]).hostname == "127.0.0.1",
                "Redmine did not respond on loopback")
        require(self.counts(self.target) == expected_counts, "Imported database counts changed")
        require(self.sql(self.target, "SELECT COUNT(*) FROM settings WHERE "
                         "name IN ('webhooks_enabled','autofetch_changesets') AND value='0';") == "2",
                "An external integration is enabled")
        saved = self.local / "redmine" / self.target / "attachments/2026/01/sample.bin"
        require(hashlib.sha256(saved.read_bytes()).hexdigest() == expected_digest, "Attachment digest mismatch")

    def fail_preparation(self, site, archive):
        self.redmine("import", site, "--from", self.folder, "--archive", archive, success=False, timeout=300)
        receipt = self.receipt(site)
        require(receipt and receipt.get("failure") and receipt["current"] == "prepared",
                "Failed preparation is missing its stage and reason")
        return receipt

    def transaction(self, expected_counts, digest):
        registry = self.shared / "sites.json"
        previous = registry.read_bytes()
        source_state = self.status(self.source)
        bad = self.local / "bad-release.tar.gz"
        bad.write_bytes(b"synthetic bad release")
        receipt = self.fail_preparation(self.target, bad)
        require(registry.read_bytes() == previous and self.status(self.source) == source_state,
                "A failed import changed shared state or the neighbor")
        self.redmine("import", self.target, "--retry", *self.install, timeout=3700)
        state = self.status(self.target)
        require(not state["services"] and not state["agentInstalled"] and not state["agentLoaded"]
                and state.get("lan") is None and state["installationStage"] == "complete"
                and state["importedFromBackup"] is True,
                "The imported site must be recognized as imported, stopped and local-only")
        after = self.receipt(self.target)
        require(after["attempt"] == receipt["attempt"] and after["completed"] == "complete" and
                after["originallyEnabled"]["webhooks_enabled"] and after["webhookCount"] == 1 and
                after["originallyEnabled"]["autofetch_changesets"] and
                after["mailDeliveryDisabled"],
                "The completed receipt does not retain the original integration state")
        self.start(self.target)
        self.assert_running(expected_counts, digest)
        self.redmine("restart", self.target)
        self.assert_running(expected_counts, digest)
        self.redmine("stop", self.target)
        print("PASS retry, counts, attachment hash, loopback login, restart and stopped registration", flush=True)

        discard = "discard_import"
        self.fail_preparation(discard, bad)
        self.redmine("import", discard, "--discard")
        require(self.receipt(discard) is None and not (self.local / "redmine" / discard).exists(),
                "Discard left a receipt or candidate")
        self.redmine("import", discard, "--from", self.folder, *self.install, timeout=3700)
        require(self.status(discard)["installationStage"] == "complete", "Import after discard failed")
        print("PASS discard and reimport with the same ID", flush=True)

        cancel = "cancel_import"
        argv = [self.cli, "redmine", "import", "--site", cancel, "--from", self.folder, *self.install]
        with subprocess.Popen(argv, cwd=self.local, env=self.env, stdout=subprocess.DEVNULL,
                              stderr=subprocess.PIPE) as worker:
            require(bool(worker.stderr.readline()), "Import did not reach an interruptible stage")
            worker.send_signal(signal.SIGINT)
            worker.communicate(timeout=90)
            require(worker.returncode != 0, "Cancellation returned success")
        require(self.receipt(cancel) is None and not (self.local / "redmine" / cancel).exists(),
                "Cancellation left a receipt or candidate")
        self.redmine("import", cancel, "--from", self.folder, *self.install, timeout=3700)
        require(self.status(cancel)["installationStage"] == "complete", "Import after cancel failed")
        print("PASS cancel and reimport with the same ID", flush=True)

    def execute(self):
        ports = unused_ports(3)
        self.lws("init", "--shared-root", self.shared)
        try:
            dump, counts, digest = self.make_backup(ports)
            require(self.status(self.source)["importedFromBackup"] is False, "A fresh site was identified as imported")
            self.check(self.target)
            self.invalid_input(dump)
            self.transaction(counts, digest)
        finally:
            for site in reversed(self.restart_sites):
                self.redmine("stop", site)

    def automatic_lan(self, address, lan):
        target = self.target
        candidates = json.loads(self.redmine("lan-candidates", target, "--json"))
        candidate = next((row for row in candidates["candidates"]
                          if row["address"] == address and row.get("reason") is None), None)
        require(candidate, "The specified address is not an eligible IPv4 address of this Mac")
        interface = candidate["interface"]

        def fetch(url, source, expected):
            endpoint = urlsplit(url)
            require(endpoint.hostname == address, "The LAN URL refers to a host outside this test")
            connection = http.client.HTTPConnection(address, endpoint.port, timeout=10, source_address=(source, 0))
            try:
                connection.request("GET", "/login")
                require(connection.getresponse().status == expected, f"Expected HTTP {expected} from {source}")
            finally:
                connection.close()

        def require_failed_start(detail):
            self.redmine("start", target, success=False, expected_error=detail)
            failed = self.status(target)
            require(detail in failed.get("startupFailure", "") and not failed.get("activeLANURL")
                    and not failed["responding"], "Startup failure was not reported correctly")

        self.redmine("lan", target, "--off")
        self.redmine("lan", target, "--auto", "--interface", interface)
        saved = self.status(target)["lanSettings"]
        require(not saved["enabled"] and saved["manual"]["port"] == lan, "Editing disabled LAN lost manual settings")
        self.redmine("lan", target, "--enable")
        self.redmine("start", target)
        initial = self.status(target)
        automatic_url = initial["activeLANURL"]
        require(initial["activeLAN"]["interface"] == interface
                and initial["activeLAN"]["binding"]["allowed"] == [candidate["cidr"]], "Incorrect automatic binding")
        fetch(automatic_url, address, 200)
        fetch(automatic_url, "127.0.0.1", 403)

        reply = self.redmine("lan", target, "--address", address, "--port", lan, "--allow", address)
        deferred_messages = ("Settings saved. They take effect the next time Redmine starts.",
                             "設定を保存しました。Redmine の次回起動時に反映されます")
        require(any(message.encode() in reply for message in deferred_messages), "Missing deferred save message")
        pending = self.status(target)
        require(pending["activeLANURL"] == automatic_url and pending["lanChangesPending"]
                and pending["lanSettings"]["mode"] == "manual", "Saving changed the current binding")
        fetch(automatic_url, address, 200)
        self.redmine("restart", target)
        active = self.status(target)
        require(urlsplit(active["activeLANURL"]).port == lan and not active["lanChangesPending"], "Restart did not apply manual settings")
        fetch(active["activeLANURL"], address, 200)

        self.redmine("lan", target, "--off")
        require(self.status(target)["activeLANURL"] == active["activeLANURL"], "Saving off closed the current listener")
        self.redmine("restart", target)
        require(not self.status(target).get("activeLANURL"), "LAN remained active after restart")
        self.redmine("stop", target)

        self.redmine("lan", target, "--auto", "--interface", interface, "--enable")
        self.redmine("start", target)
        require(self.status(target)["activeLANURL"] == automatic_url, "Automatic port changed after the mode switch")
        self.redmine("stop", target)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as occupied:
            automatic_port = urlsplit(automatic_url).port
            occupied.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            occupied.bind((address, automatic_port))
            occupied.listen()
            require_failed_start(automatic_url)

        self.redmine("lan", target, "--auto", "--interface", "lws-no-such-interface")
        require_failed_start("lws-no-such-interface")
        self.redmine("lan", target, "--address", "192.0.2.254", "--port", lan, "--allow", "192.0.2.0/24")
        require_failed_start("192.0.2.254")
        self.redmine("lan", target, "--off")
        print("PASS automatic HTTP 200/403, deferred manual/off, stable automatic port and startup diagnostics", flush=True)

        # The source is a fresh installation and still has its initial admin password.
        password_error = ("initial administrator password", "初期管理者パスワードの変更確認")
        self.redmine("lan", self.source, "--auto", "--interface", interface, "--enable",
                     success=False, expected_error=password_error)
        require(not self.status(self.source)["lanSettings"]["enabled"], "Stopped save enabled LAN before password change")
        try:
            self.redmine("start", self.source)
            self.redmine("lan", self.source, "--auto", "--interface", interface, "--enable")
            self.redmine("restart", self.source, success=False, expected_error=password_error)
            failed = self.status(self.source)
            require(any(message in failed.get("startupFailure", "") for message in password_error)
                    and not failed.get("activeLANURL"),
                    "Restart did not report the initial password")
        finally:
            self.redmine("lan", self.source, "--off")
            self.redmine("stop", self.source)
        print("PASS fresh installation rejects LAN on stopped enable and startup with the initial password", flush=True)

    def upgrade_lan(self, previous_cli, address, verify_auto=False):
        current_cli = self.cli
        previous_cli = previous_cli.resolve(strict=True)
        require(previous_cli != current_cli, "The upgrade requires two distinct CLI binaries")
        require(unused_ports(1, address), "The Mac's LAN IPv4 must be available for listening")
        ports = unused_ports(3)
        self.cli = previous_cli
        migrated_port = None
        try:
            self.lws("init", "--shared-root", self.shared)
            self.make_backup(ports)
            self.redmine("import", self.target, "--from", self.folder, *self.install, timeout=3700)
            original = self.status(self.target)
            require(original["installationStage"] == "complete" and original.get("lan") is None
                    and not original["agentInstalled"] and not original["agentLoaded"]
                    and not original.get("supervisorPID") and not original["services"],
                    "The previous release import must finish stopped, with LAN and LaunchAgent disabled")
            print("PASS previous release import: complete=true, stopped=true, LAN=false, LaunchAgent=false", flush=True)
            self.start(self.target)
            before = self.user_hashes(self.target)
            if verify_auto:
                self.redmine("stop", self.target)
                migrated_port, = unused_ports(1, address, (*ports, *original["ports"].values()))
                self.redmine("lan", self.target, "--address", address, "--port", migrated_port, "--allow", address)
        finally:
            for site in reversed(self.restart_sites):
                self.redmine("stop", site)

        self.cli = current_cli
        state = self.status(self.target)
        require(state["importedFromBackup"] is True, "The current CLI did not recognize the previous release import")
        print("PASS current CLI: importedFromBackup=true", flush=True)
        lan, = unused_ports(1, address, (*ports, *state["ports"].values()))

        def expect_http(host, port, source, expected):
            connection = http.client.HTTPConnection(host, port, timeout=10, source_address=(source, 0))
            try:
                connection.request("GET", "/login")
                code = connection.getresponse().status
            finally:
                connection.close()
            print(f"HTTP /login: expected={expected}, actual={code}, matched={code == expected}", flush=True)
            require(code == expected, "Unexpected HTTP status")

        try:
            if verify_auto:
                require(state["lanSettings"]["enabled"] and state["lanSettings"]["mode"] == "manual"
                        and state["lan"]["port"] == migrated_port, "5.1.2 manual LAN was not migrated")
                self.redmine("start", self.target)
                expect_http(address, migrated_port, address, 200)
                self.redmine("stop", self.target)
                self.automatic_lan(address, migrated_port)
            for allow, expected in ((address, 200), ("192.0.2.0/24" if not address.startswith("192.0.2.")
                                                     else "198.51.100.0/24", 403)):
                self.redmine("lan", self.target, "--address", address, "--port", lan, "--allow", allow)
                configured = self.status(self.target)
                require(configured.get("lan") == {"address": address, "port": lan, "allowed": [allow]}
                        and not configured["databaseConnected"] and not configured["services"],
                        "LAN configuration did not persist with Redmine stopped")
                print(f"PASS LAN saved while stopped: true (expected HTTP {expected})", flush=True)
                self.redmine("start", self.target)
                expect_http(address, lan, address, expected)
                self.redmine("stop", self.target)

            self.redmine("lan", self.target, "--off")
            self.redmine("start", self.target)
            running = self.status(self.target)
            require(running.get("lan") is None, "LAN remains enabled")
            expect_http("127.0.0.1", running["ports"]["web"], "127.0.0.1", 200)
            after = self.user_hashes(self.target)
            require(before and before == after, "Per-row user hashes differ")
            print("PASS users: all per-row hashes match=true", flush=True)
        finally:
            try:
                self.redmine("stop", self.target)
                self.redmine("lan", self.target, "--off")
            finally:
                self.redmine("stop", self.target)
        stopped = self.status(self.target)
        require(stopped.get("lan") is None and not stopped.get("supervisorPID") and not stopped["services"]
                and not stopped["agentInstalled"] and not stopped["agentLoaded"],
                "The upgraded site was not left stopped with LAN and LaunchAgent disabled")
        print("PASS cleanup: stopped=true, LAN=false, LaunchAgent=false", flush=True)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--gem-cache", type=Path)
    parser.add_argument("--upgrade-from", type=Path, help="CLI from the 5.1.1 app, or 5.1.2 with --lan-auto")
    parser.add_argument("--lan-address", type=ipaddress.IPv4Address, help="LAN IPv4 of this Mac")
    parser.add_argument("--lan-auto", action="store_true", help="Verify automatic LAN and migration from 5.1.2")
    options = parser.parse_args()
    if options.upgrade_from or options.lan_address or options.lan_auto:
        address = options.lan_address
        if (not options.upgrade_from or not address or address.is_loopback or address.is_unspecified
                or address.is_multicast or address.is_reserved or not options.archive):
            parser.error("Upgrade verification requires --upgrade-from, a LAN IPv4 and --archive")
        ImportTest(options).upgrade_lan(options.upgrade_from, str(address), options.lan_auto)
    else:
        ImportTest(options).execute()


if __name__ == "__main__":
    main()
