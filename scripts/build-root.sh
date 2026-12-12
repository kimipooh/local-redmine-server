# Shared by the SwiftPM and app packaging scripts.
prepare_build_root() {
    local root
    root="$(/usr/bin/python3 - "${LOCALREDMINE_BUILD_ROOT:-$HOME/Library/Caches/LocalRedmineServer/build}" "$1" "${2:-}" <<'PY'
import os
from pathlib import Path
import re
import sys
import unicodedata

root, source = (Path(os.path.realpath(path)) for path in sys.argv[1:3])
blocked = [source]
if sys.argv[3]:
    blocked.append(Path(sys.argv[3]))
for drive in ("マイ" + "ドライブ", "My" + " Drive"):
    mirror = Path.home() / drive
    blocked.extend((mirror, Path(os.path.realpath(mirror))))


def comparable(path):
    return unicodedata.normalize("NFC", str(path)).casefold()


def within(path, parent):
    path = comparable(path)
    parent = comparable(parent).rstrip("/") + "/"
    return path == parent.rstrip("/") or path.startswith(parent)


paths = [root, *(Path(os.path.realpath(root / name)) for name in ("swiftpm", "clang-cache", "dist"))]
for path in paths:
    if (not within(path, root) or any(within(path, folder) for folder in blocked)
            or re.search(r"/Library/(CloudStorage|Mobile Documents)(/|$)", str(path), re.IGNORECASE)):
        sys.exit(f"ビルド先はソース・共有ルート・同期ストレージの外に配置してください: {path}")
print(root)
PY
    )" || return
    export LOCALREDMINE_BUILD_ROOT="$root"
    export CLANG_MODULE_CACHE_PATH="$root/clang-cache"
}
