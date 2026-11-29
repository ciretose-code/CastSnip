#!/bin/zsh
# Build the iPad app and install it on an iPad over the network (or USB).
# The iPad must be unlocked, on the same network, paired, with Developer Mode on.
# Signing comes from Configs/Local.xcconfig (CASTSNIP_IPAD_TEAM, CASTSNIP_IPAD_BUNDLE_ID).
#   scripts/install-ipad.sh [--launch] [--no-build]
# Env: DEVICE (UDID or name), CONFIG (Debug|Release), DERIVED (DerivedData folder).
set -euo pipefail
cd "${0:A:h}/.."
DEVICE=${DEVICE:?set DEVICE to the UDID or name from xcrun devicectl list devices}
CONFIG=${CONFIG:-Release}
DERIVED=${DERIVED:-$HOME/Library/Developer/Xcode/DerivedData/CastSnip-ipad}
launch=0; build=1
for a in "$@"; do case $a in --launch) launch=1;; --no-build) build=0;; *) echo "unknown option $a"; exit 2;; esac; done

devices=$(xcrun devicectl list devices 2>/dev/null || true)
if ! print -r -- "$devices" | grep -Eq "$DEVICE.*(available|connected)"; then
  echo "iPad $DEVICE is not available. Unlock it, keep it on the same Wi-Fi, or plug it in by USB."; exit 1
fi
if (( build )); then
  xcodegen -q
  # netrc: avoids xcodebuild hanging on a Keychain prompt for package downloads.
  xcodebuild -project CastSnip.xcodeproj -scheme CastSnip-iPad -configuration "$CONFIG" \
    -destination "generic/platform=iOS" -derivedDataPath "$DERIVED" \
    -packageAuthorizationProvider netrc -allowProvisioningUpdates build | grep -E "error:|BUILD" || true
fi
APP="$DERIVED/Build/Products/$CONFIG-iphoneos/CastSnip.app"
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$APP/Info.plist")
xcrun devicectl device install app --device "$DEVICE" "$APP"
(( launch )) && xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID"
echo "Installed $BUNDLE_ID on $DEVICE"
