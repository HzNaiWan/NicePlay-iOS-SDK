#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
for tool in xcodebuild xcodegen pod swift python3; do
  command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done
unset NP_BASE_URL NP_MOCK_STORE_CTL NP_APP_ID NP_APP_KEY NICEPLAY_CORE_ONLY
NICEPLAY_CORE_ONLY=1 swift test --package-path .. --skip LiveServerTests
python3 -B binary.py
