"""Create a checked public copy of the Local Redmine Server source tree."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import unicodedata
import zlib

from release_metadata import rename_exclusive


SOURCE = Path(__file__).resolve().parent.parent
MANIFEST = "scripts/public-files.txt"
EXCLUDED_PATHS = {
    "config/sparkle-public-ed-key.txt",
    "docs/development.md",
    "docs/setup-new-mac.md",
    "scripts/release.sh",
    "scripts/sign-release.swift",
    "tests/releasescriptstests/test_shared_release.py",
}
INTERNAL_NAMES = ("." + "claude", "." + "codex")
DRIVE_NAMES = ("マイ" + "ドライブ", "My" + " Drive", "gdrive" + "-")
SYNC_PATH = re.compile(
    r"/Library/(?:CloudStorage|Mobile Documents)(?:/|$)|"
    r"/(?:Dropbox|OneDrive|Google Drive|iCloud Drive)(?:[ /()-]|$)", re.IGNORECASE
)
EXCLUDED_NAMES = {
    *INTERNAL_NAMES, ".git", ".agents", ".aws", ".build", ".swiftpm", ".ds_store",
    "build", "dist", "deriveddata", "xcuserdata", "__pycache__", ".pytest_cache",
    ".cache", ".xccache", ".venv", "handoff.md", "releases", "deleted-site-generations",
    "htdocs", "logs", "db-dumps", "dumps-staging", "mariadb", "backups",
    "sites.json", "wp-config.php", "wp-config-local.php", "credentials.json",
    "accounts.json", "local.json", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
    "id_ecdsa_sk", "id_ed25519_sk",
}
EXCLUDED_SUFFIXES = (
    ".app", ".zip", ".log", ".log.gz", ".sql", ".sql.gz", ".sqlite", ".sqlite3",
    ".pyc", ".o", ".dylib", ".a", ".swiftmodule", ".swiftdoc", ".swiftdeps",
    ".xcresult", ".dmg", ".pkg", ".dsym", ".key", ".pem", ".ppk", ".p12", ".pfx",
)
PRIVATE_CONTENT = re.compile(
    r"""(?!(?-i:/Users[/]Shared)(?=$|[\s`"']))(?:/Users|/home)(?:/|%2f)[^\s/]+|"""
    r"[A-Z]:[\\/]Users[\\/][^\s\\/]+|/var/" + r"root(?:/|\b)|"
    + "|".join(map(re.escape, DRIVE_NAMES))
    + r"|(?<![\w.])\.(?:" + "|".join(name[1:] for name in INTERNAL_NAMES) + r")(?![\w.])"
    + r"|-{4,5}\s*BEGIN [A-Z0-9 ]*PRIVATE" + r" KEY(?: BLOCK)?\s*-{4,5}"
    + r"|PuTTY-User-Key-File" + r"-[23]:",
    re.IGNORECASE,
)
EMAIL = re.compile(r"[\w.!#$%&'*+/=?^`{|}~-]+@([\w-]+(?:\.[\w-]+)*\.[a-z][\w-]*)", re.IGNORECASE)
EXAMPLE_DOMAINS = {"example.com", "example.net", "example.org", "example.invalid",
                   "example.test", "example.edu"}
REDMINE_VIEW_CHECKSUM = re.compile(r"[0-9a-f]{64} app/views[/]users/[\w.-]+\.(?:erb|rsb)")
SYNTHETIC_GEM_REMOTES = re.compile(
    r'(?<=remote: )(?:ssh://account[@]private\.invalid/private|'
    r'https://account:credential[@]mirror\.invalid/private\?q=private)(?=")'
)


def comparable(path):
    return unicodedata.normalize("NFC", str(path)).casefold()


def inside(path, parent):
    return comparable(parent).rstrip("/") in {
        comparable(item).rstrip("/") for item in (path, *path.parents)
    }


def destination_path(argument):
    requested = Path(os.path.abspath(argument.expanduser()))
    destination = requested.resolve()
    blocked = [SOURCE]
    for variable in ("LOCALREDMINE_SHARED_ROOT", "LOCALREDMINE_SYNC_ROOT"):
        if value := os.environ.get(variable):
            folder = Path(value).expanduser()
            blocked.extend((Path(os.path.abspath(folder)), folder.resolve()))
    for name in (*DRIVE_NAMES[:2], "Dropbox", "OneDrive", "Google Drive", "iCloud Drive"):
        folder = Path.home() / name
        blocked.extend((folder, folder.resolve()))

    drive_names = {comparable(name) for name in DRIVE_NAMES[:2]}
    for path in (requested, destination):
        if (any(inside(path, folder) for folder in blocked)
                or SYNC_PATH.search(str(path))
                or any(comparable(part) in drive_names for part in path.parts)
                or any(part.casefold().startswith(DRIVE_NAMES[2]) for part in path.parts)
                or any((folder / "sites.json").is_file() and (folder / "htdocs").is_dir()
                       for folder in (path, *path.parents))):
            raise ValueError("出力先はソース・データ保存フォルダ・同期ストレージの外に指定してください")
    if requested.exists() or requested.is_symlink() or destination.exists():
        raise ValueError("出力先には未作成のパスを指定してください")
    return destination


def excluded(name):
    name = name.casefold()
    return (
        name in EXCLUDED_NAMES or name.startswith((".env", "._"))
        or (name.startswith("task-") and name.endswith(".md"))
        or name.endswith(EXCLUDED_SUFFIXES) or ".log." in name or ".sql." in name
        or (name.startswith("db-") and name.endswith(".php"))
    )


def require_type(path, test):
    relative = path.relative_to(SOURCE)
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError as error:
        raise ValueError(f"パスが存在しません: {relative}") from error
    if not test(mode):
        raise ValueError(f"通常のファイルまたはディレクトリが必要です: {relative}")


def candidates():
    manifest = SOURCE / MANIFEST
    require_type(manifest.parent, stat.S_ISDIR)
    require_type(manifest, stat.S_ISREG)
    excluded_paths = {comparable(path) for path in EXCLUDED_PATHS}
    seen = set()
    paths = []
    for number, line in enumerate(manifest.read_text(encoding="utf-8").splitlines(), 1):
        name = line.strip()
        if not name or name.startswith("#"):
            continue
        parts = name.split("/")
        if (any(part in {"", ".", ".."} for part in parts)
                or any(char in name for char in "\\:*?[]")
                or any(ord(char) < 32 for char in name)):
            raise ValueError(f"{MANIFEST}:{number}: ファイルの相対パスを指定してください")
        relative = comparable(name)
        if (any(excluded(part) for part in parts)
                or relative in excluded_paths
                or (relative.startswith("docs/stage") and relative.count("/") == 1 and relative.endswith(".md"))):
            raise ValueError(f"{MANIFEST}:{number}: 除外対象のパスです")
        if relative in seen:
            raise ValueError(f"{MANIFEST}:{number}: 重複するパスです")
        seen.add(relative)
        path = SOURCE / name
        for parent in reversed(path.relative_to(SOURCE).parents):
            require_type(SOURCE / parent, stat.S_ISDIR)
        require_type(path, stat.S_ISREG)
        paths.append(path)
    if manifest not in paths:
        raise ValueError(f"{MANIFEST}: 一覧自身を含めてください")
    return paths


def raise_walk_error(error):
    raise error


def unlisted_files(listed):
    selected = set(listed)
    unlisted = []
    for root, dirs, files in os.walk(SOURCE, onerror=raise_walk_error):
        files.extend(name for name in dirs if (Path(root) / name).is_symlink())
        for name in files:
            relative = (Path(root) / name).relative_to(SOURCE).as_posix()
            if relative not in selected:
                unlisted.append(relative)
    return sorted(unlisted)


def sensitive(text):
    return PRIVATE_CONTENT.search(text) or any(
        not any(domain == example or domain.endswith("." + example) for example in EXAMPLE_DOMAINS)
        for domain in (match[1].casefold() for match in EMAIL.finditer(text))
    )


def sensitive_source_line(relative, line):
    if relative == ".gitignore" and line.rstrip("\r\n") in {f"/{name}/" for name in INTERNAL_NAMES}:
        return False
    if (relative == "Sources/LocalWebCore/SiteBackupRedmineRelease.swift"
            and REDMINE_VIEW_CHECKSUM.fullmatch(line.rstrip("\n"))):
        return False
    if relative == "Tests/LocalWebCoreTests/SiteBackupTests.swift":
        line = SYNTHETIC_GEM_REMOTES.sub("", line)
    return sensitive(line)


def safe_png(path):
    # Check chunk boundaries and CRCs before skipping pixel data.
    # Reject compressed text to avoid inflating unbounded metadata.
    with path.open("rb") as file:
        if file.read(8) != b"\x89PNG\r\n\x1a\n":
            return False
        length = os.fstat(file.fileno()).st_size
        first = True
        pixels = False
        while True:
            header = file.read(8)
            kind = header[4:]
            if len(header) != 8 or (first and kind != b"IHDR"):
                return False
            first = False
            size = int.from_bytes(header[:4], "big")
            if size > length - file.tell() - 4:
                return False
            data = file.read(size)
            if file.read(4) != zlib.crc32(kind + data).to_bytes(4, "big"):
                return False
            if kind == b"IEND":
                return pixels and not data and not file.read(1)
            if kind == b"IDAT":
                pixels = True
                continue
            if kind == b"zTXt" or (kind == b"iTXt" and not data.partition(b"\0")[2].startswith(b"\0\0")):
                return False
            text = data.decode("latin-1" if kind == b"tEXt" else "utf-8", errors="replace")
            if sensitive(unicodedata.normalize("NFC", text)):
                return False
            if kind == b"eXIf" and sensitive(text.replace("\0", "")):
                return False


def stage_and_check(staged, paths):
    found = False
    for source in paths:
        relative = source.relative_to(SOURCE)
        if sensitive(unicodedata.normalize("NFC", relative.as_posix())):
            print("公開候補のファイル名が検査パターンに一致しました", file=sys.stderr)
            found = True
        target = staged / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
        target.chmod(0o755 if source.stat().st_mode & 0o111 else 0o644)
        if target.suffix.lower() == ".png":
            if not safe_png(target):
                print(f"{relative}: PNG", file=sys.stderr)
                found = True
            continue
        with target.open(encoding="utf-8", errors="replace") as file:
            for number, line in enumerate(file, 1):
                if sensitive_source_line(relative.as_posix(), unicodedata.normalize("NFC", line)):
                    print(f"{relative}:{number}", file=sys.stderr)
                    found = True
    return not found


def main():
    parser = argparse.ArgumentParser(usage="scripts/export-public.sh <出力先>")
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    try:
        destination = destination_path(args.destination)
        paths = candidates()
        manifest = sorted(path.relative_to(SOURCE).as_posix() for path in paths)
        unlisted = unlisted_files(manifest)
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".lws-public-", dir=destination.parent) as temporary:
            staged = Path(temporary) / "public"
            staged.mkdir()
            if not stage_and_check(staged, paths):
                return 1
            rename_exclusive(staged, destination)
    except (OSError, ValueError, RuntimeError) as error:
        print(error, file=sys.stderr)
        return 1
    print(f"公開候補を書き出しました: {destination}")
    print(f"採用した {len(manifest)} ファイルの相対パスとテキスト内容を検査し、ホームパス・同期フォルダ名・内部設定名・秘密鍵ヘッダー・例示用以外のメールアドレスの定義済みパターンの検出 0 件")
    print("採用ファイル一覧（相対パス、JSON）")
    print(json.dumps(manifest, ensure_ascii=False, indent=2))
    print("マニフェスト外のファイル一覧（ソースからの相対パス、JSON）")
    print(json.dumps(unlisted, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
