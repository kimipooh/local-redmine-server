#!/bin/bash
set -euo pipefail

if [[ $# == 0 ]]; then
    echo "使い方: scripts/swiftpm.sh <SwiftPM サブコマンド> [引数...]" >&2
    exit 2
fi
command="$1"
shift
for arg in "$@"; do
    case "$arg" in
        --) break ;;
        --scratch-path|--scratch-path=*|--build-path|--build-path=*)
            echo "ビルド先は LOCALREDMINE_BUILD_ROOT で指定してください" >&2
            exit 2
            ;;
    esac
done
source_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$source_dir/scripts/build-root.sh"
prepare_build_root "$source_dir"
cd "$source_dir"
if [[ "${LOCALREDMINE_SWIFTPM_DISABLE_SANDBOX:-0}" == 1 ]]; then
    set -- --disable-sandbox "$@"
fi
exec swift "$command" --scratch-path "$LOCALREDMINE_BUILD_ROOT/swiftpm" "$@"
