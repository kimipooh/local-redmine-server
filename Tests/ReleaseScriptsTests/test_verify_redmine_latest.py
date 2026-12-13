import importlib.util
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


script = Path(__file__).resolve().parents[2] / "scripts/verify-redmine-latest.py"
spec = importlib.util.spec_from_file_location("latest", script)
latest = importlib.util.module_from_spec(spec)
spec.loader.exec_module(latest)


class LatestReleaseTests(unittest.TestCase):
    def test_install_selection_in_both_languages(self):
        for message in ("Installing Redmine 7.0.10.", "Redmine 7.0.10 を導入します。"):
            with self.subTest(message=message), tempfile.TemporaryDirectory() as root, \
                    patch.object(latest, "ports", return_value=(1, 2)), patch.object(latest, "run") as run:
                run.return_value = SimpleNamespace(stderr="redmine.org 7.1.0\n" + message + "\n")
                self.assertEqual(latest.TestSite(Path(root) / "site", "cli").install(), "7.0.10")

    def test_latest_stable_within_supported_series(self):
        digest = "a" * 64
        versions = ["7.0.9", "7.0.10", "7.0.11-rc1", "7.1.0"]

        def download(name, output, *_):
            if name == "released.txt":
                output.write_text("".join(
                    f'|/2. redmine-{v} |/2. 2026-12-02 | "redmine-{v}.tar.gz":/releases/redmine-{v}.tar.gz | @{digest}@ |\n'
                    for v in versions))
            else:
                output.write_text(f"{digest}  {name.removesuffix('.sha256')}\n")

        with tempfile.TemporaryDirectory() as root, patch.object(latest, "download", download):
            self.assertEqual(latest.official_release(Path(root)), ("7.0.10", digest))
            versions[:] = ["7.1.0", "7.0.11-rc1"]
            with self.assertRaises(RuntimeError):
                latest.official_release(Path(root))
