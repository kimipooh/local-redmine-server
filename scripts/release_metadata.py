"""Version, manifest and bundle metadata for the local release scripts."""
import argparse
import base64
from collections import Counter
import ctypes
import hashlib
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
from xml.parsers.expat import ExpatError
import zipfile


SOURCE = Path(__file__).resolve().parent.parent
VERSION_PATTERN = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
SUPPORTED_LANGUAGES = ("en", "ja")
FORMAT_SPECIFIER = re.compile(r"%%|%([1-9][0-9]*)\$@")
STRINGS_TRIVIA = r"(?:\s|//[^\r\n]*(?:\r\n?|\n|$)|/\*(?:[^*]|\*(?!/))*\*/)*"
STRINGS_BARE_CHARACTER = r"[A-Za-z0-9_$./:\-]"
STRINGS_TOKEN = rf'"(?:[^"\\]|\\[\s\S])*"|(?!//|/\*){STRINGS_BARE_CHARACTER}+(?!{STRINGS_BARE_CHARACTER})'
STRINGS_ENTRY = re.compile(
    rf"({STRINGS_TOKEN}){STRINGS_TRIVIA}(?:={STRINGS_TRIVIA}({STRINGS_TOKEN}){STRINGS_TRIVIA})?;"
)
STRINGS_SKIP = re.compile(STRINGS_TRIVIA)


def describe(tag, build_revision=None):
    match = re.fullmatch(VERSION_PATTERN + r"(?:-verify\.([1-9][0-9]{0,2}))?", tag)
    if not match:
        raise ValueError("版の形式が不正です")
    major, minor, patch, verification = (int(part or 0) for part in match.groups())
    revision = 0
    if build_revision is not None:
        if verification or not re.fullmatch(r"[1-9][0-9]{0,2}", build_revision):
            raise ValueError("ビルドリビジョンは stable チャネルで 1〜999 を指定してください")
        revision = int(build_revision)
    if major > 2**63 - 5 or minor >= 2**63 or patch > (2**63 - 1000) // 1000:
        raise ValueError("版の数値が大きすぎます")
    platform = re.search(r"\.macOS\(\.v([0-9]+)(?:_([0-9]+))?\)",
                         (SOURCE / "Package.swift").read_text())
    if not platform:
        raise ValueError("Package.swift で対応 macOS を確認してください")
    version = f"{major}.{minor}.{patch}"
    build = f"{major + 4}.{minor}.{patch * 1000 + verification + revision}"
    suffix = f"-test-{build}" if verification else ""
    return {
        "schema": 1,
        "version": version,
        "tag": tag,
        "build": build,
        "channel": "verify" if verification else "stable",
        "archive": f"LocalRedmineServer-{version}-macos-arm64{suffix}.zip",
        "minimumSystemVersion": f"{platform[1]}.{platform[2] or 0}",
        "architecture": "arm64",
    }


def source_tag(verification):
    source = SOURCE / "Sources/LocalWebCore/LocalStack.swift"
    match = re.search(r'public static let version = "([^"]+)"', source.read_text())
    if not match:
        raise ValueError("LocalStack.swift に版がありません")
    tag = match[1] + (f"-verify.{verification}" if verification else "")
    return describe(tag)["tag"]


def digest(path):
    sha = hashlib.sha256()
    length = 0
    with path.open("rb") as file:
        for chunk in iter(lambda: file.read(1 << 20), b""):
            length += len(chunk)
            sha.update(chunk)
    return length, sha.hexdigest()


def require_legacy_release(metadata):
    version = tuple(map(int, metadata["version"].split(".")))
    if version >= (0, 9, 0):
        raise ValueError("0.9.0 以降は scripts/package-app.sh で手動導入用 ZIP を作成してください")


def ensure_available(directory, metadata, *, sidecar_suffix=".json"):
    archive = directory / metadata["archive"]
    info = archive.with_suffix(sidecar_suffix)
    for path in (archive, info):
        if path.exists() or path.is_symlink():
            raise FileExistsError(f"既存の配布ファイルがあります: {path}")
    return archive, info


def rename_exclusive(source, target):
    # macOS renamex_np(..., RENAME_EXCL) atomically publishes without replacing a peer's file.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(os.fsencode(source), os.fsencode(target), 0x00000004) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(target))


def package_paths(tag):
    metadata = describe(tag)
    root = SOURCE / "releases"
    if "LOCALREDMINE_RELEASE_ROOT" in os.environ:
        root = Path(os.environ["LOCALREDMINE_RELEASE_ROOT"])
        resolved = root.resolve()
        # A symlink can hide ancestors of either the supplied path or its destination.
        ancestors = {root, *root.parents, resolved, *resolved.parents}
        if (not root.is_absolute() or resolved.is_relative_to(SOURCE)
                or any(path.exists() and path.samefile(SOURCE) for path in ancestors)):
            raise ValueError("試験用の配布先はソースの外の絶対パスで指定してください")
    directory = root / "tests" if metadata["channel"] == "verify" else root
    for folder in {root, directory}:
        if folder.is_symlink() or (folder.exists() and not folder.is_dir()):
            raise ValueError(f"配布先には通常のディレクトリが必要です: {folder}")
    return ensure_available(directory, metadata, sidecar_suffix=".zip.sha256")


