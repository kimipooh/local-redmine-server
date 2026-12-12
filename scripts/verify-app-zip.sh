#!/bin/bash
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

source_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
archive="${1:?ZIP を指定してください}"
shift
tag=
while [[ $# -gt 0 ]]; do
    [[ $# -ge 2 ]] || exit 2
    case "$1" in
        --tag) tag="$2" ;;
        *) exit 2 ;;
    esac
    shift 2
done
metadata="$source_dir/scripts/release_metadata.py"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ditto -x -k "$archive" "$work"
app="$work/Local Redmine Server.app"
contents="$app/Contents"
plist="$contents/Info.plist"
value() { plutil -extract "$1" raw "$plist"; }

plutil -lint "$plist"
tag="${tag:-$(value LRSReleaseTag)}"
version="$(python3 "$metadata" describe "$tag" version)"
[[ "$(basename "$archive")" == "$(python3 "$metadata" describe "$tag" archive)" ]]
[[ "$(value CFBundleIdentifier)" == org.localredmineserver.app ]]
[[ "$(value CFBundleExecutable)" == LocalRedmineServer ]]
[[ "$(value CFBundleShortVersionString)" == "$version" ]]
[[ "$(value CFBundleVersion)" == "$(python3 "$metadata" describe "$tag" build)" ]]
[[ "$(value LSMinimumSystemVersion)" == "$(python3 "$metadata" describe "$tag" minimumSystemVersion)" ]]
[[ "$(value LRSReleaseTag)" == "$tag" ]]
[[ -s "$contents/Resources/AppIcon.icns" ]]
cmp -s "$source_dir/LICENSE" "$contents/Resources/LICENSE" || { echo "LICENSE does not match the source" >&2; exit 1; }
[[ "$(value CFBundleDevelopmentRegion)" == en ]]
set -- verify-localizations "$contents"
gui_source="$source_dir/Sources/LocalWebStack/Resources"
if [[ -d "$gui_source" ]]; then
    set -- "$@" --gui-source "$gui_source"
fi
python3 "$metadata" "$@"
for localization in "$contents/Resources/"*.lproj/; do
    language="$(basename "$localization" .lproj)"
    help="${localization}index.html"
    [[ -s "$help" ]]
    grep -Fq "<html lang=\"$language\">" "$help"
done
for binary in LocalRedmineServer localredmine; do
    [[ "$(lipo -archs "$contents/MacOS/$binary")" == arm64 ]]
done
codesign --verify --deep --strict --verbose=2 "$app"
[[ "$(env -i HOME="$work" PATH=/usr/bin:/bin "$contents/MacOS/LocalRedmineServer" --version)" == "Local Redmine Server $version" ]]
[[ "$(env -i HOME="$work" PATH=/usr/bin:/bin "$contents/MacOS/localredmine" --version)" == "localredmine $version" ]]
cli_help="$(env -i HOME="$work" PATH=/usr/bin:/bin "$contents/MacOS/localredmine" --help)"
[[ "$cli_help" == localredmine* ]]
