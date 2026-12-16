from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]


class DatabaseAccessTests(unittest.TestCase):
    def test_local_client_and_server_entry_points(self):
        # Inventory low-level access across all Swift targets. Any new caller must
        # be checked here, even when it is introduced outside LocalWebCore.
        calls = set()
        binaries = set()
        for source in (ROOT / "Sources").rglob("*.swift"):
            method = None
            for line in source.read_text().splitlines():
                declaration = re.match(r"(?:    )?(?:private |public |static )*func (\w+)", line)
                if declaration:
                    method = declaration[1]
                for binary in re.findall(r'bin/(mariadb(?:d|-dump|-install-db)?|wp)"', line):
                    binaries.add((source.name, binary))
                if re.search(r"\.client\b|bin/mariadb-dump|spawn\(.*bin/mariadbd", line):
                    calls.add((source.name, method))
                    if ".client" in line and source.name == "Database.swift" and method != "verifiedDatadir":
                        self.assertIn("checkedClient(settings.client", line)
        self.assertEqual(calls, {
            ("Database.swift", "verifiedDatadir"), ("Database.swift", "connect"),
            ("DatabaseAdmin.swift", "freezeManagedWritesForShutdown"),
            ("Database.swift", "dump"), ("Database.swift", "replace"),
            ("Database.swift", "deleteWithRecovery"), ("LocalStack.swift", "startDatabase"),
            ("RedmineInstall.swift", "query"), ("RedmineServices.swift", "startRedmineDB"),
            ("RedmineBackup.swift", "withRedmineReadLock"), ("RedmineBackup.swift", "redmineBackupDump"),
            ("RedmineRestore.swift", "redmineSQLSandboxArguments"), ("RedmineRestore.swift", "importRedmineSQL"),
            ("SiteBackupRedmine.swift", "captureFullRedmine"),
        })

        self.assertEqual(binaries, {
            ("Model.swift", "mariadb"), ("Database.swift", "mariadb-dump"),
            ("Database.swift", "mariadb-install-db"), ("LocalStack.swift", "mariadbd"),
            ("SoftwareCheck.swift", "mariadbd"), ("WordPressInstaller.swift", "wp"),
            ("RedmineConfiguration.swift", "mariadbd"), ("RedmineInstall.swift", "mariadb-install-db"),
            ("RedmineServices.swift", "mariadbd"), ("RedmineBackup.swift", "mariadb-dump"),
            ("SiteBackupRedmine.swift", "mariadb-dump"),
        })

        core = ROOT / "Sources/LocalWebCore"
        freeze = (core / "DatabaseAdmin.swift").read_text().split("    func freezeManagedWritesForShutdown()", 1)[1].split("\n    }\n", 1)[0]
        self.assertIn("let generation = context.target.process", freeze)
        self.assertRegex(freeze, r"withDatabaseSocketPin\(context\.target\.socket, process: generation\) \{ pin in")
        self.assertIn(r'"--no-defaults", "--protocol=socket", "--socket=\(pin.path)"', freeze)
        self.assertIn('"--skip-reconnect"', freeze)
        self.assertNotIn('"--host', freeze)
        self.assertNotIn('"--port', freeze)
        database = (core / "Database.swift").read_text()
        self.assertEqual(database.count("command(settings.client,"), 1)
        self.assertIn('input: "SELECT @@datadir;"', database)
        self.assertRegex(database, r"try verifiedDatadir\(\)\s+return command\(executable,")
        self.assertIn("try checkedClient(utility,", database)
        self.assertRegex((core / "LocalStack.swift").read_text(),
                         r"(?s)func startDatabase\(.*?verifiedDatadir\(allowStopped: true\).*?try spawn\(")
        wordpress = (core / "WordPressInstaller.swift").read_text().split("    func run(", 1)[1]
        self.assertLess(wordpress.index("verifiedDatadir("), wordpress.index("return command(php,"))

        # Redmine uses a separate socket, process record and schema owner marker.
        def redmine_source(name):
            return (core / f"Redmine{name}.swift").read_text()

        for source in ("Install", "Backup", "Restore"):
            text = redmine_source(source)
            for client in re.finditer(r'context\.settings\.client|bin/mariadb-dump', text):
                self.assertIn(r'"--protocol=socket", "--socket=\(context.databaseSocket.path)"',
                              text[client.end():client.end() + 450])

        install = redmine_source("Install")
        self.assertIn("record.dataDirectory == directory", install)
        self.assertIn('fields[1] == context.databaseSocket.path', install)
        self.assertRegex(install, r"(?s)func ownsSchema\(socket: URL\? = nil\).*?guard connected\(socket: socket\).*?query\([^\n]+socket: socket\)")
        self.assertRegex(redmine_source("Services"),
                         r"(?s)func startRedmineDB\(.*?FolderIdentity\(files.data\).*?hasRedmineMarker.*?try spawn\(")
        self.assertRegex(redmine_source("Backup"),
                         r"(?s)func withRedmineReadLock.*?guard .*?ownsSchema\(\).*?client.executableURL")
        self.assertIn('withRedmineReadLock(config, termination: termination)', redmine_source("Backup"))
        dump = redmine_source("Backup").split("private func redmineBackupDump(", 1)[1].split("\n}", 1)[0]
        self.assertEqual(dump.count("command("), 1)
        self.assertIn('sql == nil ? ["--no-defaults", "--version"] : [', dump)
        self.assertIn("outputFile: sql", dump)
        restore = redmine_source("Restore")
        sandbox_probe = restore.split("func redmineSQLSandboxArguments(", 1)[1].split("\n}", 1)[0]
        self.assertEqual(sandbox_probe.count("command("), 1)
        self.assertIn('command(settings.client, ["--no-defaults", "--help"], timeout: 5, captureErrors: false)', sandbox_probe)
        self.assertRegex(restore, r"(?s)try startRedmineDB\(.*?try db.provision\(.*?try importRedmineSQL\(.*?guard db.ownsSchema\(\)")
        self.assertIn('"--local-infile=0"', restore)

    def test_service_signals_recheck_the_full_process_identity(self):
        # Signal zero only probes liveness. All other sends across Swift and C
        # must pass through the same last-moment comparison in signalOwned.
        sources = ROOT / "Sources"
        sends = []
        for path in sources.rglob("*"):
            if path.suffix not in {".swift", ".c", ".h"}:
                continue
            text = path.read_text()
            self.assertNotRegex(text, r"\b(?:killpg|pthread_kill)\s*\(|\.(?:terminate|interrupt)\s*\(\s*\)")
            for call in re.finditer(r"\bkill\s*\(([^;]+?),\s*([^)]*)\)", text):
                if call[2].strip() != "0":
                    sends.append((path.name, call[0]))
        self.assertEqual(sends, [("Execution.swift", "kill(process.pid, signal)")])
        execution = (sources / "LocalWebCore/Execution.swift").read_text()
        self.assertRegex(execution, r"func signalOwned\([^{]+\{\s*identity\(process.pid\) == process && kill\(process.pid, signal\) == 0\s*\}")
