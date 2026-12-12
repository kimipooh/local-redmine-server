#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
cli="${1:-$("$repo/scripts/swiftpm.sh" build --show-bin-path)/localredmine}"
exec /usr/bin/python3 -B "$repo/scripts/verify-stage3.py" "$cli"
