#if canImport(NicePlayCore)
@_spi(NativeCallbacks) import NicePlayCore
#endif
import UIKit
import GoogleMobileAds

/// 广告（AdMob 激励视频、插屏、横幅与开屏）。通过 `NicePlay.ads` 使用。
///
/// 什么时候能出广告由后台配置决定（新手保护、间隔、每日上限、去广告），SDK 在本地判断。
/// 游戏只需要在合适的时机调用 show，并在玩家每通过一关后调用 `setPassedLevel`。
///
/// 需要广告时在游戏的 Info.plist 填写 GADApplicationIdentifier。未配置时不启动 Google Mobile Ads。
@MainActor
public final class NPAds: NSObject {
    private let api: NPAPI
    private let policy: NPAdPolicy
    private let analytics: NPAnalytics
    private let errors: NPErrorReporter
    private let currentUserId: () -> String

    private var started = false
    private var generation = 0
    private var activeSession: NPAdSession?
    private var session: NPAdSession {
        NPAdSession(generation: generation, userId: currentUserId(), token: api.client.token)
    }
    private var canDeliver: Bool { started && activeSession == session && NicePlay.privacy.canRequestAds }
    private var mayShowRewarded: Bool { canDeliver && session.canReward(serverVerify: config.serverVerify) }
    private var mayShowForced: Bool {
        canDeliver && !policy.adsRemoved &&
            (config.removeAdsProductCode.isEmpty || NicePlay.pay.entitlementsReady)
    }

    /// 查询完商品和当前玩家权益后读取。未满足条件时宿主应隐藏纯免广告销售入口。
    public var canOfferRemoveAds: Bool {
        mayShowForced && NicePlay.pay.canOfferRemoveAds(config, mayRequestAds: NicePlay.privacy.canRequestAds)
    }

    private var mobileAdsStarting = false
    private var mobileAdsReady = false
    private var rewarded: RewardedAd?
    private var interstitial: InterstitialAd?
    private var banner: BannerView?
    private var bannerPlacement = ""
    private var bannerCompletion: CheckedContinuation<Bool, Never>?
    private var bannerTimeout: Task<Void, Never>?
    private var appOpen: AppOpenAd?
    private var appOpenPolicy = NPAppOpenPolicy()
    private var openLoadedAt: TimeInterval = 0
    private var displayTicket = 0
    private var loadingOpen = false
    private var loadingRewarded = false
    private var loadingInterstitial = false
    private var rewardedFailures = 0
    private var interstitialFailures = 0
    /// 正在展示的那一次广告的收尾逻辑
    private var showing: Showing?

    private struct Showing {
        var playback: NPAdPlayback
        let format: String
        var rewardedFormat: Bool { format == NPAdEvent.formatRewarded }
        let placement: String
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
        if started && activeSession != session { invalidateConsent() }
        guard !started, config.enabled, NPStartupPolicy.hasAdMobAppID,
              config.matchesInstalledApp, NicePlay.privacy.canRequestAds else { return }
        policy.installTime()
        activeSession = session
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

    /// 撤回、换号或退出时一次性结束等待。旧委托随后到达时不再影响下一次展示。
    func invalidateConsent() {
        generation += 1
        started = false
        activeSession = nil
        let interrupted = showing
        showing = nil
        clearDisplayAds()
        rewarded = nil
        interstitial = nil
        loadingRewarded = false
        loadingInterstitial = false
        rewardedFailures = 0
        interstitialFailures = 0
        if let state = interrupted { interrupt(state) }
    }

    private func interrupt(_ state: Showing) {
        if state.playback.presented { emit(state.format, NPAdEvent.closed, state.placement) }
        state.finish(state, NPError(NPErrorCode.ad, "Ad session changed"))
    }

    private func reportRevenue(_ id: ObjectIdentifier, value: AdValue, network: String?, unit: String, placement: String) {
        let active = session
        guard canDeliver, showing?.playback.acceptRevenue(id, active) == true else { return }
        analytics.trackAdRevenue(value: value.value.doubleValue, currency: value.currencyCode,
                                 network: network, adUnit: unit, placement: placement)
    }

    /// 玩家已通过的关卡数。每过一关调用一次，用于新手关卡保护；不调用则按 0 关处理，开了关卡保护的游戏将不会出插屏。
    public func setPassedLevel(_ level: Int) {
        policy.passedLevel = level
    }

    /// 激励视频现在能不能播：已加载好，并且没有被每日上限、冷却时间拦下。用来决定“看广告”按钮是否可点。
    public var isRewardedReady: Bool { mayShowRewarded && showing == nil && rewarded != nil && policy.checkRewarded() == nil }

