import UIKit
import GoogleMobileAds

/// 广告（AdMob 激励视频与插屏）。通过 `NicePlay.ads` 使用。
///
/// 什么时候能出广告由后台配置决定（新手保护、间隔、每日上限、去广告），SDK 在本地判断。
/// 游戏只需要在合适的时机调用 show，并在玩家每通过一关后调用 `setPassedLevel`。
///
/// AdMob 的应用 ID 要写在游戏的 Info.plist 里（GADApplicationIdentifier），这是 Google 的要求，SDK 没法代填。
@MainActor
public final class NPAds: NSObject {
    private let api: NPAPI
    private let policy: NPAdPolicy
    private let analytics: NPAnalytics
    private let errors: NPErrorReporter
    private let currentUserId: () -> String

    private var started = false
    private var generation = 0
    private var mobileAdsStarting = false
    private var mobileAdsReady = false
    private var rewarded: RewardedAd?
    private var interstitial: InterstitialAd?
    private var loadingRewarded = false
    private var loadingInterstitial = false
    private var rewardedFailures = 0
    private var interstitialFailures = 0
    /// 正在展示的那一次广告的收尾逻辑
    private var showing: Showing?

    private struct Showing {
        let rewardedFormat: Bool
        let placement: String
        var earned = false
        var item = ""
        var amount = 0
        let finish: (Showing, Error?) -> Void
    }

    private var config: NPAdsConfig { policy.config }

    /// 广告状态变化的通知：加载好了、加载失败、开始展示、展示失败、看完激励视频、关闭。在主线程回调。
    public var onAdEvent: ((NPAdEvent) -> Void)?

    private func emit(_ format: String, _ event: String, _ placement: String = "") {
        onAdEvent?(NPAdEvent(format: format, event: event, placement: placement))
    }

    init(api: NPAPI, policy: NPAdPolicy, analytics: NPAnalytics, errors: NPErrorReporter, currentUserId: @escaping () -> String) {
        self.api = api
        self.policy = policy
        self.analytics = analytics
        self.errors = errors
        self.currentUserId = currentUserId
    }

    /// 记下首次启动时间（新手保护按它计时），并在允许时初始化广告 SDK。由 SDK 在同意流程结束后调用。
    func start() {
        guard !started, config.enabled else { return }
        policy.installTime()
        guard Bundle.main.object(forInfoDictionaryKey: "GADApplicationIdentifier") != nil else {
            // 缺这一项时 Google 的 SDK 会直接让应用崩溃，这里拦下来
            NPLog.w("GADApplicationIdentifier is missing in Info.plist, ads are disabled")
            errors.add(type: NPErrorReporter.LogType.ad, code: "NO_APP_ID", message: "GADApplicationIdentifier is missing in Info.plist")
            return
        }
        started = true
        MobileAds.shared.requestConfiguration.testDeviceIdentifiers = config.testDeviceIds
        if mobileAdsReady { preload(); return }
        guard !mobileAdsStarting else { return }
        mobileAdsStarting = true
        MobileAds.shared.start { [weak self] _ in
            Task { @MainActor in
                self?.mobileAdsStarting = false
                self?.mobileAdsReady = true
                self?.preload()
            }
        }
    }

    /// 权限刷新时丢弃上次授权下的素材和请求。正在展示的广告可以正常结算。
    func invalidateConsent() {
        generation += 1
        started = false
        rewarded = nil
        interstitial = nil
        loadingRewarded = false
        loadingInterstitial = false
        rewardedFailures = 0
        interstitialFailures = 0
    }

    /// 玩家已通过的关卡数。每过一关调用一次，用于新手关卡保护；不调用则按 0 关处理，开了关卡保护的游戏将不会出插屏。
    public func setPassedLevel(_ level: Int) {
        policy.passedLevel = level
    }

    /// 激励视频现在能不能播：已加载好，并且没有被每日上限、冷却时间拦下。用来决定“看广告”按钮是否可点。
    public var isRewardedReady: Bool { started && rewarded != nil && policy.checkRewarded() == nil }

    /// 插屏现在能不能出。
    public var isInterstitialReady: Bool { started && interstitial != nil && policy.checkInterstitial() == nil }

    /// 预加载。SDK 会自动调用，游戏一般不用管。
    public func preload() {
        guard started, mobileAdsReady else { return }
        loadRewarded()
        if !policy.adsRemoved { loadInterstitial() }
    }

