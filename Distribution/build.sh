#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
tools=(xcodebuild xcodegen swift python3)
if [[ $# == 0 ]]; then
  tools+=(pod)
elif [[ $# != 1 || $1 != "--spm-only" ]]; then
  echo 'Usage: build.sh [--spm-only]' >&2
  exit 2
fi
for tool in "${tools[@]}"; do
  command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done
unset NP_BASE_URL NP_MOCK_STORE_CTL NP_APP_ID NP_APP_KEY NICEPLAY_CORE_ONLY
NICEPLAY_CORE_ONLY=1 swift test --package-path .. --skip LiveServerTests
python3 -B binary.py "$@"
