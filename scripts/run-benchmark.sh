#!/usr/bin/env bash
# One-shot power benchmark for the README. Run from the repo root:
#   sudo ./scripts/run-benchmark.sh <video> [<video> ...]
# Plug in to power, hide your windows so the desktop is visible, then don't
# touch the Mac until it says "done" (about 1 minute per video, plus 30 s).
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $EUID -ne 0 ]]; then echo "Run with sudo (powermetrics needs it)."; exit 1; fi
if [[ $# -eq 0 ]]; then echo "usage: sudo $0 <video> [<video> ...]"; exit 2; fi

mkdir -p benchmarks
stamp=$(date +%Y-%m-%d-%H%M)
python3 scripts/benchmark.py --loomwall build/Loomwall.app "$@" \
  --seconds 30 --warmup 5 \
  --json "benchmarks/$stamp.json" --markdown "benchmarks/$stamp.md"
chown -R "${SUDO_USER:-$USER}" benchmarks

echo
cat "benchmarks/$stamp.md"
echo
echo "done"
