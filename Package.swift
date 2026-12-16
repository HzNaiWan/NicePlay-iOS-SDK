// swift-tools-version:5.9
import PackageDescription

// NicePlayCore 是纯 Swift 的协议核心，只依赖 Foundation，在 macOS 和 Linux 上都能编译和跑测试。
// NicePlaySDK（登录、内购、广告等，依赖 UIKit、StoreKit 和各渠道的 SDK）只在苹果系统上参与构建。
var products: [Product] = [
    .library(name: "NicePlayCore", targets: ["NicePlayCore"]),
]
var dependencies: [Package.Dependency] = []
var targets: [Target] = [
    .target(name: "NicePlayCore", path: "Sources/NicePlayCore", resources: [.process("PrivacyInfo.xcprivacy")]),
    .testTarget(name: "NicePlayCoreTests", dependencies: ["NicePlayCore"], path: "Tests/NicePlayCoreTests"),
]

// `swift build` / `swift test` 在 Mac 上是给 macOS 编译的，而各渠道的 SDK 只有 iOS 版本，带上 NicePlaySDK 会编译失败。
// 所以命令行跑协议核心的测试时用 NICEPLAY_CORE_ONLY=1 swift test；Xcode / xcodebuild 给 iOS 编译时不用设。
let coreOnly = Context.environment["NICEPLAY_CORE_ONLY"] != nil

#if os(macOS)
if !coreOnly {
products.append(.library(name: "NicePlaySDK", targets: ["NicePlaySDK"]))
dependencies += [
    .package(url: "https://github.com/googleads/swift-package-manager-google-mobile-ads.git", from: "13.0.0"),
    .package(url: "https://github.com/googleads/swift-package-manager-google-user-messaging-platform.git", from: "3.0.0"),
    .package(url: "https://github.com/google/GoogleSignIn-iOS.git", from: "8.0.0"),
    .package(url: "https://github.com/facebook/facebook-ios-sdk.git", from: "18.0.0"),
    .package(url: "https://github.com/tiktok/tiktok-opensdk-ios.git", from: "2.3.0"),
    .package(url: "https://github.com/adjust/ios_sdk.git", from: "5.0.0"),
]
targets.append(.target(
    name: "NicePlaySDK",
    dependencies: [
        "NicePlayCore",
        .product(name: "GoogleMobileAds", package: "swift-package-manager-google-mobile-ads"),
        .product(name: "GoogleUserMessagingPlatform", package: "swift-package-manager-google-user-messaging-platform"),
        .product(name: "GoogleSignIn", package: "GoogleSignIn-iOS"),
        .product(name: "FacebookLogin", package: "facebook-ios-sdk"),
        .product(name: "TikTokOpenAuthSDK", package: "tiktok-opensdk-ios"),
        .product(name: "TikTokOpenSDKCore", package: "tiktok-opensdk-ios"),
        .product(name: "AdjustSdk", package: "ios_sdk"),
    ],
    path: "Sources/NicePlaySDK",
    resources: [.process("PrivacyInfo.xcprivacy")]
))
}
#endif

let package = Package(
    name: "NicePlay",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: products,
    dependencies: dependencies,
    targets: targets
)
