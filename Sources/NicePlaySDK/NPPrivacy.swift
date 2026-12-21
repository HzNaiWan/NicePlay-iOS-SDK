import AppTrackingTransparency
import UIKit
import UserMessagingPlatform

/// 隐私合规。通过 `NicePlay.privacy` 使用。
///
/// 首次启动只处理协议和适用的 UMP 流程。游戏另行选择合适时机主动请求 ATT。
@MainActor
public final class NPPrivacy {
    private let agreement: NPAgreement
    private let debug: Bool
    private let region: () -> String
    var config = NPPrivacyConfig(json: nil)
    /// 同意流程结束后的通知（包括玩家在“隐私设置”里改了选择），SDK 用它更新 Adjust。
    var onConsentChanged: (() -> Void)?
    private var umpUpdated = false
    private var consentGeneration = 0
    private var presentingConsent = false
    private var presentingTracking = false
    private weak var preferencesPage: NPPreferencesController?
    var started = false

    /// 协议同意状态变了。参数表示是不是玩家刚同意了协议（false 是只改了推送同意）。SDK 用它记事件、同步给服务器。
    var onAgreementChanged: ((Bool) -> Void)?

    init(agreement: NPAgreement, debug: Bool, region: @escaping () -> String) {
        self.agreement = agreement
        self.debug = debug
        self.region = region
    }

    /// 广告需要包内有效的 AdMob 应用 ID。启用 UMP 时还需要本轮更新成功且允许请求。
    public var canRequestAds: Bool { policy(firebase: false, adjust: false).canRequestAds }

    func policy(firebase: Bool, adjust: Bool, diagnostics: Bool = false) -> NPStartupPolicy {
        NPStartupPolicy(started: started, agreementAccepted: isAgreementAccepted, umpRequired: config.consentEnabled,
                        umpUpdated: umpUpdated, umpCanRequestAds: NPStartupPolicy.hasAdMobAppID && umpUpdated && ConsentInformation.shared.canRequestAds,
                        trackingAuthorized: isTrackingAuthorized, firebaseConsent: firebase, adjustConsent: adjust,
                        diagnosticsConsent: diagnostics)
    }

    func beginStartup() {
        started = false
        umpUpdated = false
        consentGeneration += 1
    }

    /// 玩家所在地区是否要求提供“隐私设置”入口（欧盟、英国等）。为 true 时游戏的设置界面必须有一个按钮调用 `showPrivacyOptions`。
    public var isPrivacyOptionsRequired: Bool {
        NPStartupPolicy.hasAdMobAppID && config.consentEnabled && ConsentInformation.shared.privacyOptionsRequirementStatus == .required
    }

    /// 玩家是否已同意当前版本的隐私政策和用户协议。后台没要求时始终为 true。
    /// 后台把协议版本号调高后，同意过旧版本的玩家这里会重新变成 false。
    public var isAgreementAccepted: Bool { !agreement.needsPrompt(config, region: region()) }

    /// 玩家是否同意接收活动推送。只有韩国条款页会征求；没征求过为 nil。
    public var pushConsent: Bool? { agreement.pushConsent }

    /// 玩家是否同意接收夜间（21:00 至次日 08:00）推送。没征求过为 nil。
    public var nightPushConsent: Bool? { agreement.nightPushConsent }

    /// 修改推送同意，给游戏设置界面里的开关用。传 nil 的那一项保持不变。
    public func setPushConsent(_ pushConsent: Bool?, nightPushConsent: Bool?) {
        agreement.setPushConsent(pushConsent, nightPushConsent: nightPushConsent)
        onAgreementChanged?(false)
    }

    /// 玩家是否允许跟踪（系统的“允许跟踪”询问的结果）。
    public var isTrackingAuthorized: Bool { ATTrackingManager.trackingAuthorizationStatus == .authorized }

    /// 完整的首次启动流程。返回玩家是否同意了隐私政策；为 false 时游戏不应继续（SDK 不会登录、不会初始化广告）。
    func runStartupFlow(from presenter: UIViewController?) async -> Bool {
        guard await requestAgreement(from: presenter) else { return false }
        await requestConsent(from: presenter)
        return true
    }