    private func loadRewarded() {
        guard started, mobileAdsReady, !loadingRewarded, rewarded == nil, !config.rewardedUnitId.isEmpty else { return }
        loadingRewarded = true
        let ticket = generation
        Task {
            guard ticket == generation else { return }
            do {
                let ad = try await RewardedAd.load(with: config.rewardedUnitId, request: Request())
                guard ticket == generation else { return }
                loadingRewarded = false
                rewardedFailures = 0
                rewarded = ad
                emit(NPAdEvent.formatRewarded, NPAdEvent.loaded)
            } catch {
                guard ticket == generation else { return }
                loadingRewarded = false
                rewardedFailures += 1
                reportLoadFailure("REWARDED", error, rewardedFailures)
                emit(NPAdEvent.formatRewarded, NPAdEvent.loadFailed)
                try? await Task.sleep(nanoseconds: retryDelay(rewardedFailures))
                guard ticket == generation else { return }
                loadRewarded()
            }
        }
    }

    private func loadInterstitial() {
        guard started, mobileAdsReady, !loadingInterstitial, interstitial == nil, !config.interstitialUnitId.isEmpty, !policy.adsRemoved else { return }
        loadingInterstitial = true
        let ticket = generation
        Task {
            guard ticket == generation else { return }
            do {
                let ad = try await InterstitialAd.load(with: config.interstitialUnitId, request: Request())
                guard ticket == generation else { return }
                loadingInterstitial = false
                guard !policy.adsRemoved else { return }
                interstitialFailures = 0
                interstitial = ad
                emit(NPAdEvent.formatInterstitial, NPAdEvent.loaded)
            } catch {
                guard ticket == generation else { return }
                loadingInterstitial = false
                interstitialFailures += 1
                reportLoadFailure("INTERSTITIAL", error, interstitialFailures)
                emit(NPAdEvent.formatInterstitial, NPAdEvent.loadFailed)
                try? await Task.sleep(nanoseconds: retryDelay(interstitialFailures))
                guard ticket == generation else { return }
                loadInterstitial()
            }
        }
    }

    /// 加载失败后的重试间隔：10 秒起，每次翻倍，最长 5 分钟。
    private func retryDelay(_ failures: Int) -> UInt64 {
        let seconds = min(300, 10 << min(max(failures - 1, 0), 5))
        return UInt64(seconds) * 1_000_000_000
    }

    private func reportLoadFailure(_ format: String, _ error: Error, _ failures: Int) {
        let code = (error as NSError).code
        NPLog.w("Ad \(format) failed to load: \(code) \(error.localizedDescription)")
        // 无填充（代码 1）很常见，不算错误；其他错误每轮只报第一次，避免刷屏
        if code != 1 && failures == 1 {
            errors.add(type: NPErrorReporter.LogType.ad, code: "\(format)_LOAD_\(code)", message: error.localizedDescription)
        }
    }

    /// 播放激励视频。
    ///
    /// 返回后看 `NPRewardResult.rewarded`：true 表示玩家看完了。
    /// - 由游戏服发奖：把 `rewardId` 交给游戏服，游戏服调 `/sdk/server/v1/ad/reward/claim` 成功后发奖。
    /// - 由客户端发奖：后台开了服务端校验时，先调 `confirmReward` 确认再发；没开则直接发。
    ///
    /// - Parameter placement: 广告位名称（如 "revive"、"double_coins"），只用于数据分析
    /// - Throws: 广告没准备好、被每日上限或冷却拦下时抛错（错误码 `NPErrorCode.ad`）。调用前可以先看 `isRewardedReady`。
    public func showRewarded(placement: String, from presenter: UIViewController? = nil) async throws -> NPRewardResult {
        let block: NPAdPolicy.Block? = started ? policy.checkRewarded() : .disabled
        guard block == nil, showing == nil, let ad = rewarded, let presenter = presenter ?? NPDialogs.topViewController() else {
            if rewarded == nil { preload() }
            throw NPError(NPErrorCode.ad, block.map { "Rewarded ad blocked: \($0.rawValue)" } ?? (showing != nil ? "Another ad is showing" : "Rewarded ad is not ready"))
        }
        rewarded = nil
        let rewardId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let userId = currentUserId()
        if config.serverVerify && !userId.isEmpty {
            let options = ServerSideVerificationOptions()
            options.userIdentifier = userId
            options.customRewardText = rewardId
            ad.serverSideVerificationOptions = options
        }
        let unit = config.rewardedUnitId
        ad.paidEventHandler = { [weak self, weak ad] value in
            let network = ad?.responseInfo.loadedAdNetworkResponseInfo?.adSourceName
            Task { @MainActor in self?.analytics.trackAdRevenue(value: value.value.doubleValue, currency: value.currencyCode, network: network, adUnit: unit, placement: placement) }
        }
        ad.fullScreenContentDelegate = self
        return try await withCheckedThrowingContinuation { continuation in
            showing = Showing(rewardedFormat: true, placement: placement) { [weak self] state, error in
                self?.loadRewarded()
                if let error = error {
                    continuation.resume(throwing: NPError(NPErrorCode.ad, "Rewarded ad failed to show: \((error as NSError).code) \(error.localizedDescription)"))
                } else {
                    self?.policy.recordRewardedShown()
                    continuation.resume(returning: NPRewardResult(rewarded: state.earned, rewardId: rewardId, rewardItem: state.item, rewardAmount: state.amount))
                }
            }
            ad.present(from: presenter) { [weak self, weak ad] in
                guard let reward = ad?.adReward else { return }
                self?.showing?.earned = true
                self?.showing?.item = reward.type
                self?.showing?.amount = reward.amount.intValue
            }
        }
    }

