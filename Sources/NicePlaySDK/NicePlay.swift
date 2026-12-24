#if canImport(NicePlayCore)
@_spi(NativeCallbacks) import NicePlayCore
#endif
import StoreKit
import UIKit

/// NICEPLAY SDK 的入口。
///
/// 接入顺序：
/// 1. 应用启动时（`application(_:didFinishLaunchingWithOptions:)`）调用 `NicePlay.initialize`（很快，不联网）。
/// 2. 游戏的第一个页面显示后调用 `start`：拉取配置、走隐私同意流程、初始化广告和归因。
/// 3. `start` 成功后调用 `login`。
///
/// 所有接口都在主线程调用，异步接口用 async/await，失败抛 `NPError`。
@MainActor
public enum NicePlay {
    private static let keyInit = "np.init"

    private static var options: NicePlayOptions!
    private static var storageScope: NPStorageScope!
    private static var initializeLoginProvider: (() -> Void)?
    private static var previousTrackingAuthorization: Bool?
    private static var previousAnalytics: (firebase: Bool, adjust: Bool) = (false, false)
    private static var resumeAutomaticLogin = false
    private static var store: NPDeviceStore!
    private static var api: NPAPI!
    private static var session: NPSessionManager!
    private static var errors: NPErrorReporter!
    private static var logUploader: NPLogUploader!
    private static var logUploadTask: Task<Void, Never>?
    private static var policyRefreshTask: Task<Void, Never>?
    private static var policyExpiryTask: Task<Void, Never>?
    private static var policyGeneration: UInt64 = 0
    private static var refreshFailures = 0
    private static var policyCooldown = NPPurposeRefreshCooldown()
    private static var refreshOnReturn = false
    private static let earlySupport = NPSupport()

    /// 排障编号在本进程内保留 30 分钟，首次断网或未同意诊断时也可查看。
    public static var latestSupport: NPSupportInfo? { api?.client.support.latest ?? earlySupport.latest }