    /// 让玩家同意隐私政策和用户协议。已同意过或后台没要求时直接返回 true。
    public func requestAgreement(from presenter: UIViewController? = nil) async -> Bool {
        if isAgreementAccepted { return true }
        // 普通地区是“用户协议、隐私协议”两个入口；韩国是逐项勾选，两项必选，推送两项可选
        let korean = agreement.usesKrTerms(config, region: region())
        let result: NPTermsController.Result? = await withCheckedContinuation { continuation in
            let page = NPTermsController(privacy: self, korean: korean, pushOn: agreement.pushConsent ?? false, nightPushOn: agreement.nightPushConsent ?? false) { continuation.resume(returning: $0) }
            if !NPDialogs.present(page, from: presenter) { continuation.resume(returning: nil) }
        }
        guard let accepted = result else { return false }
        if korean {
            agreement.accept(version: config.agreementVersion, pushConsent: accepted.push, nightPushConsent: accepted.nightPush)
        } else {
            // 只有韩国条款页征求推送同意；其他地区不记录，保持“没征求过”
            agreement.accept(version: config.agreementVersion)
        }
        onAgreementChanged?(true)
        return true
    }

    /// 走 Google 的数据使用同意流程：需要时弹出同意表单，不需要时直接结束。任何失败都不阻塞游戏。
    public func requestConsent(from presenter: UIViewController? = nil) async {
        guard !presentingTracking, !presentingConsent, NPStartupPolicy.hasAdMobAppID, config.consentEnabled, isAgreementAccepted else { return }
        presentingConsent = true
        defer { presentingConsent = false }
        consentGeneration += 1
        let generation = consentGeneration
        umpUpdated = false
        onConsentChanged?()
        let parameters = RequestParameters()
        if debug { parameters.debugSettings = DebugSettings() }
        // 只限制网络更新，表单展示后等待玩家决定。超时后可在同一会话重试。
        let updated = await NPConsentUpdate.run {
            try await ConsentInformation.shared.requestConsentInfoUpdate(with: parameters)
        }
        guard generation == consentGeneration else { return }
        if updated {
            do {
                try await ConsentForm.loadAndPresentIfRequired(from: NPDialogs.top(from: presenter))
                guard generation == consentGeneration else { return }
                umpUpdated = true
            } catch {
                NPLog.d("Consent form: \(error.localizedDescription)")
            }
        }
        onConsentChanged?()
    }

    /// 兼容旧入口。调用条件和新入口完全相同，启动流程不会自动调用。
    public func requestTracking() async {
        _ = await requestTrackingAuthorization()
    }

    /// 仅在前台、已完成必要流程且玩家允许有效的归因用途时询问。返回该用途当前是否获准。
    /// 关闭 attEnabled 只关闭 NicePlay 的询问入口。宿主自行申请时不应再调用此方法。
    @discardableResult
    public func requestTrackingAuthorization() async -> Bool {
        guard let analytics = NicePlay.analytics else { return false }
        let purpose = policy(firebase: false, adjust: analytics.adjustConsent)
        guard purpose.trackingPurposeAllowed, analytics.runtime.hasTrackingPurpose else { return false }
        guard ATTrackingManager.trackingAuthorizationStatus == .notDetermined else {
            onConsentChanged?()
            return isTrackingAuthorized
        }
        guard purpose.canPromptTracking(enabled: config.attEnabled, configured: analytics.runtime.hasTrackingPurpose,
                                        foreground: UIApplication.shared.applicationState == .active,
                                        undecided: ATTrackingManager.trackingAuthorizationStatus == .notDetermined,
                                        busy: presentingConsent || presentingTracking || Task.isCancelled,
                                        usage: Bundle.main.object(forInfoDictionaryKey: "NSUserTrackingUsageDescription") as? String) else { return false }
        presentingTracking = true
        defer { presentingTracking = false }
        _ = await ATTrackingManager.requestTrackingAuthorization()
        onConsentChanged?()
        return analytics.runtime.hasTrackingPurpose && policy(firebase: false, adjust: analytics.adjustConsent).adjust
    }

    /// 未登录时返回该宿主的初始界面值，登录后读取当前玩家偏好。实际采集仍受系统和服务端限制。
    public var preferences: NPPrivacyPreferences { NicePlay.analytics.preferences }

