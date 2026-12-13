#!/bin/bash
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

usage() {
    echo "使い方: scripts/package-app.sh [--channel stable|verify] [--verify-number N | --build-revision N] [--output-dir <directory>]" >&2
    exit 2
}

channel=stable
number=
revision=
output_dir=
while [[ $# -gt 0 ]]; do
    case "$1" in
        --channel) [[ $# -ge 2 && "$2" =~ ^(stable|verify)$ ]] || usage; channel="$2" ;;
        --verify-number) [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]{0,2}$ ]] || usage; number="$2" ;;
        --build-revision) [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]{0,2}$ ]] || usage; revision="$2" ;;
        --output-dir) [[ $# -ge 2 && -n "$2" ]] || usage; output_dir="$2" ;;
        *) usage ;;
    esac
    shift 2
done
if [[ "$channel" == verify ]]; then
    [[ -n "$number" && -z "$revision" ]] || usage
else
    [[ -z "$number" ]] || usage
fi
[[ "$(uname -m)" == arm64 ]] || { echo "arm64 の Mac が必要です" >&2; exit 1; }

source_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$source_dir/scripts/build-root.sh"
prepare_build_root "$source_dir"
metadata="$source_dir/scripts/release_metadata.py"
tag="$(python3 "$metadata" source "$number")"
version="$(python3 "$metadata" describe "$tag" version)"
build="$(LOCALREDMINE_BUILD_REVISION="$revision" python3 "$metadata" describe "$tag" build)"
minimum="$(python3 "$metadata" describe "$tag" minimumSystemVersion)"
name="Local Redmine Server"
dist="$(python3 - "$LOCALREDMINE_BUILD_ROOT/dist" "$output_dir" <<'PYTHON'
from pathlib import Path
import sys

dist = Path(sys.argv[1]).resolve()
output = Path(sys.argv[2]).resolve() if sys.argv[2] else dist
if dist not in (output, *output.parents):
    sys.exit("ZIP の出力先はビルドルートの dist/ 配下に指定してください")
print(output)
PYTHON
)"
target="$dist/$(python3 "$metadata" describe "$tag" archive)"
if [[ -e "$target" || -L "$target" ]]; then
    echo "既存の ZIP があります: $target" >&2
    exit 1
fi
python3 "$metadata" package-preflight "$tag"

"$source_dir/scripts/swiftpm.sh" build -c release -debug-info-format none
bin="$("$source_dir/scripts/swiftpm.sh" build -c release -debug-info-format none --show-bin-path)"
mkdir -p "$dist"
work="$(mktemp -d "$dist/.package.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
app="$work/$name.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
install -m 644 "$source_dir/LICENSE" "$contents/Resources/LICENSE"
install -m 755 "$bin/LocalRedmineServer" "$bin/localredmine" "$contents/MacOS/"
core_bundle=LocalRedmineServer_LocalWebCore.bundle
ditto "$bin/$core_bundle" "$contents/Resources/$core_bundle"
gui_source="$source_dir/Sources/LocalWebStack/Resources"
for localization in "$gui_source/"*.lproj; do
    destination="$contents/Resources/$(basename "$localization")"
    mkdir "$destination"
    install -m 644 "$localization/Localizable.strings" "$localization/index.html" "$localization"/diagram-*.svg "$destination/"
done
swift "$source_dir/scripts/app-icon.swift" "$contents/Resources/AppIcon.icns"

cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>org.localredmineserver.app</string>
    <key>CFBundleName</key><string>$name</string>
    <key>CFBundleDisplayName</key><string>$name</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>LocalRedmineServer</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$build</string>
    <key>NSHumanReadableCopyright</key><string>Copyright © 2026 Kimiya Kitani</string>
    <key>LSMinimumSystemVersion</key><string>$minimum</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>ja</string></array>
    <key>LRSReleaseTag</key><string>$tag</string>
</dict>
</plist>
PLIST
python3 "$metadata" verify-localizations "$contents" --gui-source "$gui_source"
codesign --force --sign - "$contents/MacOS/localredmine"
codesign --force --sign - "$app"

zip="$work/$(basename "$target")"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
LOCALREDMINE_BUILD_REVISION="$revision" "$source_dir/scripts/verify-app-zip.sh" "$zip" --tag "$tag"
sha256="$(shasum -a 256 < "$zip")"
sha256="${sha256%% *}"
python3 - "$zip" "$target" <<'PY'
import os
import sys

try:
    os.link(sys.argv[1], sys.argv[2])
except FileExistsError:
    sys.exit(f"既存の ZIP があります: {sys.argv[2]}")
PY
echo "検証済み ZIP: $target"
printf '%s  %s\n' "$sha256" "$target"
LOCALREDMINE_BUILD_REVISION="$revision" python3 "$metadata" place "$tag" "$target" --sha256 "$sha256"
