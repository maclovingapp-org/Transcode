#!/bin/bash
# Synthesises the test media set with AVFoundation (no binary fixtures in git).
# Usage: Scripts/generate_fixtures.sh [output-dir]   (default: /tmp/TranscodeUITestFixtures)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/TranscodeUITestFixtures}"
swift run --package-path "$ROOT/TranscodeCore" -c release transcodectl fixtures "$OUT"