    /// 仅当前已完成启动流程的在线玩家可以保存。保存本地选择后，运营统计仍须等服务端确认。
    public func setPreferences(_ value: NPPrivacyPreferences) throws {
        guard NicePlay.preferenceUser != nil else { throw NPError(NPErrorCode.notLoggedIn, "Online login required") }
        guard NicePlay.analytics.save(value) else { throw NPError(NPErrorCode.busy, NPStrings.get("data_save_failed")) }
    }

    /// 打开 SDK 四项偏好设置。关闭时返回，取消不写入。独立于 Google UMP 表单。
    public func showPreferences(from presenter: UIViewController? = nil) async throws {
        guard let user = NicePlay.preferenceUser else { throw NPError(NPErrorCode.notLoggedIn, "Online login required") }
        guard preferencesPage == nil, !presentingConsent, !presentingTracking,
              let host = NPDialogs.top(from: presenter), host.viewIfLoaded?.window != nil,
              !host.isBeingDismissed, host.presentedViewController == nil else {
            throw NPError(NPErrorCode.busy, "Cannot show privacy preferences")
        }
        let initial = preferences
        let version = config.agreementVersion
        let selection: NPPrivacyPreferences? = await withCheckedContinuation { continuation in
            let page = NPPreferencesController(initial) { continuation.resume(returning: $0) }
            let navigation = UINavigationController(rootViewController: page)
            navigation.modalPresentationStyle = .pageSheet
            preferencesPage = page
            host.present(navigation, animated: true)
        }
        preferencesPage = nil
        guard let selection else { return }
        // 弹窗期间可能切号、更新协议或收到运营统计拒绝，不能用旧快照重新开启。
        guard NicePlay.preferenceUser?.userId == user.userId, NicePlay.preferenceUser?.token == user.token,
              config.agreementVersion == version, preferences == initial else {
            throw NPError(NPErrorCode.busy, NPStrings.get("data_save_failed"))
        }
        try setPreferences(selection)
    }

    func closePreferences() { preferencesPage?.cancel() }

    /// 重新打开数据使用同意的设置。放在游戏设置界面的“隐私设置”按钮上。
    public func showPrivacyOptions(from presenter: UIViewController? = nil) async {
        guard !presentingTracking, !presentingConsent, NPStartupPolicy.hasAdMobAppID, config.consentEnabled, isAgreementAccepted else { return }
        presentingConsent = true
        defer { presentingConsent = false }
        consentGeneration += 1
        let generation = consentGeneration
        // 重新打开表单不能代替本轮 UMP 更新。保留用户撤回入口，失败或尚未更新时仍禁止请求。
        let previouslyUpdated = umpUpdated
        umpUpdated = false
        onConsentChanged?()
        do {
            try await ConsentForm.presentPrivacyOptionsForm(from: NPDialogs.top(from: presenter))
            guard generation == consentGeneration else { return }
            umpUpdated = previouslyUpdated
        } catch {
            NPLog.d("Privacy options: \(error.localizedDescription)")
        }
        onConsentChanged?()
    }

    var hasPrivacyPolicy: Bool { !config.privacyPolicyUrl.isEmpty }
    var hasTerms: Bool { !config.termsUrl.isEmpty }

    @discardableResult
    public func openPrivacyPolicy() -> Bool { open(config.privacyPolicyUrl) }

    @discardableResult
    public func openTerms() -> Bool { open(config.termsUrl) }

    /// 返回值表示已发起打开请求。若系统异步拒绝打开页面，尝试客服邮箱。
    @discardableResult
    public func openSupport() -> Bool {
        let settings = config
        let email = NPFeatureRules.supportEmailURL(settings.supportEmail)
        if !settings.supportUrl.isEmpty {
            if settings.embeddedWebEnabled {
                if NicePlay.features.openWeb(.support) { return true }
            } else if let url = NPFeatureRules.supportURL(settings.supportUrl) {
                UIApplication.shared.open(url, options: [:]) { opened in
                    if !opened { Self.openSupportMail(email) }
                }
                return true
            }
        }
        return Self.openSupportMail(email)
    }

    @discardableResult
    private static func openSupportMail(_ url: URL?) -> Bool {
        guard let url else {
            NPToast.show(NPStrings.get("support_unavailable"))
            return false
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened { NPToast.show(NPStrings.get("support_unavailable")) }
        }
        return true
    }

    private func open(_ address: String) -> Bool {
        guard !address.isEmpty, let url = URL(string: address), let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) else { return false }
        UIApplication.shared.open(url)
        return true
    }

}
