#!/bin/zsh
# Local build/test/install. Signs the Mac app with one stable Developer ID so
# macOS keeps its Screen Recording and Accessibility grants across rebuilds.
#   ./dev.sh test | mac | ios | sim
set -e
cd "$(dirname "$0")"
./generate.sh > /dev/null
DD=build/dd   # one per platform, so the builds can run side by side
ARCH=(ONLY_ACTIVE_ARCH=YES ARCHS=arm64)
SIGN=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=Developer ID Application")
case "$1" in
  test) xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMac -derivedDataPath $DD-mac $ARCH $SIGN test ;;
  mac)  xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMac -configuration Release -derivedDataPath $DD-mac $ARCH $SIGN build ;;
  ios)  xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecariOS -configuration Release -destination generic/platform=iOS -derivedDataPath $DD-$1 $ARCH CODE_SIGNING_ALLOWED=NO build ;;
  sim)  xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecariOS -destination 'generic/platform=iOS Simulator' -derivedDataPath $DD-$1 $ARCH CODE_SIGNING_ALLOWED=NO build ;;
  *) echo "usage: $0 test|mac|ios|sim"; exit 2 ;;
esac
