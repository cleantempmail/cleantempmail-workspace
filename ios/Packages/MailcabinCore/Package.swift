// swift-tools-version: 6.0
import PackageDescription

// 授权、部署、收发、推送登记：不含界面，可以在 Mac 上直接测试（swift test）
let package = Package(
    name: "MailcabinCore",
    defaultLocalization: "zh-Hans",
    platforms: [.iOS("17.4"), .macOS(.v14)],
    products: [.library(name: "MailcabinCore", targets: ["MailcabinCore"])],
    targets: [
        .target(name: "MailcabinCore"),
        .testTarget(name: "MailcabinCoreTests", dependencies: ["MailcabinCore"]),
    ]
)