def check_package_identity(archive, tag):
    revision = os.environ.get("LOCALREDMINE_BUILD_REVISION") or None
    build = describe(tag, revision)["build"]
    name = "Local Redmine Server.app/Contents/Info.plist"
    try:
        with zipfile.ZipFile(archive) as package:
            if package.namelist().count(name) != 1:
                raise ValueError("ZIP 内の Info.plist は 1 件必要です")
            plist = plistlib.loads(package.read(name))
    except (zipfile.BadZipFile, plistlib.InvalidFileException, ExpatError) as error:
        raise ValueError("ZIP 内の Info.plist を読み取れません") from error
    if not isinstance(plist, dict) or plist.get("LRSReleaseTag") != tag or plist.get("CFBundleVersion") != build:
        raise ValueError("ZIP 内の Info.plist のタグまたはビルド番号が一致しません")


def place_package(tag, source, expected_sha256):
    archive, checksum = package_paths(tag)
    if source.name != archive.name:
        raise ValueError("ZIP の名前が版と一致しません")
    archive.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".release-", dir=archive.parent) as temporary:
        staged_archive = Path(temporary) / archive.name
        staged_checksum = Path(temporary) / checksum.name
        shutil.copyfile(source, staged_archive)
        _, sha256 = digest(staged_archive)
        if sha256 != expected_sha256:
            raise ValueError("コピー先の ZIP が検証済み ZIP と一致しません")
        check_package_identity(staged_archive, tag)
        staged_checksum.write_text(f"{sha256}  {archive.name}\n", encoding="ascii")
        identity = staged_archive.stat()
        try:
            rename_exclusive(staged_archive, archive)
            rename_exclusive(staged_checksum, checksum)
        except BaseException:
            # Roll back only the ZIP we published, never a replacement.
            if staged_checksum.exists() and archive.exists() and os.path.samestat(identity, archive.lstat()):
                archive.unlink()
            raise
    return archive


def publish(directory, source, metadata, signature):
    require_legacy_release(metadata)
    if len(base64.b64decode(signature, validate=True)) != 64:
        raise ValueError("署名の形式が不正です")
    archive, info = ensure_available(directory, metadata)
    if source.name != archive.name:
        raise ValueError("ZIP の名前が版と一致しません")
    length, sha256 = digest(source)
    manifest = dict(metadata, length=length, sha256=sha256, edSignature=signature)
    with tempfile.TemporaryDirectory(prefix=".release-", dir=directory) as temporary:
        staged_archive = Path(temporary) / archive.name
        staged_info = Path(temporary) / info.name
        shutil.copyfile(source, staged_archive)
        if digest(staged_archive) != (length, sha256):
            raise ValueError("コピー先の ZIP が元の ZIP と一致しません")
        with staged_info.open("w", encoding="utf-8") as file:
            json.dump(manifest, file, indent=2)
            file.write("\n")
        rename_exclusive(staged_archive, archive)
        try:
            rename_exclusive(staged_info, info)
        except OSError:
            archive.unlink()
            raise
    return archive, sha256


def read_catalog(path):
    source = path.read_bytes().decode("utf-8-sig")
    pairs = []
    position = STRINGS_SKIP.match(source).end()
    while position < len(source):
        entry = STRINGS_ENTRY.match(source, position)
        if entry is None:
            raise ValueError(f"Invalid strings file: {path}")
        key, value = entry.groups()
        pairs.append(f"({key}, {key if value is None else value})")
        position = STRINGS_SKIP.match(source, entry.end()).end()

    # An array preserves every entry while plutil decodes OpenStep string escapes.
    serialized = "(" + ",".join(pairs) + ")"
    result = subprocess.run(["/usr/bin/plutil", "-convert", "json", "-o", "-", "-"],
                            input=serialized.encode("utf-8"), capture_output=True, check=False)
    if result.returncode:
        raise ValueError(f"Invalid strings file: {path}")
    entries = json.loads(result.stdout)
    if len({key for key, _ in entries}) != len(entries):
        raise ValueError(f"Duplicate key in {path}")
    return dict(entries)


def format_arguments(value):
    # The Swift formatters pass display values as strings. Require positional %@ specifiers.
    matches = list(FORMAT_SPECIFIER.finditer(value))
    if "%" in FORMAT_SPECIFIER.sub("", value):
        raise ValueError(f"Unsupported format specifier in {value!r}")
    signature = Counter(int(match[1]) for match in matches if match[1])
    if set(signature) != set(range(1, len(signature) + 1)):
        raise ValueError(f"Noncontiguous argument positions in {value!r}")
    return signature


