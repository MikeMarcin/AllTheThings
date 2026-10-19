#!/bin/sh
# Local developer tooling only; deliberately absent from build/CI entrypoints.
set -eu
if ! command -v python3 >/dev/null 2>&1; then
    echo 'BetterLeaks requires Python 3.9+. Install Python, then run tools/betterleaks.sh setup.' >&2
    exit 2
fi
exec python3 -I "$(dirname "$0")/betterleaks.py" "$@"
