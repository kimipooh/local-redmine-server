#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd -P)"
exec /usr/bin/python3 -B "$script_dir/export_public.py" "$@"