def verify_catalogs(resources):
    def signatures(language):
        path = resources / f"{language}.lproj" / "Localizable.strings"
        catalog = read_catalog(path)
        if not catalog or not all(isinstance(value, str) and value for value in catalog.values()):
            raise ValueError(f"Empty catalog or translation in {path}")
        try:
            return {key: format_arguments(value) for key, value in catalog.items()}
        except ValueError as error:
            raise ValueError(f"{path}: {error}") from error

    english = signatures("en")
    for language in SUPPORTED_LANGUAGES:
        if language == "en":
            continue
        translated = signatures(language)
        if translated.keys() != english.keys():
            raise ValueError(f"{resources}: {language} translation keys differ from en")
        for key, signature in english.items():
            if translated[key] != signature:
                raise ValueError(f"{resources}: {language} format specifiers differ from en for {key}")


class HelpImages(HTMLParser):
    def __init__(self):
        super().__init__()
        self.names = []

    def handle_starttag(self, tag, attrs):
        if tag == "img":
            name = dict(attrs).get("src") or ""
            if not re.fullmatch(r"diagram-[a-z-]+\.svg", name):
                raise ValueError(f"Invalid help image: {name}")
            self.names.append(name)


def verify_localizations(contents, gui_source=None):
    expected = set(SUPPORTED_LANGUAGES)
    plist = plistlib.loads((contents / "Info.plist").read_bytes())
    languages = plist.get("CFBundleLocalizations")
    if not isinstance(languages, list) or len(languages) != len(expected) or not all(lang in languages for lang in expected):
        raise ValueError(f"CFBundleLocalizations must list exactly {', '.join(SUPPORTED_LANGUAGES)}")
    resources = contents / "Resources"
    legacy = resources / "LocalRedmineServer_LocalRedmineServer.bundle"
    if legacy.exists() or legacy.is_symlink():
        raise ValueError(f"Unexpected legacy GUI bundle: {legacy}")
    core = resources / "LocalRedmineServer_LocalWebCore.bundle"
    core_resources = core / "Contents" / "Resources"
    if not core_resources.is_dir():
        core_resources = core
    for localized_resources in (resources, core_resources):
        if {entry.stem for entry in localized_resources.glob("*.lproj") if entry.is_dir()} != expected:
            raise ValueError(f"{localized_resources}: .lproj directories must match CFBundleLocalizations")
        verify_catalogs(localized_resources)
    for language in SUPPORTED_LANGUAGES:
        folder = resources / f"{language}.lproj"
        images = HelpImages()
        images.feed((folder / "index.html").read_text(encoding="utf-8"))
        images.close()
        entries = {item.name for item in folder.iterdir() if item.is_file() and not item.is_symlink()}
        for name in ("Localizable.strings", "index.html", *images.names):
            relative = Path(folder.name) / name
            if name not in entries:
                raise ValueError(f"Missing GUI resource: {relative}")
            if gui_source is not None:
                if (resources / relative).read_bytes() != (gui_source / relative).read_bytes():
                    raise ValueError(f"{relative} differs from GUI source")


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    source = commands.add_parser("source")
    source.add_argument("verification", nargs="?")
    describe_cmd = commands.add_parser("describe")
    describe_cmd.add_argument("tag")
    describe_cmd.add_argument("field")
    key = commands.add_parser("public-key")
    key.add_argument("path", type=Path)
    localizations = commands.add_parser("verify-localizations")
    localizations.add_argument("contents", type=Path)
    localizations.add_argument("--gui-source", type=Path)
    commands.add_parser("package-preflight").add_argument("tag")
    place = commands.add_parser("place")
    place.add_argument("tag")
    place.add_argument("archive", type=Path)
    place.add_argument("--sha256", required=True)
    for name in ("preflight", "publish"):
        command = commands.add_parser(name)
        command.add_argument("directory", type=Path)
        command.add_argument("tag")
        if name == "publish":
            command.add_argument("archive", type=Path)
            command.add_argument("signature")
    args = parser.parse_args()
    try:
        if args.command == "source":
            print(source_tag(args.verification))
        elif args.command == "describe":
            # The ZIP verifier receives the expected build revision separately from the release tag.
            revision = (os.environ.get("LOCALREDMINE_BUILD_REVISION") or None) if args.field == "build" else None
            print(describe(args.tag, revision)[args.field])
        elif args.command == "public-key":
            data = args.path.read_text(encoding="ascii").strip()
            if len(base64.b64decode(data, validate=True)) != 32:
                raise ValueError("公開鍵は Base64 でエンコードした 32 バイトの鍵が必要です")
            print(data)
        elif args.command == "verify-localizations":
            verify_localizations(args.contents, args.gui_source)
        elif args.command == "package-preflight":
            package_paths(args.tag)
        elif args.command == "place":
            print(f"配布用 ZIP と SHA-256: {place_package(args.tag, args.archive, args.sha256)}")
        elif args.command == "preflight":
            metadata = describe(args.tag)
            require_legacy_release(metadata)
            ensure_available(args.directory, metadata)
        else:
            archive, sha256 = publish(args.directory, args.archive, describe(args.tag), args.signature)
            print(f"{sha256}  {archive}")
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
