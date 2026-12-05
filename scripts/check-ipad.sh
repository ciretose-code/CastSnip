#!/bin/zsh
# Build and test both apps: the Mac suite (scheme CastSnip) and the iPad app's shared tests
# (scheme CastSnip-iPad on an iPad simulator). Run it on every iPad PR.
#   scripts/check-ipad.sh [--ipad-only|--mac-only]
# Env: DERIVED (DerivedData folder), SIM (simulator name or id=<UDID>).
set -uo pipefail
cd "${0:A:h}/.."
DERIVED=${DERIVED:-$HOME/Library/Developer/Xcode/DerivedData/CastSnip-ipad}
SIM=${SIM:-"name=iPad Pro 13-inch (M5),OS=latest"}
mac=1; ipad=1
for a in "$@"; do case $a in --ipad-only) mac=0;; --mac-only) ipad=0;; *) echo "unknown option $a"; exit 2;; esac; done
xcodegen -q || exit 1
LOGS=${TMPDIR:-/tmp}/castsnip-check; mkdir -p "$LOGS"
failed=0   # not `status`: zsh reserves that name and refuses the assignment
run() {   # name, then xcodebuild arguments
  local name=$1; shift
  # netrc: avoids xcodebuild hanging on a Keychain prompt for package downloads.
  xcodebuild "$@" -project CastSnip.xcodeproj -derivedDataPath "$DERIVED" -packageAuthorizationProvider netrc \
    CODE_SIGNING_ALLOWED=NO > "$LOGS/$name.log" 2>&1
  local rc=$?
  echo "== $name (exit $rc, log $LOGS/$name.log)"
  grep -E "error:|Test run with|Executed [0-9]+ tests" "$LOGS/$name.log" | grep -v "^ " | sort -u | tail -6
  (( rc == 0 )) || failed=1
}
(( mac )) && run mac-test test -scheme CastSnip
(( ipad )) && run ipad-build build -scheme CastSnip-iPad -destination 'generic/platform=iOS'
(( ipad )) && run ipad-test test -scheme CastSnip-iPad -destination "platform=iOS Simulator,$SIM"
exit $failed
