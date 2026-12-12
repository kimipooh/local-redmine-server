#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
exec /usr/bin/python3 -B "$repo/scripts/verify-stage2.py" "$@"
