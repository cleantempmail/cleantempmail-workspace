#!/bin/bash
# 商店截图的原始画面：ios/store/shots.sh 模拟器UDID 名字(iphone|ipad|duo)
# duo：先把 iPhone Duo 模拟器展开、横着放，拍的是内屏
# 先编译开发版（npm run ios:build）。用的是内置演示邮箱，不联网；接着用 store/compose.mjs 加上标题
set -euo pipefail
cd "$(dirname "$0")/.."
u=$1 out=build/store/raw/$2 app=com.cleantempmail.mailcabin
xcrun simctl install "$u" DerivedData/Build/Products/Debug-iphonesimulator/Mailcabin.app
screen=(); [ "$2" = duo ] && screen=(--display=3 --mask=ignored) # Duo 有两块屏，3 是内屏
split() { [ "$2" = iphone ] || echo "$1"; } # 分栏的设备上，列表旁边打开一封信
shot() { # 语言 外观 文件名 页面 会话
  mkdir -p "$out/$1"
  xcrun simctl ui "$u" appearance "$2"
  xcrun simctl terminate "$u" $app 2>/dev/null || true
  SIMCTL_CHILD_MAILCABIN_STORE=1 SIMCTL_CHILD_MAILCABIN_SCREEN=$4 SIMCTL_CHILD_MAILCABIN_THREAD=$5 xcrun simctl launch "$u" $app -AppleLanguages "($1)" >/dev/null
  sleep "${WAIT:-5}"
  xcrun simctl io "$u" screenshot ${screen[@]+"${screen[@]}"} --type=png "$out/$1/$3.png" >/dev/null 2>&1
}
xcrun simctl status_bar "$u" override --time "$(date +%H:%M)" --batteryState discharging --batteryLevel 100 --wifiBars 3 --cellularBars 4 --operatorName ""
for lang in zh-Hans en; do
  shot $lang light inbox "" "$(split team "$2")"
  shot $lang light setup setup ""
  shot $lang light thread "" quote
  shot $lang light addresses addresses ""
  shot $lang dark dark "" "$(split order "$2")"
done
xcrun simctl ui "$u" appearance light
xcrun simctl status_bar "$u" clear