    /// 向服务器确认一次激励视频已通过 AdMob 的服务端校验。给“客户端发奖、后台开了服务端校验”的游戏用。
    /// AdMob 的回调通常在看完后几秒内到达，这里最多等约 10 秒；返回的 `verified` 为 true 才发奖。
    public func confirmReward(rewardId: String) async throws -> NPAdRewardStatus {
        var status = try await api.adRewardStatus(rewardId: rewardId)
        var attempts = 0
        while !status.verified && attempts < 6 {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            status = try await api.adRewardStatus(rewardId: rewardId)
            attempts += 1
        }
        return status
    }

    /// 展示插屏。被策略拦下（新手保护、间隔、每日上限、已买去广告）或广告没准备好时不展示，返回 false；
    /// 展示并关闭后返回 true。游戏在关卡结束等自然停顿处调用即可，不需要自己计时。
    ///
    /// - Parameter placement: 广告位名称（如 "level_end"），只用于数据分析
    @discardableResult
    public func showInterstitial(placement: String, from presenter: UIViewController? = nil) async -> Bool {
        let block: NPAdPolicy.Block? = started ? policy.checkInterstitial() : .disabled
        guard block == nil, showing == nil, let ad = interstitial, let presenter = presenter ?? NPDialogs.topViewController() else {
            NPLog.i("Interstitial skipped: \(block?.rawValue ?? (showing != nil ? "another ad is showing" : "not ready"))")
            if interstitial == nil && block == nil { preload() }
            return false
        }
        interstitial = nil
        let unit = config.interstitialUnitId
        ad.paidEventHandler = { [weak self, weak ad] value in
            let network = ad?.responseInfo.loadedAdNetworkResponseInfo?.adSourceName
            Task { @MainActor in self?.analytics.trackAdRevenue(value: value.value.doubleValue, currency: value.currencyCode, network: network, adUnit: unit, placement: placement) }
        }
        ad.fullScreenContentDelegate = self
        return await withCheckedContinuation { continuation in
            showing = Showing(rewardedFormat: false, placement: placement) { [weak self] _, error in
                self?.loadInterstitial()
                continuation.resume(returning: error == nil)
            }
            ad.present(from: presenter)
        }
    }

    /// 玩家买了去广告后丢掉已加载的插屏。
    func onAdsRemovedChanged(_ removed: Bool) {
        policy.adsRemoved = removed
        if removed { interstitial = nil }
    }

    private func finishShowing(_ error: Error?) {
        guard let state = showing else { return }
        showing = nil
        if let error = error {
            errors.add(type: NPErrorReporter.LogType.ad, code: "\(state.rewardedFormat ? "REWARDED" : "INTERSTITIAL")_SHOW_\((error as NSError).code)",
                       message: error.localizedDescription, detail: "placement=\(state.placement)")
        }
        let format = state.rewardedFormat ? NPAdEvent.formatRewarded : NPAdEvent.formatInterstitial
        if error == nil {
            if state.rewardedFormat && state.earned {
                analytics.builtin(NPEvents.adRewarded, ["placement": state.placement])
                emit(format, NPAdEvent.rewarded, state.placement)
            }
            emit(format, NPAdEvent.closed, state.placement)
        } else {
            emit(format, NPAdEvent.showFailed, state.placement)
        }
        state.finish(state, error)
    }
}

extension NPAds: FullScreenContentDelegate {
    public nonisolated func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in
            guard let state = self.showing else { return }
            if !state.rewardedFormat {
                self.policy.recordInterstitialShown()
                self.analytics.builtin(NPEvents.adInterstitialShown, ["placement": state.placement])
            }
            self.emit(state.rewardedFormat ? NPAdEvent.formatRewarded : NPAdEvent.formatInterstitial, NPAdEvent.shown, state.placement)
        }
    }

    public nonisolated func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in self.finishShowing(nil) }
    }

    public nonisolated func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        Task { @MainActor in self.finishShowing(error) }
    }
}
