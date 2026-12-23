#!/bin/bash
# 打包邮箱服务、生成工程并编译到模拟器：npm run ios:build [-- 模拟器 UDID]
set -euo pipefail
cd "$(dirname "$0")/.."
node scripts/bundle-server.mjs
xcodegen generate --quiet
dest="generic/platform=iOS Simulator"
[ -n "${1:-}" ] && dest="platform=iOS Simulator,id=$1"
xcodebuild -project Mailcabin.xcodeproj -scheme Mailcabin -configuration Debug -destination "$dest" -derivedDataPath DerivedData -quiet build
echo "已编译：ios/DerivedData/Build/Products/Debug-iphonesimulator/Mailcabin.app"
