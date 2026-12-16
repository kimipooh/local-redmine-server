import fcntl
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


def load(name):
    path = Path(__file__).resolve().parents[2] / "scripts" / (name + ".py")
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


single = load("migrate-wordpress-single")
multi = load("migrate-wordpress-multisite")
verify = load("verify-stage2")


class MigrationRegistrationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.shared = self.root / "shared"
        self.site = self.shared / "htdocs/group/blog"
        self.decoy = self.shared / "htdocs/demo"
        self.job = self.root / "migration/mamp-test"
        for path in [self.site, self.decoy, self.root / "config", self.root / "backups", self.job / "original"]:
            path.mkdir(parents=True)
        self.config = "<?php\n" + "\n".join(
            f"define('DB_{key}', '{value}');" for key, value in
            [("NAME", "blog"), ("USER", "user"), ("PASSWORD", "old-fixture"), ("HOST", "localhost")])
        for folder in [self.site, self.decoy]:
            (folder / "wp-config.php").write_text(self.config)
        (self.root / "config/local.json").write_text(json.dumps(dict(sharedRoot=self.shared.as_uri(),
                                                                    brewPrefix=self.root.as_uri(), sitePort=28080)))
        (self.job / "original/blog.sql").write_text("fixture")
        (self.job / "original/SHA256SUMS").write_text("0" * 64 + "  blog.sql\n")
        self.row = dict(id="demo", path="group/blog", database="blog", kind="wordpress", php="8.3")
        self.rows([self.row])

    def rows(self, rows):
        (self.shared / "sites.json").write_text(json.dumps(rows))

    def configure(self):
        with patch.object(single, "SITE", "demo"), patch.object(single, "php_cli"), patch.object(single, "run"):
            single.migrate(self.root, self.shared, self.job, "configure")

    def test_uses_registered_custom_path_without_touching_id_folder(self):
        self.configure()
        self.configure()
        self.assertEqual((self.decoy / "wp-config.php").read_text(), self.config)
        self.assertIn(single.DB_CONFIG, (self.site / "wp-config.php").read_text())
        self.assertEqual((self.root / "backups/demo-wp-config.php").read_text(), self.config)

    def test_refused_datadir_does_not_launch_migration_client(self):
        with patch.object(single, "cli_path", return_value="/usr/bin/false"), \
                patch.object(single, "php_cli", return_value="/usr/bin/true"), patch.object(single, "run") as client:
            with self.assertRaisesRegex(RuntimeError, "MariaDB"):
                single.wp(self.root, self.site, "8.3", "option", "get", "home")
            client.assert_not_called()

        migration = multi.Migration.__new__(multi.Migration)
        migration.home, migration.cli, migration.brew = self.root, "/usr/bin/false", self.root
        migration.id, migration.database = "demo", "blog"
        migration.php, migration.site_dir = "/usr/bin/true", self.site
        migration.source, migration.path = "localhost", "/blog/"
        (self.root / "config/accounts.json").write_text(json.dumps({"sites": {"demo": "fixture"}}))
        with patch.object(multi.single, "run") as client:
            with self.assertRaisesRegex(RuntimeError, "MariaDB"):
                migration.query("SELECT 1;")
            with self.assertRaisesRegex(RuntimeError, "MariaDB"):
                migration.wp("option", "get", "home")
            client.assert_not_called()

    def test_mismatch_aborts_before_any_write(self):
        for rows in [[self.row, self.row], [], [dict(self.row, kind="php")], [dict(self.row, path="../outside")],
                     [dict(self.row, database="other")], [dict(self.row, multisiteDomain="localhost:28080")],
                     [self.row, dict(self.row, id="other", path="group")]]:
            with self.subTest(rows=rows):
                self.rows(rows)
                with self.assertRaises(RuntimeError):
                    self.configure()
                self.assertEqual(list((self.root / "backups").iterdir()), [])
                for folder in [self.site, self.decoy]:
                    self.assertEqual((folder / "wp-config.php").read_text(), self.config)
        self.rows([self.row])
        (self.site / "wp-config.php").write_text(self.config.replace("'blog'", "'mismatch'"))
        with self.assertRaises(RuntimeError):
            self.configure()
        self.assertEqual(list((self.root / "backups").iterdir()), [])

    def test_verify_rejects_foreign_generation_before_creating_work_area(self):
        self.rows([dict(self.row, path="demo")])
        dumps = self.shared / "db-dumps/demo"
        dumps.mkdir(parents=True)
        check = dumps / "first.json"
        for site, database in [("other", "blog"), ("demo", "other")]:
            check.write_text(json.dumps(dict(id="first", site=site, database=database, complete=True)))
            with patch.multiple(verify, SITE="demo", HOME=self.root, SHARED=self.shared), patch.object(Path, "home") as home:
                with self.assertRaisesRegex(RuntimeError, "初回世代と登録"):
                    verify.Verification()
                home.assert_not_called()

    def test_verify_rejects_fixed_or_commented_connection_before_copy(self):
        self.rows([dict(self.row, path="demo")])
        dumps = self.shared / "db-dumps/demo"
        dumps.mkdir(parents=True)
        (dumps / "first.json").write_text(json.dumps(dict(id="first", site="demo", database="blog", complete=True)))
        (dumps / "first.sql.gz").touch()
        for source in [self.config, self.config + "\n/*\n" + single.DB_CONFIG + "\n*/",
                       self.config + "\n" + single.DB_CONFIG]:
            (self.decoy / "wp-config.php").write_text(source)
            with patch.multiple(verify, SITE="demo", HOME=self.root, SHARED=self.shared), patch.object(Path, "home") as home:
                with self.assertRaisesRegex(RuntimeError, "DB 接続先"):
                    verify.Verification()
                home.assert_not_called()

    def test_verify_rejects_effective_database_or_socket_before_first_wp_write(self):
        check = verify.Verification.__new__(verify.Verification)
        check.a, check.site, check.series, check.definition = self.root, self.site, "8.3", self.row
        socket = str(self.root / "run/mariadb.sock")
        for target in [["other", socket], ["blog", "/different.sock"], ["blog", "remote"], None]:
            with patch.object(check, "cli"), patch.object(verify.migration, "wp", return_value=json.dumps(target)) as probe, \
                    patch.object(check, "wordpress") as write, patch.object(verify, "http") as http:
                with self.assertRaisesRegex(RuntimeError, "実効 DB"):
                    check.mac_a()
                self.assertEqual(probe.call_args.args[-3:], ("localredmine-db-target", "blog", socket))
                write.assert_not_called()
                http.assert_not_called()

    def test_migration_checks_effective_target_before_search_replace(self):
        self.configure()
        (self.root / "config/db-demo.php").write_text("<?php\nreturn [\n'database' => 'blog',\n];")
        with patch.object(single, "SITE", "demo"), patch.object(single, "wp", return_value='["blog","remote"]') as wp:
            with self.assertRaisesRegex(RuntimeError, "実効 DB"):
                single.migrate(self.root, self.shared, self.job, "check")
        self.assertEqual([call.args[-3] for call in wp.call_args_list], ["localredmine-db-target"])
        self.assertFalse(list(self.job.glob("wp-search-replace-*")))

    def test_db_dropin_blocks_configure_check_and_verification_before_start(self):
        dropin = self.site / "wp-content/db.php"
        dropin.parent.mkdir()
        check = verify.Verification.__new__(verify.Verification)
        check.a, check.site = self.root, self.site
        for kind in ["file", "dangling symlink"]:
            with self.subTest(kind=kind):
                if kind == "file":
                    dropin.touch()
                else:
                    dropin.symlink_to("missing.php")
                with patch.object(single, "SITE", "demo"), patch.object(single, "wp") as wp:
                    for phase in ["configure", "check"]:
                        with self.assertRaisesRegex(RuntimeError, "db.php"):
                            single.migrate(self.root, self.shared, self.job, phase)
                    wp.assert_not_called()
                self.assertEqual((self.site / "wp-config.php").read_text(), self.config)
                self.assertEqual(list((self.root / "backups").iterdir()), [])
                with patch.object(check, "cli") as cli, patch.object(check, "wordpress") as write:
                    with self.assertRaisesRegex(RuntimeError, "db.php"):
                        check.mac_a()
                    cli.assert_not_called()
                    write.assert_not_called()
                dropin.unlink()

    def install_wp_probe_fixture(self):
        # Small local fixture sufficient for WP-CLI's version and config loader.
        (self.root / "run").mkdir()
        (self.root / "run/mariadb.sock").touch()
        (self.root / "mariadb").mkdir()
        (self.site / "wp-includes").mkdir()
        (self.site / "wp-includes/version.php").write_text("<?php $wp_version = '6.8';")
        (self.site / "wp-load.php").touch()
        (self.site / "wp-settings.php").write_text("""<?php
            if (!defined('SHORTINIT') || !SHORTINIT) exit(91);
            define('ARRAY_N', 'ARRAY_N');
            $wpdb = new class {
                function get_row($query, $format) {
                    if ($query !== 'SELECT DATABASE(), @@socket, @@datadir' || $format !== ARRAY_N) exit(92);
                    touch(ABSPATH . 'probe-ran');
                    return json_decode(file_get_contents(ABSPATH . 'db-response.json'));
                }
            };
        """)
        with (self.site / "wp-config.php").open("a") as config:
            config.write("\nrequire_once ABSPATH . 'wp-settings.php';\n")
        (self.root / "bin").mkdir()
        (self.root / "bin/wp").symlink_to(shutil.which("wp"))

    @unittest.skipUnless(shutil.which("wp") and shutil.which("php"), "WP-CLI / PHP が必要")
    def test_wp_cli_checks_constants_before_loading_wpdb_and_checks_query_result(self):
        self.configure()
        self.install_wp_probe_fixture()
        socket = str(self.root / "run/mariadb.sock")
        # This fixture emulates wpdb in PHP. The CLI gate is tested separately.
        with patch.object(single, "cli_path", return_value="/usr/bin/true"), patch.object(single, "SITE", "demo"), \
                patch.object(single, "php_cli", return_value=shutil.which("php")):
            marker = self.site / "probe-ran"
            for database, path, response in [("another", socket, None), ("blog", "/other.sock", None),
                                              ("blog", socket, ["other", socket]), ("blog", socket, ["blog", "/wrong"]),
                                              ("blog", socket, ["blog", socket, str(self.root / "mariadb")])]:
                marker.unlink(missing_ok=True)
                (self.root / "config/db-demo.php").write_text(
                    f"<?php return ['database'=>'{database}', 'socket'=>'{path}', 'user'=>'u', 'password'=>'p'];")
                (self.site / "db-response.json").write_text(json.dumps(response))
                if response == ["blog", socket, str(self.root / "mariadb")]:
                    single.require_effective_database(self.root, self.site, "8.3", "blog")
                else:
                    with self.assertRaisesRegex(RuntimeError, "実効 DB"):
                        single.require_effective_database(self.root, self.site, "8.3", "blog")
                self.assertEqual(marker.exists(), response is not None)

    @unittest.skipUnless(shutil.which("wp") and shutil.which("php"), "WP-CLI / PHP が必要")
    def test_wp_cli_replaces_serialized_urls_and_preserves_sibling_paths(self):
        old = "http://localhost/site"
        new = old + "/new"
        inputs = [old, old + "/post", old + "'s-news", f"[本文]({old})。", f"<a href='{old}'>",
                  f"url('{old}')", f"url('{new}')", f"[本文]({new})", old + "2", old + "-other"]
        expected = [new, new + "/post", inputs[2], f"[本文]({new})。", f"<a href='{new}'>", f"url('{new}')", *inputs[6:]]
        script = """
            Phar::loadPhar(realpath($argv[1]), 'wp-cli.phar');
            $base = 'phar://wp-cli.phar/vendor/wp-cli/';
            // WP-CLI 3 uses the command's JSON helper and the hook API inside SearchReplacer.
            foreach (['wp-cli/php/class-wp-cli.php', 'wp-cli/php/class-wp-cli-command.php',
                      'search-replace-command/src/Search_Replace_Command.php'] as $file) {
                if (is_file($base . $file)) { require_once $base . $file; }
            }
            require $base . 'search-replace-command/src/WP_CLI/SearchReplacer.php';
            $values = json_decode(stream_get_contents(STDIN), true);
            $replacer = new WP_CLI\\SearchReplacer($argv[2], $argv[3], false, true, '', chr(1));
            echo $replacer->run(serialize($values));
        """
        result = subprocess.run([shutil.which("php"), "-r", script, shutil.which("wp"), single.url_pattern(old, new), new],
                                input=json.dumps(inputs), text=True, capture_output=True, check=True)
        # Compare PHP's byte lengths as well as the values (including multibyte Markdown).
        serialized = "".join(f'i:{i};s:{len(value.encode())}:"{value}";' for i, value in enumerate(expected))
        self.assertEqual(result.stdout, f"a:{len(expected)}:{{{serialized}}}")

    @unittest.skipUnless(shutil.which("wp") and shutil.which("php"), "WP-CLI / PHP が必要")
    def test_multisite_apply_checks_effective_target_under_write_lock(self):
        migration = multi.Migration.__new__(multi.Migration)
        migration.home, migration.cli, migration.brew = self.root, "/usr/bin/true", self.root
        migration.id, migration.database = "demo", "blog"
        migration.php, migration.site_dir = shutil.which("php"), self.site
        migration.source, migration.domain, migration.path = "localhost", "localhost:28080", "/group/blog/"
        migration.config = self.site / "wp-config.php"
        migration.config.write_text("<?php\n" + single.DB_CONFIG + "\ndefine('MULTISITE', true);")
        self.install_wp_probe_fixture()
        socket = str(self.root / "run/mariadb.sock")
        datadir = str(self.root / "mariadb") + "/"
        alias = self.root / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        alias_socket = str(alias / "run/mariadb.sock")
        run = multi.single.run
        for host, target, success in [
            ("/root-a/run/mariadb.sock", ["blog", socket, datadir], False),
            (socket, ["other", socket, datadir], False),
            (socket, ["blog", "/wrong.sock", datadir], False),
            (socket, ["blog", socket, "/root-a/mariadb/"], False),
            (socket, ["blog", socket, datadir], True),
            (alias_socket, ["blog", alias_socket, str(alias / "mariadb") + "/"], True),
        ]:
            with self.subTest(host=host, target=target):
                migration.record = Path(tempfile.mkdtemp(dir=self.root))
                (migration.record / "search-replace-plan.json").write_text("[[], []]")
                (self.root / "config/db-demo.php").write_text(
                    "<?php return [\n'database' => 'blog',\n" + f"'socket'=>'{host}', 'user'=>'u', 'password'=>'p'];")
                (self.site / "db-response.json").write_text(json.dumps(target))
                writes = []
                probe_lock = None
                flock = fcntl.flock

                def client(args, **opts):
                    nonlocal probe_lock
                    if "status" in args:
                        return '{"services":[]}'
                    with (self.root / ".lock").open("rb") as lock:
                        with self.assertRaises(BlockingIOError):
                            flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    if "search-replace" in args:
                        self.assertEqual(acquire.call_count, probe_lock)
                        probe_lock = None
                        if "--dry-run" not in args:
                            writes.append(args)
                        return "Table\tColumn\tReplacements\tType\n"
                    self.assertIn("localredmine-db-target", args)
                    probe_lock = acquire.call_count
                    return run(args, **opts)

                with patch.object(multi.single, "run", side_effect=client), patch.object(fcntl, "flock", wraps=flock) as acquire, \
                        patch.object(migration, "snapshot", return_value={"sites": []}), patch.object(migration, "configure"):
                    if success:
                        migration.run("apply")
                        self.assertEqual(len(writes), 2)
                    else:
                        with self.assertRaisesRegex(RuntimeError, "実効 DB"):
                            migration.run("apply")
                        self.assertFalse(writes)
                        self.assertFalse((migration.record / "search-replace-applied.json").exists())

    def test_multisite_validates_network_and_dump_before_cli_or_writes(self):
        row = dict(self.row, multisiteDomain="localhost:28080")
        self.rows([row])
        args = SimpleNamespace(home=self.root, record=self.root / "record", cli=self.root / "cli",
                               site="demo", source_domain="localhost", migration=None)
        with patch.object(multi.single, "run", return_value="series\tversion\tcli\n8.3\t8.3\tphp\n") as run:
            with self.assertRaisesRegex(RuntimeError, "種別"):
                multi.Migration(args)
            (self.site / "wp-config.php").write_text(self.config + "\ndefine('MULTISITE', true);\n")
            self.rows([row, row])
            with self.assertRaisesRegex(RuntimeError, "一意"):
                multi.Migration(args)
            self.rows([row])
            args.migration = self.root
            with self.assertRaisesRegex(RuntimeError, "ダンプ一覧"):
                multi.Migration(args)
            run.assert_not_called()
            args.migration = None
            self.assertEqual(multi.Migration(args).site_dir, self.site)
        self.assertFalse(args.record.exists())
        self.assertEqual(list((self.root / "backups").iterdir()), [])
