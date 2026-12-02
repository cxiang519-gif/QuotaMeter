#!/bin/sh
# QuotaMeter iOS 构建脚本（自签版）
# 用 Xcode 工程构建未签名产物，再按「先扩展后本体」的顺序 ad-hoc 签名并打包 IPA。
# 产物 .build/QuotaMeterIOS.ipa 可用 AltStore / SideStore 等自签工具安装到自己的 iPhone。
# 需要：装有 Xcode 的 Mac。工程本身不带任何证书与描述文件，签名由安装工具在装机时完成。
set -e
cd "$(dirname "$0")"
mkdir -p .build
rm -rf .xbuild Payload
xcodebuild -project QMApp.xcodeproj -target QMApp \
  -configuration Release -sdk iphoneos \
  CONFIGURATION_BUILD_DIR="$PWD/.xbuild" \
  build
APP=.xbuild/QuotaMeterIOS.app
cp AppIcon*.png "$APP/"
codesign --force --sign - --entitlements Widget/Widget.entitlements \
  "$APP/PlugIns/QuotaWidget.appex"
codesign --force --sign - --entitlements App/App.entitlements "$APP"
mkdir Payload
cp -R "$APP" Payload/
zip -qr .build/QuotaMeterIOS.ipa Payload
rm -rf Payload
echo "Built .build/QuotaMeterIOS.ipa"
