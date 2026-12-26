#!/bin/zsh
# Local build/test/install. Signs the Mac app with one stable Developer ID so
# macOS keeps its Screen Recording and Accessibility grants across rebuilds.
#   ./dev.sh test | mac | ios | sim
#   ./dev.sh ipad <UDID>   sign, install and open on a plugged-in iPad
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
  ipad) APP=$DD-ipad/Build/Products/Release-iphoneos/OpenSidecariOS.app
        xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecariOS -configuration Release -destination "id=${2:?UDID}" -derivedDataPath $DD-ipad ARCHS=arm64 \
          CODE_SIGN_STYLE=Automatic "DEVELOPMENT_TEAM=${TEAM:-2DLLHX85H5}" -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
        xcrun devicectl device install app --device "$2" "$APP"
        xcrun devicectl device process launch --device "$2" com.ac0rdj.opendisplay.ipad ;;
  *) echo "usage: $0 test|mac|ios|sim|ipad"; exit 2 ;;
esac
