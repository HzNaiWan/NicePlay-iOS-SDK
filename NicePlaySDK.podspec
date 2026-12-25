Pod::Spec.new do |s|
  s.name = 'NicePlaySDK'
  s.version = '0.3.12'
  s.summary = 'NICEPLAY game SDK for iOS'
  s.homepage = 'https://github.com/HzNaiWan/NicePlay-iOS'
  s.license = { :type => 'Proprietary' }
  s.author = 'NICEPLAY'
  s.source = { :git => 'https://github.com/HzNaiWan/NicePlay-iOS.git', :tag => s.version.to_s }
  s.ios.deployment_target = '15.0'
  s.swift_version = '5.9'
  s.static_framework = true
  s.vendored_frameworks = 'SPM/NicePlaySDK.xcframework'
  s.resource_bundles = { 'NicePlaySDKPrivacy' => ['Link/PrivacyInfo.xcprivacy'] }
  s.frameworks = 'StoreKit', 'AuthenticationServices', 'AppTrackingTransparency', 'Security'
  s.dependency 'Google-Mobile-Ads-SDK', '~> 13.0'
  s.dependency 'GoogleUserMessagingPlatform', '~> 3.0'
  s.dependency 'GoogleSignIn', '>= 8.0'
  s.dependency 'FBSDKLoginKit', '>= 18.0'
  s.dependency 'TikTokOpenSDKCore', '>= 2.3'
  s.dependency 'TikTokOpenAuthSDK', '>= 2.3'
  s.dependency 'Adjust', '~> 5.0'
end
