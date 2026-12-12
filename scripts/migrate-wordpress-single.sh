#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
exec /usr/bin/python3 "$repo/scripts/migrate-wordpress-single.py" "$@"
