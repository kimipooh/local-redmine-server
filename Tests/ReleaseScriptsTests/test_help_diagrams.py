from html.parser import HTMLParser
from pathlib import Path
import re
import unittest
from urllib.parse import unquote, urlsplit
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
RESOURCES = ROOT / "Sources/LocalWebStack/Resources"
DIAGRAMS = {f"diagram-{topic}.svg" for topic in (
    "architecture", "data-and-backup", "backup-restore", "another-mac", "lan-access"
)}


class Images(HTMLParser):
    def __init__(self, text):
        super().__init__()
        self.sources = []
        self.feed(text)
        self.close()

    def handle_starttag(self, tag, attrs):
        if tag == "img":
            self.sources.append(dict(attrs).get("src"))


class HelpDiagramTests(unittest.TestCase):
    def check_path(self, document, reference):
        self.assertTrue(reference, document)
        url = urlsplit(reference)
        self.assertFalse(url.scheme or url.netloc or url.path.startswith("/"), reference)
        current = document.parent
        for part in Path(unquote(url.path)).parts:
            if part == "..":
                current = current.parent
                self.assertTrue(current.is_relative_to(ROOT), reference)
            else:
                self.assertIn(part, {p.name for p in current.iterdir()}, f"{document}: {reference}")
                current /= part
                self.assertFalse(current.is_symlink(), current)
        self.assertTrue(current.is_file(), current)
        return current

    def test_diagrams_are_standalone_and_localized(self):
        public = set((ROOT / "scripts/public-files.txt").read_text(encoding="utf-8").splitlines())
        for language in ("en", "ja"):
            folder = RESOURCES / f"{language}.lproj"
            self.assertEqual({p.name for p in folder.glob("diagram-*.svg")}, DIAGRAMS)
            page = folder / "index.html"
            images = Images(page.read_text(encoding="utf-8")).sources
            self.assertCountEqual(images, DIAGRAMS)
            for image in images:
                with self.subTest(language=language, image=image):
                    path = self.check_path(page, image)
                    self.assertIn(path.relative_to(ROOT).as_posix(), public)
                    source = path.read_text(encoding="utf-8")
                    self.assertNotRegex(source.lower(), r"<!doctype|<\?xml-stylesheet|@import|url\s*\(")
                    svg = ET.fromstring(source)
                    self.assertEqual(svg.tag, "{http://www.w3.org/2000/svg}svg")
                    self.assertIn("viewBox", svg.attrib)
                    for tag in ("title", "desc"):
                        self.assertTrue(svg.findtext("{*}" + tag, "").strip())
                    self.assertRegex(svg.findtext("{*}style", ""), r"@media\s*\(prefers-color-scheme:\s*dark\)")
                    for node in svg.iter():
                        self.assertIn(node.tag.split("}")[-1],
                                      {"svg", "title", "desc", "style", "rect", "path", "text", "g", "tspan"})
                        for attr in node.attrib:
                            name = attr.split("}")[-1].lower()
                            self.assertNotIn(name, {"href", "src", "base"})
                            self.assertFalse(name.startswith("on"))

    def test_document_links_and_image_paths(self):
        diagrams = set()
        for doc in [*ROOT.glob("README*.md"), *(ROOT / "docs").rglob("*.md")]:
            text = doc.read_text(encoding="utf-8")
            for src in Images(text).sources:
                self.check_path(doc, src)
            for image, reference in re.findall(r"(!?)\[[^\]]*\]\(([^)]+)\)", text):
                with self.subTest(document=doc.name, reference=reference):
                    url = urlsplit(reference)
                    if not image and url.scheme in {"http", "https"}:
                        continue
                    target = self.check_path(doc, reference) if url.path else doc
                    if image and target.suffix == ".svg":
                        lang = "ja" if doc.name == "README.ja.md" else "en" if doc.parent == ROOT else doc.parent.name
                        self.assertEqual(target.parent, RESOURCES / f"{lang}.lproj")
                        diagrams.add(target)
                    if url.fragment:
                        headings = re.findall(r"^#+ (.+)$", target.read_text(encoding="utf-8"), re.MULTILINE)
                        anchors = {re.sub(r"[^\w -]", "", h.lower()).replace(" ", "-") for h in headings}
                        self.assertIn(unquote(url.fragment), anchors, target)
        self.assertEqual(diagrams, set(RESOURCES.glob("*.lproj/diagram-*.svg")))

    def test_import_cleanup_guidance(self):
        for lang, outcomes in {
            "en": ("Cancelling before registration removes", "If the import fails", "If cleanup fails"),
            "ja": ("登録前に中止すると", "取り込みに失敗すると", "後片付けに失敗すると"),
        }.items():
            guide = ROOT / "docs" / lang / "backup.md"
            help_page = RESOURCES / f"{lang}.lproj" / "index.html"
            for document in (guide, help_page):
                with self.subTest(document=document):
                    text = document.read_text(encoding="utf-8")
                    for outcome in outcomes:
                        self.assertIn(outcome, text, str(document))
