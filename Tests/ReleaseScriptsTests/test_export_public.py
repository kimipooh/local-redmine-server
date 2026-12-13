import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unicodedata
import unittest
import zlib
from unittest.mock import patch


SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
sys.path.insert(0, str(SCRIPTS))
import export_public


class PublicExportTests(unittest.TestCase):
    public_guides = {
        f"docs/{language}/{topic}.md"
        for language in ("en", "ja")
        for topic in ("quick-start", "setup", "sites", "cms", "wordpress", "mamp-migration", "data-and-sync", "development")
    }
    public_files = {
        ".gitignore", "Package.swift", "README.md", "README.ja.md", "CHANGELOG.md", "LICENSE",
        "Sources/Demo.swift", "Tests/Demo.swift", "docs/guide.md",
        "scripts/export-public.sh", "scripts/export_public.py", "scripts/release_metadata.py",
        "scripts/public-files.txt",
    } | public_guides

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "source"
        self.destination = self.root / "public"
        self.env = os.environ.copy()
        for name in ("LOCALREDMINE_SHARED_ROOT", "LOCALREDMINE_SYNC_ROOT"):
            self.env.pop(name, None)

        for name in ("Sources", "Tests", "scripts", "docs", "config"):
            (self.source / name).mkdir(parents=True, exist_ok=True)
        for name in ("Package.swift", "README.md", "README.ja.md", "CHANGELOG.md", "LICENSE", ".gitignore",
                     "config/sparkle-public-ed-key.txt", "Sources/Demo.swift",
                     "Tests/Demo.swift", "docs/guide.md"):
            self.write(name, "Public sample: admin@example.com, user@mail.example.invalid, php@8.3\n")
        for name in self.public_guides:
            self.write(name, "# Public guide\n")
        for name in ("export-public.sh", "export_public.py", "release_metadata.py"):
            shutil.copy2(SCRIPTS / name, self.source / "scripts")
        self.write_manifest(self.public_files)

    def write(self, name, content):
        path = self.source / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")

    def write_manifest(self, paths):
        self.write(export_public.MANIFEST, "# Public paths\n\n" + "\n".join(sorted(paths)) + "\n")

    def export(self, destination=None):
        return subprocess.run([self.source / "scripts/export-public.sh", destination or self.destination],
                              env=self.env, capture_output=True, text=True, check=False)

    def test_copies_only_allowed_files_and_preserves_executable(self):
        for name in ("private.txt", "docs/unlisted-guide.md", "." + "codex/task-local.md", "." + "claude/settings.json",
                     "docs/task-local.md", "docs/keep.zip", "docs/debug.log",
                     "Tests/fixture.sql.gz", "Sources/.env.local", "Sources/.envrc",
                     "Sources/.build/debug/generated", "scripts/__pycache__/exports.pyc",
                     "config/other.txt", "docs/stage9-example.md", "docs/stage10-example.md",
                     "docs/development.md", "docs/setup-new-mac.md", "docs/stage11-example.md",
                     "docs/stage12-example.md", "docs/STAGE5-private.md",
                     "scripts/release.sh", "scripts/sign-release.swift",
                     "Tests/ReleaseScriptsTests/test_shared_release.py"):
            self.write(name, "local only")

        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("定義済みパターンの検出 0 件", result.stdout)
        selected, unlisted = result.stdout.split("採用ファイル一覧（相対パス、JSON）\n")[1].split(
            "マニフェスト外のファイル一覧（ソースからの相対パス、JSON）\n"
        )
        manifest = json.loads(selected)
        self.assertEqual(manifest, sorted(str(path.relative_to(self.destination))
                                          for path in self.destination.rglob("*") if path.is_file()))
        self.assertEqual({str(path.relative_to(self.destination))
                          for path in self.destination.rglob("*") if path.is_file()},
                         self.public_files)
        self.assertEqual(json.loads(unlisted), sorted(
            path.relative_to(self.source).as_posix() for path in self.source.rglob("*")
            if path.is_file() and path.relative_to(self.source).as_posix() not in self.public_files
        ))
        self.assertTrue(os.access(self.destination / "scripts/export-public.sh", os.X_OK))
        retry = self.export()
        self.assertNotEqual(retry.returncode, 0)
        self.assertTrue((self.destination / "README.md").is_file())

    def test_excludes_paths_regardless_of_case_and_unicode_normalization(self):
        exclusion = "docs/Café.md"
        nfd_path = unicodedata.normalize("NFD", exclusion.lower())
        case_variant = "Tests/ReleaseScriptsTests/test_SHARED_release.py"
        for name in (nfd_path, case_variant):
            self.write(name, "local only")

        with patch.object(export_public, "SOURCE", self.source), patch.object(
            export_public, "EXCLUDED_PATHS", export_public.EXCLUDED_PATHS | {exclusion}
        ):
            for name in (nfd_path, case_variant):
                with self.subTest(name=name):
                    self.write_manifest(self.public_files | {name})
                    with self.assertRaisesRegex(ValueError, "除外対象"):
                        export_public.candidates()

    def test_refuses_excluded_manifest_entries(self):
        names = ("htdocs/site/index.php", "DB-DUMPS/site/generation.json",
                         "deleted-site-generations/site/generation.json",
                         "config/sites.json", "site/wp-config.php", "site/wp-config-local.php",
                         "config/Credentials.json", "site/.env.production", "site/dump.SQL",
                         "site/dump.sql.gz", "config/signing.key", "config/private.pem",
                         "config/signing.ppk", "config/signing.p12", "config/signing.pfx",
                         "config/id_ed25519")
        paths = [f"docs/{name}" for name in (*names, "STAGE5-private.md", "HANDOFF.md")]
        paths += ["scripts/release.sh", "config/sparkle-public-ed-key.txt",
                  "releases/stable.zip.sha256", "releases/tests/verify.zip", "releases/tests/verify.zip.sha256"]
        for path in paths:
            with self.subTest(path=path):
                self.write(path, "Synthetic site data")
                self.write_manifest(self.public_files | {path})
                result = self.export()
                self.assertEqual(result.returncode, 1)
                self.assertIn("除外対象", result.stderr)
                self.assertFalse(self.destination.exists())

    def test_checks_names_as_well_as_contents(self):
        name = "docs/sample@" + "test.invalid.md"
        self.write(name, "sample")
        self.write_manifest(self.public_files | {name})
        self.assertNotEqual(self.export().returncode, 0)
        self.assertFalse(self.destination.exists())

    def test_allows_root_anchored_rules_for_local_tool_directories(self):
        rules = "".join(f"/{name}/\n" for name in export_public.INTERNAL_NAMES)
        self.write(".gitignore", rules)
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.destination / ".gitignore").read_text(), rules)

        self.write(".gitignore", rules + f"/{export_public.INTERNAL_NAMES[0]}/settings.json\n")
        result = self.export(self.root / "invalid")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stderr.splitlines(), [".gitignore:3"])

    def test_refuses_missing_manifest_entry(self):
        (self.source / "LICENSE").unlink()
        result = self.export()
        self.assertEqual(result.returncode, 1)
        self.assertIn("LICENSE", result.stderr)
        self.assertFalse(self.destination.exists())

    def test_refuses_directories_and_invalid_paths(self):
        for name in ("docs", "docs/*.md", "../outside.md", "/outside.md", "docs//guide.md"):
            with self.subTest(name=name):
                self.write_manifest(self.public_files | {name})
                self.assertEqual(self.export().returncode, 1)
                self.assertFalse(self.destination.exists())

    def test_reports_only_file_names_and_line_numbers(self):
        samples = ["/" + "Users/sample/data", "/" + "home/sample/token", "My" + " Drive",
                   "マイ" + "ドライブ", "gdrive" + "-sample", "." + "codex/task.md",
                   "." + "claude/settings.json", "-----BEGIN OPENSSH PRIVATE" + " KEY-----",
                   "PuTTY-User-Key-File" + "-3: ssh-ed25519", "user@" + "test.invalid"]
        self.write("docs/guide.md", "Public sample\n" + "\n".join(samples))
        result = self.export()
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr.splitlines(),
                         [f"docs/guide.md:{number}" for number in range(2, len(samples) + 2)])
        self.assertFalse(self.destination.exists())

    def test_only_exact_shared_directory_is_public(self):
        self.write("docs/guide.md", 'Use `/Users/Shared` or "/Users/Shared"')
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        for suffix in ("someone/data", "SharedUser/data", "Shared-name", "shared/data", "Shared/../someone"):
            self.assertTrue(export_public.sensitive("/" + "Users/" + suffix), suffix)
        self.assertTrue(export_public.sensitive("/" + "Users/Shared " + "user@" + "test.invalid"))

    def test_png_checks_metadata_but_skips_pixels(self):
        def chunk(kind, data):
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

        sample = b"user@" + b"test.invalid"
        header = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", len(sample), 1, 8, 0, 0, 0, 0))
        pixels = chunk(b"IDAT", zlib.compress(b"\0" + sample, 0)) + chunk(b"IEND", b"")
        name = "docs/test.png"
        path = self.source / name
        self.write_manifest(self.public_files | {name})
        path.write_bytes(header + chunk(b"iTXt", b"Title\0\0\0\0\0Example") + pixels)
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        for data in (chunk(b"tEXt", b"Title\0" + sample), chunk(b"eXIf", sample),
                     chunk(b"iTXt", b"Title\0\0\0\0\0" + sample),
                     chunk(b"iTXt", b"Title\0\1\0\0\0" + zlib.compress(sample)),
                     chunk(b"zTXt", b"Title\0\0" + zlib.compress(sample)),
                     chunk(b"zTXt", b"Title\0\0invalid"), b"truncated"):
            with self.subTest(kind=data[4:8]):
                path.write_bytes(header + data + pixels)
                result = self.export(self.root / "invalid")
                self.assertEqual(result.returncode, 1)
                self.assertIn(name, result.stderr)
                self.assertNotIn(sample.decode(), result.stderr)

    def test_refuses_source_data_folders_and_sync_destinations(self):
        data = self.root / "data"
        (data / "htdocs").mkdir(parents=True)
        (data / "sites.json").write_text("[]")
        alias = self.root / "data-alias"
        alias.symlink_to(data, target_is_directory=True)
        self.env["LOCALREDMINE_SHARED_ROOT"] = str(self.root / "uninitialized")
        self.env["LOCALREDMINE_SYNC_ROOT"] = str(self.root / "custom-sync")
        for path in (self.source / "child", data / "child", alias / "child",
                     self.root / "uninitialized" / "child", self.root / "custom-sync" / "child",
                     self.root / "Library" / "CloudStorage" / "provider" / "child",
                     self.root / "Library" / "Mobile Documents" / "provider" / "child",
                     self.root / ("My" + " Drive") / "child",
                     self.root / ("gdrive" + "-mirror") / "child"):
            with self.subTest(path=path.name):
                result = self.export(path)
                self.assertEqual(result.returncode, 1)
                self.assertIn("外に指定", result.stderr)
                self.assertFalse(path.exists())

    def test_refuses_symlinks_in_public_tree(self):
        external = self.root / "private"
        external.write_text("outside source")
        (self.source / "docs/linked.md").symlink_to(external)
        (self.source / "docs/linked-dir").symlink_to(self.root, target_is_directory=True)
        for entry, rejected in (("docs/linked.md", "docs/linked.md"),
                                ("docs/linked-dir/private", "docs/linked-dir")):
            with self.subTest(entry=entry):
                self.write_manifest(self.public_files | {entry})
                result = self.export()
                self.assertEqual(result.returncode, 1)
                self.assertIn(rejected, result.stderr)
                self.assertFalse(self.destination.exists())
