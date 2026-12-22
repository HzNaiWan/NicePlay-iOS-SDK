import Foundation

/// 广告位和内购商品分别下发，只有两者都可用时才能展示纯免广告销售入口。
public extension NPAdsConfig {
    /// No binding or no verified list leaves an existing removal intact.
    func removalStatus(owned: Set<String>?) -> Bool? {
        guard !removeAdsProductCode.isEmpty, let owned else { return nil }
        return owned.contains(removeAdsProductCode)
    }

    var matchesInstalledApp: Bool {
        matchesApp(Bundle.main.object(forInfoDictionaryKey: "GADApplicationIdentifier") as? String)
    }

    func matchesApp(_ installed: String?) -> Bool {
        NPStartupPolicy.validAdMobAppID(installed) && (admobAppId.isEmpty || installed == admobAppId)
    }

    var hasForcedPlacement: Bool {
        enabled && [interstitialUnitId, bannerUnitId, appOpenUnitId].contains {
            $0.range(of: #"\Aca-app-pub-[0-9]{16}/[0-9]{10}\z"#, options: .regularExpression) != nil
        }
    }

    /// 发布前自检。只有激励视频的游戏仍可展示激励，不具备纯免广告销售条件。
    func configurationIssue(installed: String?, umpRequired: Bool) -> NPSupportCode? {
        if enabled || umpRequired {
            if !NPStartupPolicy.validAdMobAppID(installed) { return .missingAdMobId }
            if !matchesApp(installed) { return .appIdMismatch }
        }
        if !removeAdsProductCode.isEmpty && !hasForcedPlacement { return .missingForcedAds }
        return nil
    }

    func canOfferRemoveAds(installed: String?, mayRequestAds: Bool, online: Bool, products: [NPProduct],
                           entitlements: Set<String>?) -> Bool {
        guard online, mayRequestAds, matchesApp(installed), hasForcedPlacement, !removeAdsProductCode.isEmpty,
              let entitlements, !entitlements.contains(removeAdsProductCode) else { return false }
        let bound = products.filter { $0.productCode == removeAdsProductCode }
        guard bound.count == 1, let product = bound.first, product.type == 2, !product.owned,
              product.appleProductId.range(of: #"\A[A-Za-z0-9._-]{1,100}\z"#, options: .regularExpression) != nil,
              !product.localizedPrice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return true
    }
}
