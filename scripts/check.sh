#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ -e .git ]; then python3 -B scripts/audit.py; fi
swift build
swift test
bin="$(swift build --show-bin-path)"
"$bin/people-demo"
"$bin/people-inbox" --check
"$bin/people-inbox" --check-live
"$bin/people-smoke" "$bin/people-engine"
python3 -B scripts/restart_test.py "$bin/people-engine"
