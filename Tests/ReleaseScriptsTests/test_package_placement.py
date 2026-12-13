import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import release_metadata as release


class PackagePlacementTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.releases = self.root / "releases"
        self.dist = self.root / "build/dist"
        self.dist.mkdir(parents=True)
        environment = patch.dict(os.environ, LOCALREDMINE_RELEASE_ROOT=str(self.releases),
                                 LOCALREDMINE_BUILD_REVISION="",
                                 LOCALREDMINE_BUILD_ROOT=str(self.dist.parent))
        environment.start()
        self.addCleanup(environment.stop)
        self.stable = release.source_tag(None)
        self.verify = release.source_tag("2")

    def make_zip(self, tag, revision=None):
        metadata = release.describe(tag, revision)
        source = self.dist / metadata["archive"]
        plist = {"LRSReleaseTag": tag, "CFBundleVersion": metadata["build"]}
        with zipfile.ZipFile(source, "w") as package:
            package.writestr("Local Redmine Server.app/Contents/Info.plist", plistlib.dumps(plist))
        return source

    def place(self, tag, source):
        return release.place_package(tag, source, hashlib.sha256(source.read_bytes()).hexdigest())

    def test_channels_and_checksums(self):
        for tag, directory, other in ((self.stable, self.releases, self.releases / "tests"),
                                      (self.verify, self.releases / "tests", self.releases)):
            with self.subTest(tag=tag):
                source = self.make_zip(tag)
                archive = self.place(tag, source)
                self.assertEqual(archive, directory / source.name)
                self.assertEqual(archive.read_bytes(), source.read_bytes())
                checksum = directory / (source.name + ".sha256")
                digest = hashlib.sha256(source.read_bytes()).hexdigest()
                self.assertEqual(checksum.read_bytes(), f"{digest}  {source.name}\n".encode())
                subprocess.run(["shasum", "-a", "256", "-c", checksum.name], cwd=directory,
                               check=True, capture_output=True)
                for name in (source.name, checksum.name):
                    self.assertFalse((other / name).exists())

    def test_mismatched_channel_is_rejected(self):
        for tag, wrong in ((self.stable, self.verify), (self.verify, self.stable)):
            with self.subTest(tag=tag), self.assertRaisesRegex(ValueError, "ZIP の名前"):
                self.place(tag, self.make_zip(wrong))
        self.assertFalse(self.releases.exists())

    def test_renamed_zip_is_rejected_even_with_matching_build_number(self):
        for tag, wrong, directory in ((self.stable, self.verify, self.releases),
                                      (self.verify, self.stable, self.releases / "tests")):
            with self.subTest(tag=tag):
                source = self.make_zip(wrong, "2" if wrong == self.stable else None)
                renamed = source.rename(self.dist / release.describe(tag)["archive"])
                revision = "2" if tag == self.stable else ""
                with patch.dict(os.environ, LOCALREDMINE_BUILD_REVISION=revision):
                    with self.assertRaisesRegex(ValueError, "Info.plist"):
                        self.place(tag, renamed)
                self.assertEqual(list(directory.iterdir()), [])
                renamed.unlink()

    def test_stable_revision_must_match(self):
        source = self.make_zip(self.stable, "8")
        with self.assertRaisesRegex(ValueError, "Info.plist"):
            self.place(self.stable, source)
        self.assertEqual(list(self.releases.iterdir()), [])
        with patch.dict(os.environ, LOCALREDMINE_BUILD_REVISION="8"):
            self.assertEqual(self.place(self.stable, source), self.releases / source.name)

    def test_changed_dist_zip_with_same_tag_and_build_is_rejected(self):
        source = self.make_zip(self.verify)
        expected = hashlib.sha256(source.read_bytes()).hexdigest()
        with zipfile.ZipFile(source, "a") as package:
            package.writestr("other", b"changed")
        with self.assertRaisesRegex(ValueError, "検証済み"):
            release.place_package(self.verify, source, expected)
        self.assertEqual(list((self.releases / "tests").iterdir()), [])

    def test_preflight_and_placement_refuse_either_existing_file(self):
        for tag in (self.stable, self.verify):
            source = self.make_zip(tag)
            for path in release.package_paths(tag):
                with self.subTest(path=path):
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(b"previous")
                    with self.assertRaises(FileExistsError):
                        release.package_paths(tag)
                    with self.assertRaises(FileExistsError):
                        self.place(tag, source)
                    self.assertEqual(path.read_bytes(), b"previous")
                    self.assertTrue(source.exists())
                    path.unlink()

    def test_package_script_checks_destination_before_build(self):
        # Use a disposable source tree so a regression cannot invoke SwiftPM.
        project = self.root / "source"
        scripts = project / "scripts"
        scripts.mkdir(parents=True)
        for name in ("package-app.sh", "build-root.sh", "release_metadata.py"):
            shutil.copy2(ROOT / "scripts" / name, scripts)
        shutil.copy2(ROOT / "Package.swift", project)
        core = project / "Sources/LocalWebCore"
        core.mkdir(parents=True)
        (core / "LocalStack.swift").write_text(f'public static let version = "{self.stable}"')
        stub = scripts / "swiftpm.sh"
        stub.write_text("#!/bin/bash\nexit 99\n")
        stub.chmod(0o700)
        for tag, args in ((self.stable, ["--channel", "stable"]),
                          (self.verify, ["--channel", "verify", "--verify-number", "2"])):
            for path in release.package_paths(tag):
                with self.subTest(path=path):
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.touch()
                    result = subprocess.run([scripts / "package-app.sh", *args], capture_output=True, text=True)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn(str(path), result.stderr)
                    path.unlink()

    def test_racing_file_survives_and_no_partial_pair_remains(self):
        rename = release.rename_exclusive
        source = self.make_zip(self.verify)
        original = source.read_bytes()
        for collision in release.package_paths(self.verify):
            def compete(staged, target):
                if target == collision:
                    target.write_bytes(b"other")
                rename(staged, target)

            with self.subTest(path=collision), patch.object(release, "rename_exclusive", compete):
                with self.assertRaises(FileExistsError):
                    self.place(self.verify, source)
                self.assertEqual(list(collision.parent.iterdir()), [collision])
                self.assertEqual(collision.read_bytes(), b"other")
                self.assertEqual(source.read_bytes(), original)
                collision.unlink()

    def test_interrupt_during_checksum_placement_rolls_back_zip(self):
        source = self.make_zip(self.stable)
        original = source.read_bytes()
        archive, checksum = release.package_paths(self.stable)
        rename = release.rename_exclusive

        def interrupt(staged, target):
            if target == checksum:
                self.assertEqual(archive.read_bytes(), original)
                raise KeyboardInterrupt
            rename(staged, target)

        with patch.object(release, "rename_exclusive", interrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.place(self.stable, source)
        self.assertEqual(list(self.releases.iterdir()), [])
        self.assertEqual(source.read_bytes(), original)

    def test_corrupt_copy_is_discarded(self):
        source = self.make_zip(self.stable)
        original = source.read_bytes()
        with patch.object(shutil, "copyfile", lambda src, dst: dst.write_bytes(b"bad")):
            with self.assertRaisesRegex(ValueError, "コピー先"):
                self.place(self.stable, source)
        self.assertEqual(list(self.releases.iterdir()), [])
        self.assertEqual(source.read_bytes(), original)

    def test_case_variant_of_source_is_rejected(self):
        project = self.root / "Project"
        project.mkdir()
        alias = self.root / "project"
        if not alias.exists():
            self.skipTest("Case-sensitive temporary volume")
        self.assertTrue(alias.samefile(project))
        shutil.copy2(ROOT / "Package.swift", project)
        (project / "outside").symlink_to(self.dist, target_is_directory=True)
        with patch.object(release, "SOURCE", project):
            for root in (alias, alias / "releases/tests", alias / "outside/releases"):
                with self.subTest(root=root), patch.dict(os.environ, LOCALREDMINE_RELEASE_ROOT=str(root)):
                    with self.assertRaisesRegex(ValueError, "ソースの外"):
                        release.package_paths(self.stable)

    def test_tests_directory_cannot_alias_official_directory(self):
        self.releases.mkdir()
        (self.releases / "tests").symlink_to(self.releases, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.place(self.verify, self.make_zip(self.verify))
        self.assertEqual(list(self.releases.iterdir()), [self.releases / "tests"])
