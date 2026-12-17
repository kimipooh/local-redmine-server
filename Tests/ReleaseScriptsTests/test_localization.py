from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import release_metadata as release


class LocalizationTests(unittest.TestCase):
    def test_temporary_data_in_both_site_views(self):
        panel = (ROOT / "Sources/LocalWebStack/RedminePanel.swift").read_text()
        local = panel.split("private var localBackups:", 1)[1].split("private var siteDetails:", 1)[0]
        normal = panel.split("private var siteScroll:", 1)[1].split("if isUninstalled", 1)[0]
        for view in (local, normal):
            self.assertIn("temporaryDataSection", view.split("ScrollView {", 1)[1])
        self.assertLess(local.index("temporaryDataSection"), local.index("RedmineServiceControls"))
        self.assertEqual(panel.count('appText("redmine.temporary-data")'), 1)

    def test_key_and_format_parity(self):
        for target in ("LocalWebCore", "LocalWebStack"):
            with self.subTest(target=target):
                release.verify_catalogs(ROOT / "Sources" / target / "Resources")

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.contents = Path(temporary.name)
        self.plist = self.contents / "Info.plist"
        self.plist.write_bytes(plistlib.dumps({"CFBundleLocalizations": ["en", "ja"]}))
        self.resources = self.contents / "Resources"
        self.core = self.resources / "LocalRedmineServer_LocalWebCore.bundle"
        for resources in (self.resources, self.core):
            for language in ("en", "ja"):
                localized = resources / f"{language}.lproj"
                localized.mkdir(parents=True)
                if resources == self.resources:
                    (localized / "index.html").write_text("<html></html>", encoding="utf-8")
                (localized / "Localizable.strings").write_text('"help" = "%1$@";', encoding="utf-8")
            (resources / "notes.lproj").write_text("Notes", encoding="utf-8")

    def test_bundle_validation_counts_only_language_directories(self):
        command = ["/usr/bin/python3", release.__file__, "verify-localizations", str(self.contents)]
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        # Even an empty language directory is an extra advertised localization.
        for resources in (self.resources, self.core):
            with self.subTest(resources=resources.name):
                extra = resources / "fr.lproj"
                extra.mkdir()
                with self.assertRaisesRegex(ValueError, "must match CFBundleLocalizations"):
                    release.verify_localizations(self.contents)
                extra.rmdir()
        (self.core / "ja.lproj" / "Localizable.strings").unlink()
        with self.assertRaises(FileNotFoundError):
            release.verify_localizations(self.contents)

    def test_bundle_validation_rejects_invalid_localization_metadata(self):
        for languages in (["en", "ja", "fr"], ["en", "en"], ["ja"]):
            with self.subTest(languages=languages):
                self.plist.write_bytes(plistlib.dumps({"CFBundleLocalizations": languages}))
                with self.assertRaisesRegex(ValueError, "CFBundleLocalizations must list"):
                    release.verify_localizations(self.contents)

    def test_bundle_validation_rejects_legacy_gui_bundle(self):
        localized = self.resources / "LocalRedmineServer_LocalRedmineServer.bundle" / "ja.lproj"
        localized.mkdir(parents=True)
        (localized / "Localizable.strings").touch()
        with self.assertRaisesRegex(ValueError, "Unexpected legacy GUI bundle"):
            release.verify_localizations(self.contents)

    def test_bundle_validation_rejects_gui_catalog_mismatches(self):
        catalog = self.resources / "ja.lproj" / "Localizable.strings"
        for strings, error in [
            ('"other" = "%1$@";', "translation keys differ"),
            ('"help" = "%1$@ %1$@";', "format specifiers differ"),
            ('"help" = "%d";', "Unsupported format specifier"),
            ('"help" = "%1$@";\n    "help" = "%1$@";', "Duplicate key"),
        ]:
            with self.subTest(error=error):
                catalog.write_text(strings, encoding="utf-8")
                with self.assertRaisesRegex(ValueError, error):
                    release.verify_localizations(self.contents)

    def test_catalog_accepts_indent_and_space(self):
        catalog = self.resources / "ja.lproj" / "Localizable.strings"
        catalog.write_text('  \t"help"\t =  "%1$@" ;\n', encoding="utf-8")
        self.assertEqual(release.read_catalog(catalog), {"help": "%1$@"})

    def test_catalog_parses_comments_and_escaped_quotes(self):
        catalog = self.resources / "ja.lproj" / "Localizable.strings"
        catalog.write_text(
            '/* "ignored" = "fake";\n */ "help\\"dialog" /* label */ = "// \\"quoted\\"";\n'
            '// "help\\"dialog" = "ignored";\n', encoding="utf-8"
        )
        self.assertEqual(release.read_catalog(catalog), {'help"dialog': '// "quoted"'})
        with catalog.open("a", encoding="utf-8") as file:
            file.write('  "help\\U0022dialog" = "duplicate";\n')
        with self.assertRaisesRegex(ValueError, "Duplicate key"):
            release.read_catalog(catalog)

    def copy_gui_source(self):
        gui_source = ROOT / "Sources/LocalWebStack/Resources"
        for language in release.SUPPORTED_LANGUAGES:
            folder = f"{language}.lproj"
            shutil.copytree(gui_source / folder, self.resources / folder, dirs_exist_ok=True)
        return gui_source

    def test_help_images_must_be_bundled_and_match_source(self):
        gui_source = self.copy_gui_source()
        image = self.resources / "ja.lproj" / "diagram-architecture.svg"
        image.write_bytes(b"<svg/>")
        with self.assertRaisesRegex(ValueError, "diagram-architecture.svg differs"):
            release.verify_localizations(self.contents, gui_source)
        image.unlink()
        with self.assertRaisesRegex(ValueError, "Missing GUI resource"):
            release.verify_localizations(self.contents)

    def test_source_validation_rejects_both_gui_catalogs_replaced_with_core(self):
        gui_source = self.copy_gui_source()
        release.verify_localizations(self.contents, gui_source)
        core_source = ROOT / "Sources/LocalWebCore/Resources"
        for language in release.SUPPORTED_LANGUAGES:
            relative = Path(f"{language}.lproj") / "Localizable.strings"
            shutil.copyfile(core_source / relative, self.resources / relative)

        release.verify_localizations(self.contents)
        with self.assertRaisesRegex(ValueError, r"en\.lproj/Localizable\.strings differs from GUI source"):
            release.verify_localizations(self.contents, gui_source)

    def test_source_validation_rejects_help_byte_mismatch(self):
        gui_source = self.copy_gui_source()
        help_page = self.resources / "ja.lproj" / "index.html"
        with help_page.open("ab") as file:
            file.write(b"\n")
        with self.assertRaisesRegex(ValueError, r"ja\.lproj/index\.html differs from GUI source"):
            release.verify_localizations(self.contents, gui_source)
