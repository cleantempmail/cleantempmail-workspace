#!/bin/bash
# 打正式包并上传到 TestFlight：npm run ios:testflight [-- --no-upload]
# 需要：ios/secrets/ 里的 App Store Connect API 密钥（见 appstore.mjs），没有时用 Xcode 里登录的苹果开发者账号；Config/Local.xcconfig 里填了 DEVELOPMENT_TEAM；
#       App Store Connect 里已经有这个 Bundle ID 的应用（网页上创建一次即可）
set -euo pipefail
cd "$(dirname "$0")/.."
upload=1; [ "${1:-}" = "--no-upload" ] && upload=0
team=$(sed -nE 's/^DEVELOPMENT_TEAM *= *([A-Z0-9]+).*/\1/p' Config/Local.xcconfig 2>/dev/null | tail -1)
[ -n "$team" ] || { echo "先在 ios/Config/Local.xcconfig 里填 DEVELOPMENT_TEAM"; exit 1; }
# 每次上传的构建号都不能重复：用时间，例如 202612231530
build=$(date +%Y%m%d%H%M)
node scripts/bundle-server.mjs
xcodegen generate --quiet
# 打包时先不签名，导出时才用公司的发布证书正式签名：
# 直接用自动签名打包会要求团队里登记过真机，而 TestFlight 不需要
out=build/testflight; rm -rf "$out"; mkdir -p "$out"
xcodebuild -project Mailcabin.xcodeproj -scheme Mailcabin -configuration Release -destination "generic/platform=iOS" \
  -archivePath "$out/Mailcabin.xcarchive" CURRENT_PROJECT_VERSION="$build" \
  CODE_SIGNING_ALLOWED=NO AppIdentifierPrefix="$team." -quiet archive

# 临时签名：只为了把权限写进包里，导出时 Xcode 照着这些权限用发布证书重新签名
app="$out/Mailcabin.xcarchive/Products/Applications/Mailcabin.app"
id=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$app/Info.plist")
sign() { # 包 Bundle-ID 权限模板
  sed -e "s/\$(AppIdentifierPrefix)/$team./g" -e "s/\$(APP_BUNDLE_ID)/$id/g" -e "s/\$(APS_ENVIRONMENT)/production/g" "$3" > "$out/entitlements.plist"
  /usr/libexec/PlistBuddy -c "Add application-identifier string $team.$2" -c "Add com.apple.developer.team-identifier string $team" "$out/entitlements.plist"
  ! grep -q '\$(' "$out/entitlements.plist" || { echo "权限文件里还有没替换的变量："; grep '\$(' "$out/entitlements.plist"; exit 1; }
  codesign --force --sign - --entitlements "$out/entitlements.plist" --generate-entitlement-der "$1"
}
sign "$app/PlugIns/NotificationService.appex" "$id.notifications" NotificationService/NotificationService.entitlements
sign "$app" "$id" Mailcabin/Mailcabin.entitlements
cat > "$out/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$([ $upload = 1 ] && echo upload || echo export)</string>
  <key>teamID</key><string>$team</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict></plist>
PLIST
# 有 API 密钥就用它，不靠 Xcode 里的登录
key=()
if [ -f secrets/appstore.json ]; then
  value() { sed -nE "s/.*\"$1\": *\"([^\"]+)\".*/\1/p" secrets/appstore.json; }
  key=(-authenticationKeyPath "$PWD/secrets/AuthKey_$(value keyId).p8" -authenticationKeyID "$(value keyId)" -authenticationKeyIssuerID "$(value issuerId)")
fi
# Mac 锁屏时读不到钥匙串里 Xcode 的登录信息，会报「App Store Connect access is required」，看着像没登录：等解锁再继续
# （不能写成 ioreg | grep -q：开着 pipefail，grep 提前退出会让 ioreg 报错，锁着也当成没锁）
locked() { [[ $(ioreg -n Root -d1) =~ \"CGSSessionScreenIsLocked\"\ *=\ *Yes ]]; }
if [ -z "${key[*]:-}" ] && locked; then
  echo "Mac 锁着屏，解锁后自动继续……"
  while locked; do sleep 3; done
  sleep 2
fi
xcodebuild -exportArchive -archivePath "$out/Mailcabin.xcarchive" -exportPath "$out/export" -exportOptionsPlist "$out/export.plist" -allowProvisioningUpdates ${key[@]+"${key[@]}"}
echo "完成：构建号 $build$([ $upload = 1 ] && echo '，已上传' || echo '，没有上传')"
