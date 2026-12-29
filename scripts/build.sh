#!/usr/bin/env bash
# Buduje niepodpisana IPA przez xtool (WSL Debian).
set -e
source /root/.local/share/swiftly/env.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
xtool dev build -c release --ipa > /root/build-v2.log 2>&1 || { tail -c 3000 /root/build-v2.log | tr '\r' '\n' | tail -40; exit 1; }
grep -a -n -E 'error:|warning:' /root/build-v2.log | grep -v 'const-gather' | head -20 || true
tail -c 300 /root/build-v2.log | tr '\r' '\n' | tail -6
ls -la "$ROOT/xtool/IOSCAM.ipa" 2>/dev/null || ls -la "$ROOT/xtool/"*.ipa
