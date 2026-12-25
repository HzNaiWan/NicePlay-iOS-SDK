// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "NicePlay",
    platforms: [.iOS(.v15)],
    products: [.library(name: "NicePlaySDK", targets: ["NicePlaySDK", "NicePlayDependencies"])],
    dependencies: [
        .package(url: "https://github.com/googleads/swift-package-manager-google-mobile-ads.git", exact: "13.13.0"),
        .package(url: "https://github.com/googleads/swift-package-manager-google-user-messaging-platform.git", exact: "3.1.0"),
        .package(url: "https://github.com/google/GoogleSignIn-iOS.git", exact: "8.0.0"),
        .package(url: "https://github.com/facebook/facebook-ios-sdk.git", exact: "18.1.1"),
        .package(url: "https://github.com/tiktok/tiktok-opensdk-ios.git", exact: "2.5.0"),
        .package(url: "https://github.com/adjust/ios_sdk.git", exact: "5.9.0")
    ],
    targets: [
        .binaryTarget(name: "NicePlaySDK", path: "SPM/NicePlaySDK.xcframework"),
        .target(name: "NicePlayDependencies", dependencies: [
            "NicePlaySDK",
            .product(name: "GoogleMobileAds", package: "swift-package-manager-google-mobile-ads"),
            .product(name: "GoogleUserMessagingPlatform", package: "swift-package-manager-google-user-messaging-platform"),
            .product(name: "GoogleSignIn", package: "GoogleSignIn-iOS"),
            .product(name: "FacebookLogin", package: "facebook-ios-sdk"),
            .product(name: "TikTokOpenAuthSDK", package: "tiktok-opensdk-ios"),
            .product(name: "TikTokOpenSDKCore", package: "tiktok-opensdk-ios"),
            .product(name: "AdjustSdk", package: "ios_sdk")
        ], path: "Link", resources: [.process("PrivacyInfo.xcprivacy")])
    ]
)
