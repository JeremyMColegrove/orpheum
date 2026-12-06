#!/usr/bin/env bash
# Incremental check that reuses Xcode's own DerivedData (what Xcode already built), at low CPU
# priority. For the full from-scratch run on every platform, use scripts/test.sh.
#
#   scripts/quick-check.sh                    lint + build MacApp, TVApp, iOSApp
#   scripts/quick-check.sh PlaybackKit AppCore   ... and run those packages' tests on macOS
#   APPS=MacApp scripts/quick-check.sh        build only the listed apps
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

DERIVED=$(ls -dt ~/Library/Developer/Xcode/DerivedData/Orpheum-* 2>/dev/null | head -1)
[[ -z "$DERIVED" ]] && { echo "error: build once in Xcode first (no Orpheum DerivedData)." >&2; exit 1; }

xc() { nice -n 15 xcodebuild -project Orpheum.xcodeproj -derivedDataPath "$DERIVED" -jobs 4 -quiet "$@"; }
status=0
run() { local name="$1"; shift; printf '%-40s' "$name"; if "$@" >/tmp/orpheum-quick.log 2>&1; then echo ok; else
  echo FAIL; grep -E 'error:|✘' /tmp/orpheum-quick.log | sort -u | head -20 | sed 's/^/    /'; status=1; fi; }

run "lint" scripts/lint-boundaries.sh
for pkg in "$@"; do
  run "$pkg: test (macOS)" xc test -scheme "$pkg" -destination 'platform=macOS' -parallel-testing-enabled NO
done
for app in ${APPS:-MacApp TVApp iOSApp}; do
  case $app in
    MacApp) dest='generic/platform=macOS' ;;
    TVApp)  dest='generic/platform=tvOS' ;;
    iOSApp) dest='generic/platform=iOS Simulator' ;;
  esac
  run "$app: build" xc build -scheme "$app" -destination "$dest"
done
exit $status