    /// 插屏现在能不能出。
    public var isInterstitialReady: Bool { mayShowForced && showing == nil && interstitial != nil && policy.checkInterstitial() == nil }

    /// 预加载。SDK 会自动调用，游戏一般不用管。
    public func preload() {
        guard started, mobileAdsReady else { return }
        loadRewarded()
        if mayShowForced { loadInterstitial() }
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
        guard started, mobileAdsReady, !loadingInterstitial, interstitial == nil, !config.interstitialUnitId.isEmpty, mayShowForced else { return }
        loadingInterstitial = true
        let ticket = generation
        Task {
            guard ticket == generation else { return }
            do {
                let ad = try await InterstitialAd.load(with: config.interstitialUnitId, request: Request())
                guard ticket == generation else { return }
                loadingInterstitial = false
                guard mayShowForced else { return }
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
        NPLog.w("Ad \(format) failed to load, code \(code)")
        // 无填充（代码 1）很常见，不算错误；其他错误每轮只报第一次，避免刷屏
        if code != 1 && failures == 1 {
            errors.add(type: NPErrorReporter.LogType.ad, code: "\(format)_LOAD_\(code)", message: "Ad load failed")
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
        let block: NPAdPolicy.Block? = mayShowRewarded ? policy.checkRewarded() : .disabled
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
        let id = ObjectIdentifier(ad)
        ad.paidEventHandler = { [weak self, weak ad] value in
            let network = ad?.responseInfo.loadedAdNetworkResponseInfo?.adSourceName
            Task { @MainActor in self?.reportRevenue(id, value: value, network: network, unit: unit, placement: placement) }
        }
        ad.fullScreenContentDelegate = self
        return try await withCheckedThrowingContinuation { continuation in
            showing = Showing(playback: NPAdPlayback(ad: ad, session: session), format: NPAdEvent.formatRewarded, placement: placement) { [weak self] state, error in
                self?.loadRewarded()
                if let error = error {
                    continuation.resume(throwing: NPError(NPErrorCode.ad, "Rewarded ad failed to show: \((error as NSError).code) \(error.localizedDescription)"))
                } else {
                    self?.policy.recordRewardedShown()
                    continuation.resume(returning: NPRewardResult(rewarded: state.playback.earned, rewardId: rewardId, rewardItem: state.item, rewardAmount: state.amount))
                }
            }
            ad.present(from: presenter) { [weak self, weak ad] in
                guard let self, self.canDeliver, let reward = ad?.adReward else { return }
                let active = self.session
                guard self.showing?.playback.acceptReward(id, active) == true else { return }
                self.showing?.item = reward.type
                self.showing?.amount = reward.amount.intValue
            }
        }
    }

    /// 向服务器确认一次激励视频已通过 AdMob 的服务端校验。给“客户端发奖、后台开了服务端校验”的游戏用。
    /// AdMob 的回调通常在看完后几秒内到达，这里最多等约 10 秒；返回的 `verified` 为 true 才发奖。
    public func confirmReward(rewardId: String) async throws -> NPAdRewardStatus {
        let owner = session
        func checkOwner() throws {
            guard owner == session else { throw NPError(NPErrorCode.ad, "Reward session changed") }
        }
        var status = try await api.adRewardStatus(rewardId: rewardId)
        try checkOwner()
        var attempts = 0
        while !status.verified && attempts < 6 {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try checkOwner()
            status = try await api.adRewardStatus(rewardId: rewardId)
            try checkOwner()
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
        let block: NPAdPolicy.Block? = mayShowForced ? policy.checkInterstitial() : .disabled
        guard block == nil, showing == nil, let ad = interstitial, let presenter = presenter ?? NPDialogs.topViewController() else {
            NPLog.i("Interstitial skipped: \(block?.rawValue ?? (showing != nil ? "another ad is showing" : "not ready"))")
            if interstitial == nil && block == nil { preload() }
            return false
        }
        interstitial = nil
        let unit = config.interstitialUnitId
        let id = ObjectIdentifier(ad)
        ad.paidEventHandler = { [weak self, weak ad] value in
            let network = ad?.responseInfo.loadedAdNetworkResponseInfo?.adSourceName
            Task { @MainActor in self?.reportRevenue(id, value: value, network: network, unit: unit, placement: placement) }
        }
        ad.fullScreenContentDelegate = self
        return await withCheckedContinuation { continuation in
            showing = Showing(playback: NPAdPlayback(ad: ad, session: session), format: NPAdEvent.formatInterstitial, placement: placement) { [weak self] _, error in
                self?.loadInterstitial()
                continuation.resume(returning: error == nil)
            }
            ad.present(from: presenter)
        }
    }

    private var mayLoadDisplayAds: Bool {
        mayShowForced && mobileAdsReady && config.enabled
    }

    private func clearDisplayAds() {
        displayTicket += 1
        loadingOpen = false
        appOpen = nil
        hideBanner()
    }

    func didEnterBackground() {
        appOpenPolicy.didEnterBackground()
        banner?.isHidden = true
    }

    func didBecomeActive() {
        if mayLoadDisplayAds && bannerCompletion == nil { banner?.isHidden = false }
    }

    /// 同一时间只展示一条横幅，重复请求先销毁旧横幅；不自动在游戏页面间迁移。
    @discardableResult
    public func showBanner(top: Bool = false, from presenter: UIViewController? = nil) async -> Bool {
        guard mayLoadDisplayAds, !config.bannerUnitId.isEmpty, showing == nil,
              UIApplication.shared.applicationState == .active,
              let host = presenter ?? NPDialogs.topViewController(), host.presentedViewController == nil,
              host.presentingViewController == nil, host.viewIfLoaded?.window != nil else { return false }
        hideBanner()
        let view = BannerView(adSize: AdSizeBanner)
        let unit = config.bannerUnitId
        banner = view
        bannerPlacement = top ? "top" : "bottom"
        view.adUnitID = unit
        view.rootViewController = host
        view.isHidden = true
        view.delegate = self
        view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(view)
        let safe = host.view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            top ? view.topAnchor.constraint(equalTo: safe.topAnchor) : view.bottomAnchor.constraint(equalTo: safe.bottomAnchor)
        ])
        view.paidEventHandler = { [weak self, weak view] value in
            Task { @MainActor in
                guard let self, let view, view === self.banner, self.mayLoadDisplayAds else { return }
                self.analytics.trackAdRevenue(value: value.value.doubleValue, currency: value.currencyCode,
                    network: view.responseInfo?.loadedAdNetworkResponseInfo?.adSourceName, adUnit: unit, placement: self.bannerPlacement)
            }
        }
        return await withCheckedContinuation { continuation in
            bannerCompletion = continuation
            bannerTimeout = Task { @MainActor [weak self, weak view] in
                do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
                guard let self, let view, self.banner === view, self.bannerCompletion != nil else { return }
                self.closeBanner(failed: true)
            }
            view.load(Request())
        }
    }

    @discardableResult
    public func hideBanner() -> Bool {
        closeBanner(failed: false)
        return true
    }

    private func closeBanner(failed: Bool) {
        guard let view = banner else { return }
        banner = nil
        bannerTimeout?.cancel()
        bannerTimeout = nil
        view.delegate = nil
        view.paidEventHandler = nil
        view.removeFromSuperview()
        let waiter = bannerCompletion
        bannerCompletion = nil
        waiter?.resume(returning: false)
        emit(NPAdEvent.formatBanner, failed ? NPAdEvent.loadFailed : NPAdEvent.closed, bannerPlacement)
    }

    /// 仅显式预加载。未初始化、失败或超时均返回 false，不等待网络完成来放行登录。
    @discardableResult
    public func loadAppOpen() async -> Bool {
        guard mayLoadDisplayAds, !config.appOpenUnitId.isEmpty, !loadingOpen else { return false }
        if appOpen != nil && ProcessInfo.processInfo.systemUptime - openLoadedAt < 14_400 { return true }
        appOpen = nil
        let ticket = displayTicket
        let unit = config.appOpenUnitId
        loadingOpen = true
        let ok = await NPConsentUpdate.run(timeout: 12_000_000_000) {
            let ad = try await AppOpenAd.load(with: unit, request: Request())
            guard !Task.isCancelled, self.displayTicket == ticket, self.mayLoadDisplayAds else { return }
            self.appOpen = ad
            self.openLoadedAt = ProcessInfo.processInfo.systemUptime
        }
        guard ticket == displayTicket else { return false }
        loadingOpen = false
        let ready = ok && appOpen != nil && mayLoadDisplayAds
        if !ready { appOpen = nil }
        emit(NPAdEvent.formatAppOpen, ready ? NPAdEvent.loaded : NPAdEvent.loadFailed)
        return ready
    }

    /// 显式展示，未就绪直接放行。只有收到真实的展示和关闭两个回调才返回 true。
    @discardableResult
    public func showAppOpen(placement: String, from presenter: UIViewController? = nil) async -> Bool {
        guard mayLoadDisplayAds, showing == nil, let ad = appOpen,
              UIApplication.shared.applicationState == .active,
              appOpenPolicy.canShow(loaded: openLoadedAt, now: ProcessInfo.processInfo.systemUptime, interval: config.appOpenIntervalSeconds),
              let host = presenter ?? NPDialogs.topViewController(), host.presentedViewController == nil,
              host.presentingViewController == nil, host.viewIfLoaded?.window != nil else { return false }
        appOpen = nil
        do { try ad.canPresent(from: host) } catch {
            emit(NPAdEvent.formatAppOpen, NPAdEvent.showFailed, placement)
            return false
        }
        let unit = config.appOpenUnitId
        let ticket = displayTicket
        let id = ObjectIdentifier(ad)
        ad.paidEventHandler = { [weak self, weak ad] value in
            Task { @MainActor in
                guard let self, self.displayTicket == ticket, self.mayLoadDisplayAds else { return }
                self.reportRevenue(id, value: value, network: ad?.responseInfo.loadedAdNetworkResponseInfo?.adSourceName,
                                   unit: unit, placement: placement)
            }
        }
        ad.fullScreenContentDelegate = self
        return await withCheckedContinuation { continuation in
            showing = Showing(playback: NPAdPlayback(ad: ad, session: session), format: NPAdEvent.formatAppOpen, placement: placement) { state, error in
                continuation.resume(returning: state.playback.presented && error == nil)
            }
            ad.present(from: host)
        }
    }

    /// 去广告后清理插屏、开屏和横幅。
    func onAdsRemovedChanged(_ removed: Bool) {
        policy.adsRemoved = removed
        if removed { interstitial = nil; clearDisplayAds() }
        else if mayShowForced { preload() }
    }

    private func finishShowing(_ id: ObjectIdentifier, _ error: Error?) {
        guard let state = showing, state.playback.owns(id) else { return }
        showing = nil
        guard canDeliver, state.playback.current(session) else { interrupt(state); return }
        if let error = error {
            errors.add(type: NPErrorReporter.LogType.ad, code: "\(state.format.uppercased())_SHOW_\((error as NSError).code)",
                       message: "Ad presentation failed")
        }
        let format = state.format
        if error == nil {
            if state.rewardedFormat && state.playback.earned {
                analytics.builtin(NPEvents.adRewarded, ["placement": state.placement])
                guard canDeliver, state.playback.current(session) else { interrupt(state); return }
                emit(format, NPAdEvent.rewarded, state.placement)
            }
            emit(format, NPAdEvent.closed, state.placement)
        } else {
            emit(format, NPAdEvent.showFailed, state.placement)
        }
        // 宿主可从关闭通知内同步退出或撤回。
        state.finish(state, canDeliver && state.playback.current(session) ? error : NPError(NPErrorCode.ad, "Ad session changed"))
    }
}

extension NPAds: BannerViewDelegate {
    public func bannerViewDidReceiveAd(_ bannerView: BannerView) {
        guard bannerView === banner else { return }
        guard mayLoadDisplayAds, UIApplication.shared.applicationState == .active,
              bannerView.window != nil else { closeBanner(failed: true); return }
        bannerTimeout?.cancel()
        bannerTimeout = nil
        bannerView.isHidden = false
        let waiter = bannerCompletion
        bannerCompletion = nil
        waiter?.resume(returning: true)
        emit(NPAdEvent.formatBanner, NPAdEvent.loaded, bannerPlacement)
        if banner === bannerView { emit(NPAdEvent.formatBanner, NPAdEvent.shown, bannerPlacement) }
    }

    public func bannerView(_ bannerView: BannerView, didFailToReceiveAdWithError error: Error) {
        if bannerView === banner { closeBanner(failed: true) }
    }
}

extension NPAds: FullScreenContentDelegate {
    public nonisolated func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        let id = ObjectIdentifier(ad as AnyObject)
        Task { @MainActor in
            let active = self.session
            guard self.canDeliver, self.showing?.playback.acceptPresentation(id, active) == true, let state = self.showing else { return }
            if state.format == NPAdEvent.formatAppOpen {
                self.appOpenPolicy.didShow(now: ProcessInfo.processInfo.systemUptime)
            } else if state.format == NPAdEvent.formatInterstitial {
                self.policy.recordInterstitialShown()
                self.analytics.builtin(NPEvents.adInterstitialShown, ["placement": state.placement])
            }
            if self.showing?.playback.owns(id) == true { self.emit(state.format, NPAdEvent.shown, state.placement) }
        }
    }

    public nonisolated func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        let id = ObjectIdentifier(ad as AnyObject)
        Task { @MainActor in self.finishShowing(id, nil) }
    }

    public nonisolated func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        let id = ObjectIdentifier(ad as AnyObject)
        Task { @MainActor in self.finishShowing(id, error) }
    }
}