    /// 仅在玩家点击复制按钮时调用。剪贴板只包含短编号，不在其他设备间同步。
    @discardableResult
    public static func copySupportId() -> Bool {
        guard let id = latestSupport?.traceId else { return false }
        UIPasteboard.general.setItems([["public.utf8-plain-text": id]],
                                     options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
        NPToast.show(NPStrings.get("support_copied"))
        return true
    }

    static func logSupport(_ info: NPSupportInfo, storeLookup: Bool = false) {
        guard initialized, analytics.diagnosticsConsent else { return }
        logUploader.add(level: info.code == "OK" ? "INFO" : "WARN",
                        message: storeLookup ? info.storeSummary : info.summary, traceId: info.traceId)
    }

    static func diagnosticsWithdrawn() {
        api?.client.startupDiagnostics.clear()
    }
    private static var adPolicy: NPAdPolicy!
    private static var agreement: NPAgreement!
    private static var roles: NPRoleTracker!
    /// 正在进行的 `start`。这期间调用的登录先等它结束
    private static var startTask: Task<Void, Error>?
    /// 上一次交给游戏的玩家，用来发现换了玩家
    private static var lastUserId = ""
    private static var initialized = false
    private static var started = false
    private static var observers: [NSObjectProtocol] = []

    /// 独立的运营埋点。偏好由 privacy 统一管理，进入可玩状态后调用 setPlayable。
    public private(set) static var ops: NPOps!
    /// 支付
    public private(set) static var pay: NPPay!
    /// 广告
    public private(set) static var ads: NPAds!
    public private(set) static var features: NPFeatures!
    public private(set) static var qr: NPQRLogin!
    static var featuresReady: Bool { started && privacy.started && privacy.isAgreementAccepted }
    /// 隐私合规
    public private(set) static var privacy: NPPrivacy!
    /// 归因与事件
    public private(set) static var analytics: NPAnalytics!

    /// 服务器下发的配置（登录渠道、广告、隐私）。`start` 成功前是空配置或上次的缓存。
    public private(set) static var initConfig = NPInitConfig(raw: [:])

    /// 登录成功，或离线游客联网后补登录成功（此时 userId 可能从空变成真实 ID）。
    /// `NPUser.loginReason` 说明这次登录是怎么来的（见 `NPLoginReason`）：只有 `switched` 表示换了玩家，游戏需要重新进服。
    public static var onLogin: ((NPUser) -> Void)?
    /// 当前玩家没变，但账号信息变了：绑定或解除了第三方账号、撤销了注销申请。游戏不需要重新进服，刷新账号界面即可。
    public static var onBindingsChanged: ((NPUser) -> Void)?
    /// 已退出登录：玩家主动退出、注销账号，或令牌失效、账号被封。游戏应回到登录界面。
    public static var onLogout: (() -> Void)?

    /// 当前登录的玩家，未登录为 nil。
    public static var currentUser: NPUser? { initialized ? session.currentUser : nil }

    /// 等待完整会话交付后才可读取或修改玩家偏好，避免切号过程中新身份使用旧开关。
    static var preferenceUser: NPUser? {
        guard let user = currentUser, featuresReady, !user.offline, !user.userId.isEmpty,
              ops.matches(playerId: user.userId, token: user.token) else { return nil }
        return user
    }

    private static func restorePreferences() {
        guard preferenceUser != nil else { return }
        ops.applyPreferenceDefaults(requireExplicitConsent: options.requireExplicitConsent)
        analytics.restorePreferences()
    }

    /// 设备上的游客标识。离线游客还没有玩家 ID 时，游戏可以用它作为本地存档的键。
    public static var guestId: String { initialized ? session.guestId : "" }

    /// 宿主选择使用 Firebase 时，每次冷启动在 initialize 之后且默认 Firebase 应用配置前调用。
    /// 缺少明确默认拒绝的 Info.plist 配置或第三方库时返回 false，不应继续配置 Firebase。
    @discardableResult
    public static func prepareFirebaseForStartup() -> Bool {
        initialized && analytics.prepareFirebase()
    }

    /// 切换后续 SDK 界面、公告和接口请求的语言。空字符串恢复跟随设备。
    public static func setLanguage(_ language: String) {
        NPDevice.languages.setLanguage(language)
    }

    /// 同一游戏和服务重复初始化返回 true。无效配置或试图热切换游戏、服务会返回 false，切换需重启应用。
    @discardableResult
    public static func initialize(_ options: NicePlayOptions, application: UIApplication? = nil, launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        guard let scope = NPStorageScope(appId: options.appId, baseURL: options.baseURL), !options.appKey.isEmpty else {
            (api?.client.support ?? earlySupport).record(.initialization, code: .invalidConfig)
            NPLog.w("Invalid NicePlay initialization options")
            return false
        }
        if initialized {
            guard scope == storageScope else {
                api.client.support.record(.initialization, code: .invalidConfig)
                NPLog.w("Changing appId or baseURL requires an application restart")
                return false
            }
            return true
        }
        storageScope = scope
        self.options = options
        NPDevice.languages.setLanguage(options.language)
        NPLog.debug = options.debug
        let store = NPDeviceStore(scope: scope)
        self.store = store
        var config = NPConfig(baseURL: options.baseURL, appId: options.appId, appKey: options.appKey)
        if options.debug { config.enableNetworkLogging() }
        config.country = NPDevice.country
        config.appVersion = NPDevice.appVersion
        config.language = NPDevice.language
        let client = NPClient(config: config, languages: NPDevice.languages)
        // 上报日志的几个接口自己不打印，免得刷屏、也免得上传日志又产生新日志
        client.requestLog = { line, trace in NPLog.i(line, traceId: trace) }
        NPLog.i("init: sdk \(config.sdkVersion), debug \(options.debug)")
        earlySupport.clear()
        let api = NPAPI(client: client)
        self.api = api
        features = NPFeatures()
        qr = NPQRLogin(api: api)
        session = NPSessionManager(api: api, store: store)
        session.validateInstallation()
        errors = NPErrorReporter(api: api, appVersion: NPDevice.appVersion, deviceModel: NPDevice.model, osVersion: UIDevice.current.systemVersion)
        let uploader = NPLogUploader(api: api, appVersion: NPDevice.appVersion, deviceModel: NPDevice.model, osVersion: UIDevice.current.systemVersion)
        logUploader = uploader
        errors.setDiagnosticsOwner(nil)
        uploader.setDiagnosticsOwner(nil)
        NPLog.sink = { level, message, trace in uploader.add(level: level, message: message, traceId: trace) }
        adPolicy = NPAdPolicy(store: store)
        let agreement = NPAgreement(store: store)
        self.agreement = agreement
        roles = NPRoleTracker(api: api, store: store)
        analytics = NPAnalytics(options: options, api: api, store: store, cachedPlayer: session.cachedUser()?.userId)
        privacy = NPPrivacy(agreement: agreement, debug: options.debug) { options.region.isEmpty ? NPDevice.country : options.region }
        ops = NPOps(client: client, store: store, agreementVersion: { initConfig.privacy.agreementVersion },
                    privacy: { featuresReady })
        ops.onReconfirmationRequired = { privacy.offerPendingChoices() }
        ops.onPolicyStale = { purposePolicyRejected() }
        privacy.onConsentChanged = { applyPermissions(resetAds: true) }
        analytics.onConsentChanged = { applyPermissions() }
        privacy.onAgreementChanged = { accepted in
            if accepted { analytics.builtin(NPEvents.agreementAccepted, ["version": String(agreement.acceptedVersion)]) }
            syncConsent()
        }
        ads = NPAds(api: api, policy: adPolicy, analytics: analytics, errors: errors) { session.currentUser?.userId ?? "" }
        pay = NPPay(api: api, ops: ops, store: store, errors: errors,
                    onEntitlements: { owned in
                        if let removed = initConfig.ads.removalStatus(owned: owned) {
                            ads.onAdsRemovedChanged(removed)
                        }
                    },
                    onPaid: { order, _ in
                        analytics.trackPurchase(order)
                        analytics.builtin(NPEvents.purchaseSuccess, ["product": order.productCode, "channel": order.payChannel, "order_id": order.orderId])
                    },
                    onEvent: { name, params in analytics.builtin(name, params) },
                    lastRole: { roles.lastRole },
                    currentUser: { session.currentUser },
                    guestPayEnabled: { initConfig.appId == options.appId && initConfig.privacy.guestPayEnabled },
                    onGuestPayBlocked: { presenter in Task { await promptBindForPay(from: presenter) } })
        session.observeSessionRejection { error, rejected in
            Task { @MainActor in onSessionRejected(error, rejected: rejected) }
        }
        // 上次的配置先用着，联网拿到新的再替换
        if let cached = scope.cachedConfig(store.string(keyInit)) { applyConfig(cached, online: false) }
        initialized = true
        if Bundle.main.object(forInfoDictionaryKey: "FacebookAppID") != nil {
            initializeLoginProvider = { NPAuthProviders.didFinishLaunching(application ?? UIApplication.shared, launchOptions) }
        }
        pay.startObservingTransactions()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in onForeground() }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                refreshOnReturn = true
                ops.setForeground(false)
                analytics.suspendFirebase()
                ads.didEnterBackground()
                guard started, privacy.started else { return }
                // 向系统多要一点后台时间，把攒着的错误日志发出去
                let task = UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
                await errors.flush()
                await logUploader.flush()
                UIApplication.shared.endBackgroundTask(task)
            }
        })
        return true
    }

    /// 在 `application(_:open:options:)` 里转发（用 SceneDelegate 的应用在 `scene(_:openURLContexts:)` 里转发）。
    /// Google、Facebook、TikTok 登录完成后靠它回到游戏。
    @discardableResult
    public static func application(_ application: UIApplication? = nil, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        guard initialized, privacy.started else { return false }
        if url.scheme?.lowercased() == "https", analytics.handleDeepLink(url.absoluteString) { return true }
        return NPAuthProviders.open(url, application: application ?? UIApplication.shared, options: options)
    }

    /// 拉取配置并完成首次启动流程：隐私政策同意（后台开了才有）→ 数据使用同意（按地区）→“允许跟踪”询问（后台开了才有）→ 初始化广告和归因。
    ///
    /// 服务器连不上时用上一次缓存的配置继续；连缓存都没有（首次启动就没网）时用空配置继续，此时只能游客离线游玩。
    /// - Throws: 服务器明确拒绝（密钥不对、游戏停用）时抛服务器错误码；玩家拒绝隐私政策时抛 `NPErrorCode.cancelled`，游戏应停在启动界面并允许再次调用。
    @discardableResult
    public static func start(from presenter: UIViewController? = nil) async throws -> NPInitConfig {
        try checkInit()
        // 重复调用时等同一次启动的结果，不重复弹窗
        if let running = startTask {
            try await running.value
            return initConfig
        }
        return try await startInternal(from: presenter, prefetched: nil)
    }

    private static func startInternal(from presenter: UIViewController?, prefetched: NPInitConfig?) async throws -> NPInitConfig {
        let task = Task { @MainActor in try await runStart(from: presenter, prefetched: prefetched) }
        startTask = task
        defer { startTask = nil }
        try await task.value
        return initConfig
    }

    private static func runStart(from presenter: UIViewController?, prefetched: NPInitConfig?) async throws {
        cancelPolicyRefresh()
        privacy.closePreferences()
        started = false
        features.reset()
        qr.reset()
        privacy.beginStartup()
        api.client.deviceId = ""
        applyPermissions(resetAds: true)
        var result = prefetched
        let trace = NPRequestTrace()
        do {
            if result == nil {
                result = try await NPLoading.perform(.loading, from: presenter) { try await api.startupConfig(trace: trace) }
            }
        } catch let error as NPError {
            NPLog.w("start: configuration request failed, code \(error.code)")
            api.client.startupDiagnostics.suspend()
            privacy.applyPurposePolicy(nil)
            NPToast.showSupport(trace.id)
            // 服务器明确拒绝是接入问题，直接告诉游戏。其余情况（连不上、被网络登录页拦截）都按没网处理，用缓存配置继续
            if error.code > 0 {
                throw error
            }
        }
        if result == nil { analytics.runtime.configure([:]) }
        if let fresh = result {
            guard fresh.appId == options.appId else {
                api.client.support.record(.initialization, code: .appIdMismatch, traceId: trace.id)
                api.client.startupDiagnostics.clear()
                privacy.applyPurposePolicy(nil)
                throw NPError(NPErrorCode.badResponse, "Configuration appId mismatch")
            }
            applyConfig(fresh, traceId: prefetched == nil ? trace.id : nil)
            NPLog.i("start: configuration loaded")
        }
        // 首次离线且没有有效配置时，保留离线游客能力，不启动第三方数据采集。
        if initConfig.appId == options.appId {
            guard await privacy.runStartupFlow(from: presenter) else {
                ops.privacyChanged()
                api.client.startupDiagnostics.clear()
                throw NPError(NPErrorCode.cancelled, "Privacy policy was declined")
            }
            session.validateInstallation()
            api.client.deviceId = storageScope.installationId(in: store)
            privacy.started = true
            if initConfig.loginChannel(NPAuthType.facebook) != nil {
                initializeLoginProvider?()
                initializeLoginProvider = nil
            } else if initializeLoginProvider != nil {
                // 首次配置未开 Facebook 时无需保留启动参数。如果后续开启，用当前应用启动登录模块。
                initializeLoginProvider = { NPAuthProviders.didFinishLaunching(UIApplication.shared, nil) }
            }
        }
        started = true
        ops.privacyChanged()
        restorePreferences()
        ops.setForeground(UIApplication.shared.applicationState == .active)
        applyPermissions()
        privacy.offerPendingChoices()
        schedulePolicyRefresh()
    }

    private static func applyPermissions(resetAds: Bool = false) {
        let policy = privacy.policy(firebase: analytics.firebaseConsent, adjust: analytics.adjustConsent,
                                    diagnostics: analytics.diagnosticsConsent)
        let diagnosticsOwner = policy.diagnostics ? preferenceUser?.token : nil
        if started {
            if diagnosticsOwner != nil, let owner = preferenceUser?.userId, let current = privacy.purposePolicy {
                api.client.startupDiagnostics.authorize(player: owner, policy: current,
                                                        explicit: analytics.explicit(.diagnostics))
                Task { await api.client.flushStartupDiagnostic() }
            } else {
                api.client.startupDiagnostics.suspend()
            }
        }
        errors.setDiagnosticsOwner(diagnosticsOwner, policy: privacy.purposePolicy)
        if logUploader.setDiagnosticsOwner(diagnosticsOwner, policy: privacy.purposePolicy), diagnosticsOwner != nil {
            Task { await refreshLogPolicy() }
        }
        analytics.apply(policy, userId: session.currentUser?.offline == false ? session.currentUser?.userId : nil)
        let tracking = privacy.isTrackingAuthorized
        let withdrawn = (previousAnalytics.firebase && !policy.firebase) || (previousAnalytics.adjust && !policy.adjust)
        let invalidate = resetAds || previousTrackingAuthorization != tracking || !privacy.canRequestAds || withdrawn
        previousTrackingAuthorization = tracking
        previousAnalytics = (policy.firebase, policy.adjust)
        if invalidate { ads.invalidateConsent() }
        if privacy.canRequestAds { ads.start() }
    }

    private static func applyConfig(_ fresh: NPInitConfig, online: Bool = true, traceId: String? = nil) {
        // 缓存只用于基础登录和协议，绝不从磁盘恢复旧地区或许可有效时间。
        let purpose = online ? NPPurposePolicy(online: fresh.raw["purposePolicy"] as? [String: Any],
                                               requireExplicitConsent: options.requireExplicitConsent) : nil
        if online {
            api.client.startupDiagnostics.refreshPolicy(purpose)
            var cached = fresh.raw
            cached.removeValue(forKey: "purposePolicy")
            if let data = try? JSONSerialization.data(withJSONObject: cached) {
                store.set(keyInit, String(decoding: data, as: UTF8.self))
            }
            let installed = Bundle.main.object(forInfoDictionaryKey: "GADApplicationIdentifier") as? String
            if let problem = fresh.ads.configurationIssue(installed: installed, umpRequired: fresh.privacy.consentEnabled) {
                let info = api.client.support.record(.ads, code: problem, traceId: traceId)
                NPLog.w("ADS_CONFIG code=\(info.code)")
            }
        }
        if initConfig.privacy.agreementVersion != fresh.privacy.agreementVersion {
            api.client.startupDiagnostics.clear()
        }
        privacy.applyPurposePolicy(purpose)
        analytics.configure(agreementVersion: fresh.privacy.agreementVersion)
        analytics.runtime.configure(online ? fresh.raw : [:])
        if online { analytics.runtime.purposeRefreshed() }
        let bindingChanged = initConfig.ads.removeAdsProductCode != fresh.ads.removeAdsProductCode
        initConfig = fresh
        adPolicy.config = fresh.ads
        if bindingChanged { pay.recheckRemovalBinding() }
        privacy.config = fresh.privacy
    }

    // 策略只在内存有效。提前刷新，另设硬截止时间，网络卡住也不能让旧默认值继续采集。
    private static func cancelPolicyRefresh() {
        policyGeneration &+= 1
        policyRefreshTask?.cancel()
        policyRefreshTask = nil
        policyExpiryTask?.cancel()
        policyExpiryTask = nil
    }

    private static func suspendPurposes() {
        privacy.applyPurposePolicy(nil)
        api.client.startupDiagnostics.suspend()
        restorePreferences()
        applyPermissions(resetAds: true)
    }

    /// 版本冲突先暂停，避免旧节点反复拒绝时形成请求循环。
    static func purposePolicyRejected() {
        guard initialized, started, let current = privacy.purposePolicy else { return }
        let delay = policyCooldown.rejected(current, uptime: ProcessInfo.processInfo.systemUptime)
        suspendPurposes()
        schedulePolicyRefresh(conflictRetry: delay)
    }

    private static func schedulePolicyRefresh(conflictRetry: UInt64? = nil) {
        cancelPolicyRefresh()
        guard started else { return }
        let generation = policyGeneration
        let delay: UInt64
        if let conflictRetry {
            delay = conflictRetry * 1_000_000_000
        } else if let current = privacy.purposePolicy {
            refreshFailures = 0
            let ttl = current.remainingMillis()
            delay = UInt64(max(500, ttl - min(15_000, ttl / 5))) * 1_000_000
            policyExpiryTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: UInt64(ttl) * 1_000_000) } catch { return }
                guard policyGeneration == generation else { return }
                suspendPurposes()
            }
        } else {
            refreshFailures = min(refreshFailures + 1, 7)
            let retry = min(300, 2 << refreshFailures)
            delay = UInt64.random(in: UInt64(retry * 800)...UInt64(retry * 1_200)) * 1_000_000
        }
        policyRefreshTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard policyGeneration == generation else { return }
            policyRefreshTask = nil
            guard UIApplication.shared.applicationState == .active else {
                refreshOnReturn = true
                return
            }
            await refreshPurposePolicy()
        }
    }

    private static var refreshingGeneration: UInt64?

    private static func refreshPurposePolicy() async {
        let generation = policyGeneration
        guard initialized, started, startTask == nil, refreshingGeneration != generation else { return }
        if privacy.purposePolicy == nil,
           let delay = policyCooldown.remaining(uptime: ProcessInfo.processInfo.systemUptime) {
            schedulePolicyRefresh(conflictRetry: delay)
            return
        }
        refreshingGeneration = generation
        defer { if refreshingGeneration == generation { refreshingGeneration = nil } }
        let trace = NPRequestTrace()
        let fresh = try? await api.initConfig(trace: trace)
        guard generation == policyGeneration, startTask == nil else { return }
        guard let fresh, fresh.appId == options.appId else {
            suspendPurposes()
            schedulePolicyRefresh()
            return
        }
        let oldRegion = privacy.purposePolicy?.region
        let newRegion = (fresh.raw["purposePolicy"] as? [String: Any])?["region"] as? String
        // 协议、广告授权条件或适用地区有变则复用同一份新配置，先补齐协议和 UMP。
        let restart = !privacy.started || fresh.privacy != initConfig.privacy ||
            (fresh.privacy.consentEnabled && oldRegion != newRegion)
        if restart {
            guard (try? await startInternal(from: nil, prefetched: fresh)) != nil else { return }
        } else {
            let adsChanged = fresh.ads != initConfig.ads
            applyConfig(fresh, traceId: trace.id)
            ops.privacyChanged()
            restorePreferences()
            applyPermissions(resetAds: adsChanged)
            privacy.offerPendingChoices()
            schedulePolicyRefresh()
        }
        if session.currentUser?.offline == true { await recoverOfflineLogin() }
    }

    private static func recoverOfflineLogin() async {
        guard privacy.started, session.currentUser?.offline == true else { return }
        if resumeAutomaticLogin {
            _ = try? await NPLoading.$silent.withValue(true) { try await login() }
        } else if let synced = await session.syncOffline() {
            await finishLogin(synced, from: nil, interactive: false)
        }
    }

    // MARK: 登录

    /// 登录。
    ///
    /// 1. 本地有登录状态：自动登录（连不上服务器时以离线状态继续）。
    /// 2. 没有：`NicePlayOptions.autoGuestLogin` 为 true（默认）时直接以游客进入，之后可以在账号中心绑定第三方账号；
    ///    为 false 时弹出登录方式选择。
    ///
    /// `start` 还在进行时调用不会失败：这次登录会等 `start` 成功后自动继续（`start` 失败则抛同样的错误）。
    /// 返回的 `NPUser.loginReason` 说明这次登录是怎么来的，见 `NPLoginReason`。
    /// 登录到的账号还在注销冷静期内时，SDK 会先问玩家要不要保留账号。
    @discardableResult
    public static func login(from presenter: UIViewController? = nil) async throws -> NPUser {
        try await checkStarted()
        analytics.builtin(NPEvents.loginBegin)
        resumeAutomaticLogin = !privacy.started
        if resumeAutomaticLogin { return await finishLogin(session.offlineGuest(), from: presenter, interactive: false) }
        do {
            let restored = try await NPLoading.perform(.login, from: presenter) { try await session.autoLogin() }
            if let restored { return await finishLogin(restored, from: presenter, interactive: true) }
        } catch let error as NPError {
            reportLogin("AUTO_\(error.code)", error)
            await NPDialogs.toast(from: presenter, error)
            return try await showLogin(from: presenter)
        }
        if options.autoGuestLogin || thirdPartyChannels().isEmpty { return try await loginGuest(from: presenter, interactive: true) }
        return try await showLogin(from: presenter)
    }

    /// 弹出登录方式选择。
    /// - Throws: 玩家关掉选择界面时抛 `NPErrorCode.cancelled`
    @discardableResult
    public static func showLogin(from presenter: UIViewController? = nil) async throws -> NPUser {
        try await checkStarted()
        while true {
            let channels = thirdPartyChannels()
            let picked: String? = await withCheckedContinuation { continuation in
                let sheet = NPLoginController(channels: channels) { continuation.resume(returning: $0) }
                if !NPDialogs.present(sheet, from: presenter) { continuation.resume(returning: nil) }
            }
            guard let authType = picked else { throw NPError(NPErrorCode.cancelled, "Cancelled") }
            do {
                return authType == NPAuthType.guest ? try await loginGuest(from: presenter, interactive: true) : try await login(with: authType, from: presenter)
            } catch let error as NPError {
                // 失败后回到选择界面，让玩家换一种方式
                await NPDialogs.toast(from: presenter, error)
            }
        }
    }

    /// 游客登录。连不上服务器时返回离线游客（`NPUser.offline` 为 true），联网后 SDK 自动补登录并通过 `onLogin` 通知。
    @discardableResult
    public static func loginGuest() async throws -> NPUser {
        try await loginGuest(from: nil, interactive: false)
    }

    private static func loginGuest(from presenter: UIViewController?, interactive: Bool) async throws -> NPUser {
        try await checkStarted()
        resumeAutomaticLogin = false
        if !privacy.started { return await finishLogin(session.offlineGuest(), from: presenter, interactive: false) }
        do {
            let user = try await NPLoading.perform(.login, from: presenter) { try await session.loginGuest() }
            return await finishLogin(user, from: presenter, interactive: interactive)
        } catch let error as NPError {
            reportLogin("GUEST_\(error.code)", error)
            throw error
        }
    }

    /// 用指定的第三方渠道登录，不弹 SDK 的选择界面。`authType` 取 `NPAuthType` 里的值。
    @discardableResult
    public static func login(with authType: String, from presenter: UIViewController? = nil) async throws -> NPUser {
        try await checkStarted()
        do {
            let credential = try await authorize(authType, from: presenter)
            let user = try await NPLoading.perform(.login, from: presenter) { try await session.loginThird(credential) }
            return await finishLogin(user, from: presenter, interactive: true)
        } catch let error as NPError {
            reportLogin("\(authType)_\(error.code)", error)
            throw error
        }
    }

    /// 给当前玩家绑定第三方账号（游客升级为正式账号）。
    /// 这个第三方账号已经属于另一个玩家时，返回的 `bound` 为 false，游戏询问玩家后可以用 `switchTicket` 调 `switchAccount`。
    /// 绑定成功后触发 `onBindingsChanged`（玩家没变，不触发 `onLogin`）。
    public static func bind(_ authType: String, from presenter: UIViewController? = nil) async throws -> NPBindOutcome {
        try checkInit()
        let credential = try await authorize(authType, from: presenter)
        do {
            let result = try await NPLoading.perform(.link, from: presenter) { try await session.bind(credential) }
            if !result.isConflict {
                analytics.builtin(NPEvents.bind, ["method": authType])
                notifyBindingsChanged()
            }
            return NPBindOutcome(bound: !result.isConflict, conflictUserId: result.conflictUserId, switchTicket: result.switchTicket)
        } catch let error as NPError {
            reportLogin("BIND_\(authType)_\(error.code)", error)
            throw error
        }
    }

    /// 绑定冲突后，玩家选择“切换到已有账号”时调用。成功后当前玩家变成那个已有账号，并触发 `onLogin`。
    @discardableResult
    public static func switchAccount(switchTicket: String) async throws -> NPUser {
        try checkInit()
        let user = try await NPLoading.perform(.switching) { try await session.switchAccount(switchTicket: switchTicket) }
        return await finishLogin(user, from: nil, interactive: false)
    }

    /// 解除当前玩家的一种第三方登录方式。账号唯一的登录方式不能解除（`NPErrorCode.serverLastAuth`）；游客身份跟着设备走，不提供解除。
    /// 成功后触发 `onBindingsChanged`。
    @discardableResult
    public static func unbind(_ authType: String) async throws -> NPUser {
        try checkInit()
        let user = try await NPLoading.perform(.unlink) { try await session.unbind(authType: authType) }
        notifyBindingsChanged()
        return user
    }

    private static func notifyBindingsChanged() {
        if let user = session.currentUser {
            ops.session(playerId: user.offline ? nil : user.userId, token: user.offline ? nil : user.token)
            onBindingsChanged?(user)
        }
    }

    /// 退出登录。没网也能退出。完成后触发 `onLogout`。
    public static func logout() async {
        guard initialized else { return }
        ops.session(playerId: nil, token: nil)
        await NPLoading.perform(.logout) { await session.logout() }
        afterLogout()
    }

    /// 申请注销账号。调用前游戏（或 SDK 的账号中心）必须让玩家二次确认。
    ///
    /// 后台没配冷静期（`initConfig.privacy.deleteCoolingDays` 为 0）时立即生效且不可恢复，返回的 `deleted` 为 true。
    /// 配了冷静期时账号进入待注销状态（`deleted` 为 false）：玩家在 `deleteAt` 之前重新登录可以用
    /// `cancelAccountDeletion` 撤销，到期后自动注销。两种情况都会退出登录并触发 `onLogout`。
    @discardableResult
    public static func deleteAccount() async throws -> NPDeleteResult {
        try checkInit()
        let owner = session.currentUser?.userId
        let result = try await NPLoading.perform(.processing) { try await session.deleteAccount() }
        if let owner, result.deleted {
            ops.accountDeleted(playerId: owner)
            analytics.accountDeleted(playerId: owner)
        }
        afterLogout()
        return result
    }

    /// 撤销注销申请。只在 `NPUser.isDeletionPending` 为 true 时有意义。成功后触发 `onBindingsChanged`。
    /// 用 SDK 自带登录流程（`login`、`showLogin`）的游戏不用自己调：登录到待注销的账号时 SDK 会询问玩家。
    @discardableResult
    public static func cancelAccountDeletion() async throws -> NPUser {
        try checkInit()
        let user = try await NPLoading.perform(.processing) { try await session.cancelDeleteAccount() }
        notifyBindingsChanged()
        return user
    }

    /// 打开 SDK 自带的账号中心（界面上叫“通行证”）：显示玩家 ID、绑定和解绑第三方账号、切换账号、退出、注销、隐私设置、协议、客服。
    /// 放在游戏设置界面的“账号”按钮上。登录状态变化通过 `onLogin`、`onLogout` 通知。
    public static func showAccountCenter(from presenter: UIViewController? = nil) {
        guard initialized, let user = session.currentUser else { return }
        let bound = Set(user.binds.map { $0.authType })
        let channels = thirdPartyChannels()
        // 按账号实际绑定的数量算，包括这个平台上不显示的渠道
        let linkedCount = user.binds.filter { $0.authType != NPAuthType.guest }.count
        let hint: String
        if user.offline {
            hint = NPStrings.get("account_offline")
        } else if linkedCount > 0 {
            hint = NPStrings.get("pass_linked_count", String(linkedCount))
        } else {
            hint = NPStrings.get("pass_guest_hint")
        }
        let providers: [NPPassportController.Provider] = channels.map { type in
            let name = NPStrings.channelName(type)
            if bound.contains(type) {
                // 还有别的登录方式时才给解绑入口；唯一的登录方式解绑了就再也登不上这个账号
                guard user.binds.count > 1 && !user.offline else { return .init(authType: type, state: .linked, action: {}) }
                return .init(authType: type, state: .unlink) {
                    Task {
                        guard await NPDialogs.confirm(from: presenter, title: NPStrings.get("account_unlink", name), message: NPStrings.get("account_unlink_confirm", name), confirmTitle: NPStrings.get("pass_unlink")) else { return }
                        do {
                            try await unbind(type)
                            showAccountCenter(from: presenter)
                        } catch let error as NPError {
                            await NPDialogs.toast(from: presenter, error)
                        } catch {}
                    }
                }
            }
            if user.offline { return .init(authType: type, state: .none, action: {}) }
            return .init(authType: type, state: .link) { Task { await bindFromAccountCenter(type, from: presenter) } }
        }
        var manage: [NPPassportController.Row] = []
        if !channels.isEmpty {
            manage.append(.init(icon: "switch", title: NPStrings.get("account_switch"), style: .highlight) {
                Task {
                    let selected = try? await NPLoading.$switching.withValue(true) { try await showLogin(from: presenter) }
                    guard selected != nil else { return }
                    showAccountCenter(from: presenter)
                }
            })
        }
        manage.append(.init(icon: "logout", title: NPStrings.get("account_logout")) {
            Task {
                if user.isGuest, !(await NPDialogs.confirm(from: presenter, message: NPStrings.get("account_guest_logout_confirm"), confirmTitle: NPStrings.get("account_logout"))) { return }
                await NPPassportController.close()
                await logout()
            }
        })
        let links = initConfig.privacy
        if links.deleteAccountEnabled && !user.offline {
            manage.append(.init(icon: "power", title: NPStrings.get("account_delete"), style: .danger) {
                Task {
                    let coolingDays = links.deleteCoolingDays
                    let warning = coolingDays > 0 ? NPStrings.get("account_delete_cooling_confirm", String(coolingDays)) : NPStrings.get("account_delete_confirm")
                    // 设计稿：注销的确认按钮不突出显示
                    guard await NPDialogs.confirm(from: presenter, title: NPStrings.get("account_delete"), message: warning, confirmTitle: NPStrings.get("confirm"), primary: false) else { return }
                    do {
                        let result = try await deleteAccount()
                        await NPPassportController.close()
                        if !result.deleted {
                            await NPDialogs.message(from: presenter, title: NPStrings.get("account_delete"), NPStrings.get("account_delete_scheduled", NPDevice.formatDate(result.deleteAt)))
                        }
                    } catch let error as NPError {
                        await NPDialogs.toast(from: presenter, error)
                    } catch {}
                }
            })
        }
        var more: [NPPassportController.Row] = []
        if preferenceUser != nil {
            more.append(.init(icon: "settings", title: NPStrings.get("data_preferences")) {
                Task {
                    guard preferenceUser?.token == user.token else { return }
                    do { try await privacy.showPreferences(from: presenter) }
                    catch { NPToast.show(NPStrings.get("data_save_failed")) }
                }
            })
        }
        if latestSupport != nil {
            more.append(.init(icon: "support", title: NPStrings.get("support_copy")) { _ = copySupportId() })
        }
        if privacy.isPrivacyOptionsRequired {
            more.append(.init(icon: "settings", title: NPStrings.get("privacy_settings")) { Task { await privacy.showPrivacyOptions(from: presenter) } })
        }
        if !links.termsUrl.isEmpty { more.append(.init(icon: "file", title: NPStrings.get("terms")) { _ = privacy.openTerms() }) }
        if !links.privacyPolicyUrl.isEmpty { more.append(.init(icon: "shield", title: NPStrings.get("privacy_policy")) { _ = privacy.openPrivacyPolicy() }) }
        if !links.supportUrl.isEmpty || !links.supportEmail.isEmpty { more.append(.init(icon: "support", title: NPStrings.get("support")) { _ = privacy.openSupport() }) }
        NPPassportController.show(.init(userId: user.userId, linkedCount: linkedCount, hint: hint, providers: providers, manage: manage, more: more), from: presenter)
    }

    private static func bindFromAccountCenter(_ authType: String, from presenter: UIViewController?) async {
        do {
            let outcome = try await bind(authType, from: presenter)
            if outcome.bound {
                showAccountCenter(from: presenter)
                return
            }
            guard await NPDialogs.confirm(from: presenter, message: NPStrings.get("bind_conflict", outcome.conflictUserId), confirmTitle: NPStrings.get("bind_switch")) else { return }
            try await switchAccount(switchTicket: outcome.switchTicket)
            showAccountCenter(from: presenter)
        } catch let error as NPError {
            await NPDialogs.toast(from: presenter, error)
        } catch {}
    }

    private static func authorize(_ authType: String, from presenter: UIViewController?) async throws -> NPCredential {
        guard let channel = initConfig.loginChannel(authType), NPAuthProviders.supported.contains(authType) else {
            throw NPError(NPErrorCode.provider, "Login with \(authType) is not enabled")
        }
        // 通行证开着的时候从它上面弹登录，而不是从被它盖住的游戏页面
        guard let presenter = NPDialogs.top(from: presenter) else { throw NPError(NPErrorCode.provider, "No view controller to present from") }
        return try await NPAuthProviders.signIn(channel, from: presenter, options: options)
    }

    /// 后台开启、并且 iOS 上能用的第三方登录渠道，按后台返回的顺序。
    private static func thirdPartyChannels() -> [String] {
        initConfig.loginChannels.map { $0.channel }.filter { NPAuthProviders.supported.contains($0) }
    }

    /// 登录成功后的统一收尾。
    /// 登录到的账号还在注销冷静期内、并且这次登录是玩家看着屏幕发起的（`interactive`）时，先问玩家要不要撤销，再把结果交给游戏。
    @discardableResult
    static func finishQRLogin(_ response: NPQRPoll, expectedToken: String?) async throws {
        guard featuresReady, initConfig.privacy.qrLoginEnabled else { throw NPError(NPErrorCode.busy, "QR login unavailable") }
        let user = try session.acceptQRLogin(response, expectedToken: expectedToken)
        resumeAutomaticLogin = false
        _ = await finishLogin(user, from: nil, interactive: true)
    }

    private static func finishLogin(_ user: NPUser, from presenter: UIViewController?, interactive: Bool) async -> NPUser {
        guard session.currentUser?.userId == user.userId, session.currentUser?.token == user.token else { return user }
        qr.reset()
        privacy.closePreferences()
        analytics.selectPlayer(user.userId)
        var result = user
        if user.isDeletionPending && !user.offline && interactive && (presenter ?? NPDialogs.topViewController()) != nil {
            let keep = await NPDialogs.choice(from: presenter, title: NPStrings.get("account_delete"), message: NPStrings.get("deletion_pending_message", NPDevice.formatDate(user.deleteAt)),
                                              positiveTitle: NPStrings.get("deletion_cancel"), negativeTitle: NPStrings.get("deletion_keep"))
            if keep {
                do {
                    result = try await NPLoading.perform(.processing) { try await session.cancelDeleteAccount() }.with(loginReason: user.loginReason, newUser: user.newUser)
                } catch let error as NPError {
                    await NPDialogs.toast(from: presenter, error)
                } catch {}
            }
        }
        await deliverLogin(result)
        return result
    }

    private static func deliverLogin(_ user: NPUser) async {
        if !lastUserId.isEmpty && !user.userId.isEmpty && lastUserId != user.userId {
            api.client.support.clear()
            api.client.startupDiagnostics.clear()
            features.reset()
            // 换了玩家：上一个玩家的权益和角色不能带过来
            pay.onLogout()
            await roles.clear()
        }
        if !user.userId.isEmpty { lastUserId = user.userId }
        guard session.currentUser?.userId == user.userId, session.currentUser?.token == user.token else { return }
        ops.session(playerId: user.offline ? nil : user.userId, token: user.offline ? nil : user.token)
        restorePreferences()
        applyPermissions()
        analytics.runtime.changeSession(user: user.offline ? nil : user.userId, token: user.offline ? nil : user.token)
        if !user.offline {
            pay.onSessionReady()
            syncConsent()
            Task { await roles.flush() }
            if user.loginReason != NPLoginReason.resync || user.newUser {
                let params = ["method": user.authType, "reason": user.loginReason]
                if user.newUser { analytics.builtin(NPEvents.register, params) }
                analytics.builtin(NPEvents.login, params)
            }
        }
        NPLog.i("onLogin: reason \(user.loginReason), offline \(user.offline), guest \(user.isGuest)")
        onLogin?(user)
        if !user.offline { privacy.offerPendingChoices() }
    }

    /// 把协议和推送的同意记录同步给服务器留档。没登录、离线时什么都不做，下次登录再报。
    private static func syncConsent() {
        guard let user = session.currentUser, !user.offline else { return }
        Task { await agreement.sync(api: api, userId: user.userId) }
    }

    /// 游客付款前提示玩家先绑定账号，确认后打开账号中心。
    private static func promptBindForPay(from presenter: UIViewController?) async {
        guard await NPDialogs.confirm(from: presenter, title: NPStrings.get("account_title"), message: NPStrings.get("guest_pay_message"), confirmTitle: NPStrings.get("guest_pay_link")) else { return }
        showAccountCenter(from: presenter)
    }

    private static func afterLogout() {
        api.client.startupDiagnostics.clear()
        api.client.support.clear()
        privacy.closePreferences()
        ops.session(playerId: nil, token: nil)
        features.reset()
        qr.reset()
        ads.invalidateConsent()
        lastUserId = ""
        resumeAutomaticLogin = false
        Task { await roles.clear() }
        analytics.selectPlayer(nil)
        pay.onLogout()
        if privacy.started { NPAuthProviders.signOutProviders() }
        Task { await NPPassportController.close() }
        NPLog.i("onLogout")
        onLogout?()
    }

    /// 任意接口发现令牌失效、账号被封或已注销。
    private static func onSessionRejected(_ error: NPError, rejected: NPUser) {
        if let current = session.currentUser, current.userId == rejected.userId, current.token != rejected.token { return }
        if error.code == NPErrorCode.serverAccountDeleted {
            ops.accountDeleted(playerId: rejected.userId)
            analytics.accountDeleted(playerId: rejected.userId)
        }
        guard session.onTokenInvalid(ifMatching: rejected) else { return }
        NPLog.w("Session rejected by server, code \(error.code)")
        afterLogout()
    }

    /// 应用回到前台：离线的补登录，补单，上报攒着的错误，补加载广告。
    private static func onForeground() {
        guard initialized, started else { return }
        let refresh = refreshOnReturn || privacy.purposePolicy == nil
        refreshOnReturn = false
        if refresh { suspendPurposes() }
        ops.setForeground(true)
        applyPermissions()
        Task {
            if refresh { await refreshPurposePolicy() }
            guard started, privacy.started else { return }
            if !refresh, session.currentUser?.offline == true {
                await recoverOfflineLogin()
            } else if session.currentUser?.offline == false {
                await pay.recoverAutomatically()
                await roles.flush()
            }
            privacy.offerPendingChoices()
            await errors.flush()
            if started { await refreshLogPolicy() }
        }
        if privacy.started { ads.didBecomeActive(); ads.preload() }
    }

    /// 问服务器要不要上传详细日志。要传的话每隔一会儿传一批，到期自己停。
    private static func refreshLogPolicy() async {
        let wasActive = logUploader.active
        let active = await logUploader.refreshPolicy()
        if active && !wasActive {
            NPLog.i("Verbose log upload is on for this device until \(NPDevice.formatDate(logUploader.activeUntil)) (set in the NICEPLAY admin)")
        }
        guard active else {
            await logUploader.flush()
            return
        }
        if logUploadTask != nil { return }
        logUploadTask = Task {
            while logUploader.active {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                await logUploader.flush()
            }
            logUploadTask = nil
        }
    }

    // MARK: 角色上报

    /// 上报角色。在这些时机调用：创建角色（`NPRoleEvent.create`）、选好角色进入游戏（`NPRoleEvent.enter`）、
    /// 角色升级（`NPRoleEvent.levelUp`）、退出游戏（`NPRoleEvent.exit`）。
    ///
    /// 上报的角色会出现在后台的玩家详情里；之后下单没填角色信息时，SDK 用最近一次上报的角色补上。
    /// 没网或还是离线游客时不会失败：先记在本地，联网后补报。
    /// - Throws: 参数不对（没有 `roleId`、事件名不认识）时抛错
    public static func reportRole(_ event: String, role: NPRole) async throws {
        try checkInit()
        let online = session.currentUser?.offline == false
        let first = try await roles.report(event: event, role: role, online: online)
        var params = ["role_id": role.roleId]
        if let serverId = role.serverId { params["server_id"] = serverId }
        if let level = role.level { params["level"] = String(level) }
        switch event {
        case NPRoleEvent.create: analytics.builtin(NPEvents.roleCreate, params)
        case NPRoleEvent.enter:
            if first { analytics.builtin(NPEvents.firstEnterGame, params) }
            analytics.builtin(NPEvents.enterGame, params)
        case NPRoleEvent.levelUp: analytics.builtin(NPEvents.levelUp, params)
        case NPRoleEvent.exit: analytics.builtin(NPEvents.exitGame, params)
        default: break
        }
    }

    // MARK: 系统功能

    /// 打开系统里本应用的设置页（玩家关掉了通知等权限时，引导他去打开）。返回是否打开了。
    @discardableResult
    public static func openAppSettings() -> Bool {
        guard let url = URL(string: UIApplication.openSettingsURLString), UIApplication.shared.canOpenURL(url) else { return false }
        UIApplication.shared.open(url)
        return true
    }

    /// 请玩家给游戏评分：弹出系统的评分窗口，玩家不用离开游戏。返回是否向系统发出了请求。
    /// 弹不弹由系统决定（同一个玩家一年最多弹三次），所以不要把它绑在按钮上；建议放在玩家刚获得正面体验（通关、抽到好东西）之后。
    @discardableResult
    public static func requestReview() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) else { return false }
        if #available(iOS 16.0, *) {
            AppStore.requestReview(in: scene)
        } else {
            SKStoreReviewController.requestReview(in: scene)
        }
        return true
    }

    // MARK: 公告、礼包码、错误上报

    /// 当前要展示的公告，不要求登录。`popup` 为 true 的建议在登录后自动弹出。
    public static func notices() async throws -> [NPNotice] {
        try checkInit()
        return try await NPLoading.perform(.loading) { try await api.notices(language: NPDevice.language) }
    }

    /// 兑换礼包码并返回要发的道具。只给由客户端发道具的游戏用；
    /// 有游戏服的游戏应把礼包码交给游戏服，由游戏服调 `/sdk/server/v1/gift/redeem`。
    public static func redeemGift(code: String) async throws -> NPGiftResult {
        try checkInit()
        return try await api.redeemGift(code: code.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 上报一条游戏侧的错误到 NICEPLAY 后台的“错误日志”。不要包含令牌、支付凭据和玩家个人信息。
    /// 崩溃由 Firebase Crashlytics 自动收集，不需要调这个。
    public static func reportError(code: String, message: String, detail: String? = nil) {
        guard initialized else { return }
        analytics.recordNonFatal()
        errors.add(type: NPErrorReporter.LogType.other, code: code, message: message, detail: detail)
    }

    private static func reportLogin(_ code: String, _ error: NPError) {
        guard !error.isCancelled else { return }
        analytics.builtin(NPEvents.loginFailed, ["code": code])
        let latest = api.client.support.latest
        let entry: NPSupportInfo
        if let latest, latest.stage == "LOGIN", latest.code == "SDK_\(error.code)",
           abs(npSystemClock() - latest.timeMs) < 5_000 {
            entry = latest
        } else {
            entry = api.client.support.record(.login, code: .sdk(error.code), retryable: error.isNetwork)
        }
        NPToast.showSupport(entry.traceId, message: NPStrings.message(for: error))
        if !error.isNetwork {
            errors.add(type: NPErrorReporter.LogType.login, code: entry.code, message: entry.summary, traceId: entry.traceId)
        }
    }

    private static func checkInit() throws {
        if !initialized { throw NPError(NPErrorCode.notInitialized, "Call NicePlay.initialize first") }
    }

    private static func checkStarted() async throws {
        try checkInit()
        if let running = startTask { try await running.value }
        guard started else { throw NPError(NPErrorCode.notInitialized, "Call NicePlay.start first") }
    }
}
