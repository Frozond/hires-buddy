#!/bin/bash
# Tests for the measurement tooling (no Swift involved).
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n scripts/hci-capture.sh
python3 -I -m unittest discover -s scripts/tests -p 'test_*.py' -v
