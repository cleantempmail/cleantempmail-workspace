#!/bin/bash
# 批量截图：ios/dev/screens.sh 模拟器UDID 输出目录 语言(zh-Hans|en) 外观(light|dark) 页面…
# 先用假 Cloudflare 或演示邮箱登录好，再运行；MAILCABIN_FAKE 会原样传给应用
set -euo pipefail
u=$1 out=$2 lang=$3 look=$4; shift 4
mkdir -p "$out"
xcrun simctl ui "$u" appearance "$look"
for page in "$@"; do
  xcrun simctl terminate "$u" com.cleantempmail.mailcabin 2>/dev/null || true
  SIMCTL_CHILD_MAILCABIN_SCREEN=$page SIMCTL_CHILD_MAILCABIN_FAKE=${MAILCABIN_FAKE:-} xcrun simctl launch "$u" com.cleantempmail.mailcabin -AppleLanguages "($lang)" >/dev/null
  sleep "${WAIT:-2.5}"
  xcrun simctl io "$u" screenshot --type=png "$out/$page.png" >/dev/null 2>&1
done
