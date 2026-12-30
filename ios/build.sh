#!/bin/sh
# QuotaMeter iOS build — Xcode project path (xcodebuild).
# Products are built unsigned (CODE_SIGNING_ALLOWED=NO in the
# project), then ad-hoc signed WITH entitlements exactly like the
# swiftc flow, so AltSign sees the requested App Group.
cd ~/path/to/QuotaMeter || exit 1
mkdir -p ~/Library/Logs
{
  echo "build-xcode $(date '+%Y-%m-%d %H:%M:%S')"
  CUR=$(cksum < .build_trigger)
  OLD=$(cat .build_stamp 2>/dev/null)
  if [ "$CUR" = "$OLD" ]; then echo "skip: trigger unchanged"; exit 0; fi
  rm -rf .xbuild
  xcodebuild -project QMXcode/QMApp.xcodeproj -target QMApp \
    -configuration Release -sdk iphoneos \
    CONFIGURATION_BUILD_DIR="$PWD/.xbuild" \
    build > ~/Library/Logs/qm_xcodebuild.log 2>&1
  echo "xcodebuild exit=$?"
  tail -3 ~/Library/Logs/qm_xcodebuild.log
  APP=.xbuild/QuotaMeterIOS.app
  if [ -d "$APP" ] && [ -d "$APP/PlugIns/QuotaWidget.appex" ]; then
    cp AppIcon*.png "$APP/"
    codesign --force --sign - --entitlements Widget.entitlements \
      "$APP/PlugIns/QuotaWidget.appex"
    echo "widget codesign exit=$?"
    codesign --force --sign - --entitlements App.entitlements "$APP"
    echo "app codesign exit=$?"
    codesign -d --entitlements - "$APP" 2>&1 | grep -A2 application-groups
    rm -rf Payload .build
    mkdir Payload .build
    cp -R "$APP" Payload/
    zip -qr .build/QuotaMeterIOS.ipa Payload
    echo "ipa exit=$?"
    ls -la .build/QuotaMeterIOS.ipa
    echo "$CUR" > .build_stamp
  else
    echo "xcode products missing:"
    ls .xbuild 2>/dev/null
    grep -m5 "error:" ~/Library/Logs/qm_xcodebuild.log
  fi
} >> ~/Library/Logs/quotameter_ios_build.log 2>&1
