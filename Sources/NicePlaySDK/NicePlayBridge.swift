import UIKit

/// 给游戏引擎（Unity、Cocos 等）用的桥接层：所有功能通过“方法名 + JSON 参数”调用，结果以 JSON 字符串回传。
/// 通用方法与 Android 的 `NicePlayBridge` 共用协议。ATT 和 Firebase 宿主配置由 iOS 适配器单独调用。
///
/// 对引擎暴露的是文件末尾的几个 C 函数。原生 iOS 游戏请直接用 `NicePlay`，不要用这个类。
@MainActor
public enum NicePlayBridge {
    /// 一次调用的结果：`code` 为 0 表示成功，`payload` 是结果 JSON；否则 `code` 是错误码，`payload` 是错误说明。
    public typealias ResultHandler = (_ requestId: Int32, _ code: Int32, _ payload: String) -> Void
    /// SDK 主动发出的通知：`login`（payload 是玩家 JSON）、`logout`（空对象）、`bindingsChanged`（玩家 JSON）、
    /// `analytics`（`{name, params}`，SDK 的内置事件）、`ad`（`{format, event, placement}`，广告状态）。
    public typealias EventHandler = (_ name: String, _ payload: String) -> Void

    static var onResult: ResultHandler?
    private static var eventHandler: EventHandler?
    private static var onEvent: EventHandler? { active ? eventHandler : nil }
    private static var urlObserver: NSObjectProtocol?
    private static var active = false

    public static func setHandlers(onResult: ResultHandler?, onEvent: EventHandler?) {
        self.onResult = onResult
        self.eventHandler = onEvent
    }

    /// 初始化，对应 `NicePlay.initialize`。`optionsJson` 的字段：baseUrl、appId、appKey（必填），
    /// adjustSandbox、googleClientId、autoGuestLogin、debug、region、language、requireExplicitConsent（可选）。
    public static func initialize(optionsJson: String) {
        let json = parse(optionsJson)
        var options = NicePlayOptions(baseURL: json["baseUrl"] as? String ?? "", appId: text(json["appId"]), appKey: json["appKey"] as? String ?? "")
        options.adjustSandbox = NPAdjustPolicy.boolean(json["adjustSandbox"]) ?? false
        options.googleClientID = json["googleClientId"] as? String ?? ""
        options.autoGuestLogin = json["autoGuestLogin"] as? Bool ?? true
        options.debug = json["debug"] as? Bool ?? false
        options.region = json["region"] as? String ?? ""
        options.language = json["language"] as? String ?? ""
        options.requireExplicitConsent = NPAdjustPolicy.boolean(json["requireExplicitConsent"]) ?? (json["requireExplicitConsent"] != nil)
        active = NicePlay.initialize(options)
        guard active else { return }
        NicePlay.onLogin = { user in onEvent?("login", string(userJSON(user))) }
        NicePlay.onLogout = { onEvent?("logout", "{}") }
        NicePlay.onBindingsChanged = { user in onEvent?("bindingsChanged", string(userJSON(user))) }
        NicePlay.analytics.onEvent = { name, params in onEvent?("analytics", string(["name": name, "params": params])) }
        NicePlay.analytics.onAttributionChanged = { data in onEvent?("analytics.attributionChanged", string(data)) }
        NicePlay.analytics.onDeepLink = { url, deferred in onEvent?("analytics.deepLink", string(["url": url, "deferred": deferred])) }
        NicePlay.ads.onAdEvent = { event in onEvent?("ad", string(["format": event.format, "event": event.event, "placement": event.placement])) }
        // Unity 收到“用地址打开应用”时会发这个通知，第三方登录跳回游戏靠它
        if urlObserver == nil {
            urlObserver = NotificationCenter.default.addObserver(forName: Notification.Name("kUnityOnOpenURL"), object: nil, queue: .main) { note in
                guard let url = note.userInfo?["url"] as? URL else { return }
                Task { @MainActor in NicePlay.application(open: url) }
            }
        }
    }

    /// 不需要等待的查询，直接返回 JSON 字符串。未知的方法返回空对象。
    public static func query(_ method: String, argsJson: String?) -> String {
        guard active || method == "support.latest" else { return "{}" }
        let args = parse(argsJson)
        switch method {
        case "support.latest":
            guard let info = NicePlay.latestSupport else { return "{}" }
            return string(["traceId": info.traceId, "stage": info.stage, "code": info.code, "timeMs": info.timeMs,
                           "requested": info.requested, "priced": info.priced, "retryable": info.retryable])
        case "analytics.attribution": return string(NicePlay.analytics.attribution)
        case "analytics.adid": return string(["value": NicePlay.analytics.adid ?? ""])
        case "analytics.lastDeepLink": return string(["url": NicePlay.analytics.lastDeepLink ?? ""])
        case "currentUser": return NicePlay.currentUser.map { string(userJSON($0)) } ?? "{}"
        case "ops.status": return string(["status": NicePlay.ops.status, "consentStatus": NicePlay.ops.consentStatus])
        case "guestId": return string(["value": NicePlay.guestId])
        case "initConfig": return string(configJSON(NicePlay.initConfig))
        case "ads.isRewardedReady": return string(["value": NicePlay.ads?.isRewardedReady ?? false])
        case "ads.canOfferRemoveAds": return string(["value": NicePlay.ads?.canOfferRemoveAds ?? false])
        case "privacy.policyStatus":
            let status = NicePlay.privacy.policyStatus
            return string(["version": status.version, "region": status.region, "opsStatus": status.opsStatus, "pending": status.pending])
        case "ads.isInterstitialReady": return string(["value": NicePlay.ads?.isInterstitialReady ?? false])
        case "pay.hasEntitlement": return string(["value": NicePlay.pay?.hasEntitlement(args["productCode"] as? String ?? "") ?? false])
        case "privacy.isPrivacyOptionsRequired": return string(["value": NicePlay.privacy?.isPrivacyOptionsRequired ?? false])
        case "privacy.canRequestAds": return string(["value": NicePlay.privacy?.canRequestAds ?? false])
        case "privacy.preferences":
            let value = NicePlay.privacy.preferences
            return string(["firebase": value.firebase, "adjust": value.adjust,
                           "diagnostics": value.diagnostics, "ops": value.ops])
        case "privacy.consents":
            var result: [String: Any] = ["agreementAccepted": NicePlay.privacy?.isAgreementAccepted ?? false]
            if let push = NicePlay.privacy?.pushConsent { result["pushConsent"] = push }
            if let night = NicePlay.privacy?.nightPushConsent { result["nightPushConsent"] = night }
            return string(result)
        default: return "{}"
        }
    }

    /// 异步调用。结果通过 `onResult` 回传，每次调用恰好回传一次。
    public static func invoke(requestId id: Int32, method: String, argsJson: String?) {
        let args = parse(argsJson)
        let reply = onResult
        let playerCall = method.hasPrefix("ops.") || method == "analytics.setConsent" ||
            method == "privacy.setPreferences" || method == "privacy.showPreferences"
        let owner = playerCall ? NicePlay.currentUser?.token : nil
        Task { @MainActor in
            do {
                guard active, NicePlay.pay != nil else { throw NPError(NPErrorCode.notInitialized, "Call init with valid options first, restart to switch games") }
                if playerCall && owner != NicePlay.currentUser?.token {
                    throw NPError(NPErrorCode.notLoggedIn, "Session changed")
                }
                let result = try await dispatch(method, args)
                guard active else { throw NPError(NPErrorCode.notInitialized, "Initialization changed") }
                reply?(id, 0, string(result))
            } catch let error as NPError {
                // 0 留给“成功”，万一错误码是 0 就按“看不懂的返回”处理
                reply?(id, Int32(error.code == 0 ? NPErrorCode.badResponse : error.code), error.message)
            } catch {
                reply?(id, Int32(NPErrorCode.badResponse), "\(method): \(error.localizedDescription)")
            }
        }
    }

    private static func dispatch(_ method: String, _ args: [String: Any]) async throws -> [String: Any] {
        func required(_ key: String) throws -> String {
            guard let value = args[key] as? String, !value.isEmpty else { throw NPError(NPErrorCode.badResponse, "\(method): missing \(key)") }
            return value
        }
        switch method {
        case "setLanguage":
            guard let language = args["language"] as? String else {
                throw NPError(NPErrorCode.badRequest, "setLanguage: expected language string")
            }
            NicePlay.setLanguage(language)
            return [:]
        case "start": return configJSON(try await NicePlay.start())
        case "login": return userJSON(try await NicePlay.login())
        case "showLogin": return userJSON(try await NicePlay.showLogin())
        case "loginGuest": return userJSON(try await NicePlay.loginGuest())
        case "loginWith": return userJSON(try await NicePlay.login(with: try required("authType")))
        case "bind":
            let outcome = try await NicePlay.bind(try required("authType"))
            return ["bound": outcome.bound, "conflictUserId": outcome.conflictUserId, "switchTicket": outcome.switchTicket]
        case "switchAccount": return userJSON(try await NicePlay.switchAccount(switchTicket: try required("switchTicket")))
        case "logout":
            await NicePlay.logout()
            return [:]
        case "deleteAccount":
            let result = try await NicePlay.deleteAccount()
            return ["deleted": result.deleted, "deleteAt": result.deleteAt]
        case "cancelAccountDeletion": return userJSON(try await NicePlay.cancelAccountDeletion())
        case "unbind": return userJSON(try await NicePlay.unbind(try required("authType")))
        case "reportRole":
            func optional(_ key: String) -> String? { (args[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let role = NPRole(roleId: try required("roleId"), roleName: optional("roleName"), serverId: optional("serverId"), serverName: optional("serverName"),
                              level: (args["level"] as? NSNumber)?.intValue, vipLevel: (args["vipLevel"] as? NSNumber)?.intValue)
            try await NicePlay.reportRole(try required("event"), role: role)
            return [:]
        case "openAppSettings": return ["value": NicePlay.openAppSettings()]
        case "requestReview": return ["value": NicePlay.requestReview()]
        case "showAccountCenter":
            NicePlay.showAccountCenter()
            return [:]
        case "notices":
            return ["items": try await NicePlay.notices().map { ["id": $0.id, "title": $0.title, "content": $0.content, "popup": $0.popup, "updateTime": $0.updateTime] as [String: Any] }]
        case "redeemGift":
            let gift = try await NicePlay.redeemGift(code: try required("code"))
            return ["batchId": gift.batchId, "batchName": gift.batchName, "items": gift.items.map { ["itemId": $0.itemId, "count": $0.count] as [String: Any] }]
        case "reportError":
            let detail = args["detail"] as? String
            NicePlay.reportError(code: args["code"] as? String ?? "", message: args["message"] as? String ?? "", detail: (detail ?? "").isEmpty ? nil : detail)
            return [:]

        case "pay.queryProducts":
            return ["items": try await NicePlay.pay.queryProducts().map {
                ["productCode": $0.productCode, "name": $0.name, "type": $0.type, "price": $0.price, "currency": $0.currency,
                 "owned": $0.owned, "localizedPrice": $0.localizedPrice] as [String: Any]
            }]
        case "pay.purchase":
            func optional(_ key: String) -> String? { (args[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let serverId = (args["serverId"] as? NSNumber)?.intValue ?? 0
            let request = NPPurchaseRequest(productCode: try required("productCode"), serverId: serverId > 0 ? serverId : nil, roleId: optional("roleId"),
                                            roleName: optional("roleName"), cpOrderId: optional("cpOrderId"), extra: optional("extra"),
                                            opsContext: (args["opsContext"] as? [String: Any])?.compactMapValues { $0 as? String })
            return orderJSON(try await NicePlay.pay.purchase(request))
        case "pay.purchaseWithMyCard": throw NPError(NPErrorCode.store, "MyCard is not available on iOS")
        case "pay.recoverPurchases": return ["items": try await NicePlay.pay.recoverPurchases().map(orderJSON)]
        case "pay.restorePurchases": return ["items": try await NicePlay.pay.restorePurchases().map(orderJSON)]
        case "pay.confirmDelivered": return orderJSON(try await NicePlay.pay.confirmDelivered(orderId: try required("orderId")))
        case "pay.pendingDeliveries": return ["items": try await NicePlay.pay.pendingDeliveries().map(orderJSON)]
        case "pay.payChannels": return ["items": [NPPayChannel.apple]]

        case "ads.setPassedLevel":
            NicePlay.ads.setPassedLevel((args["level"] as? NSNumber)?.intValue ?? 0)
            return [:]
        case "ads.showRewarded":
            let result = try await NicePlay.ads.showRewarded(placement: args["placement"] as? String ?? "")
            return ["rewarded": result.rewarded, "rewardId": result.rewardId, "rewardItem": result.rewardItem, "rewardAmount": result.rewardAmount]
        case "ads.confirmReward":
            let status = try await NicePlay.ads.confirmReward(rewardId: try required("rewardId"))
            return ["verified": status.verified, "rewardItem": status.rewardItem, "rewardAmount": status.rewardAmount, "transactionId": status.transactionId]
        case "ads.showInterstitial": return ["value": await NicePlay.ads.showInterstitial(placement: args["placement"] as? String ?? "")]

        case "privacy.setPreferences":
            guard let value = NPPrivacyPreferences(arguments: args) else {
                throw NPError(NPErrorCode.badRequest, "privacy.setPreferences: expected four boolean preferences")
            }
            try NicePlay.privacy.setPreferences(value)
            return [:]
        case "privacy.showPreferences":
            try await NicePlay.privacy.showPreferences()
            return [:]
        case "privacy.requestConsent":
            await NicePlay.privacy.requestConsent()
            return ["value": NicePlay.privacy.canRequestAds]
        case "privacy.requestTrackingAuthorization":
            return ["value": await NicePlay.privacy.requestTrackingAuthorization()]
        case "privacy.showPrivacyOptions":
            await NicePlay.privacy.showPrivacyOptions()
            return [:]
        case "privacy.setPushConsent":
            NicePlay.privacy.setPushConsent(args["pushConsent"] as? Bool, nightPushConsent: args["nightPushConsent"] as? Bool)
            return [:]
        case "privacy.openPrivacyPolicy": return ["value": NicePlay.privacy.openPrivacyPolicy()]
        case "privacy.openTerms": return ["value": NicePlay.privacy.openTerms()]
        case "privacy.openSupport": return ["value": NicePlay.privacy.openSupport()]

        case "analytics.handleDeepLink":
            return ["accepted": NicePlay.analytics.handleDeepLink(try required("url"))]
        case "analytics.prepareFirebaseForStartup":
            return ["value": NicePlay.prepareFirebaseForStartup()]
        case "analytics.firebaseDidConfigure":
            NicePlay.analytics.firebaseDidConfigure()
            return [:]
        case "analytics.setConsent":
            func granted(_ value: Any?) -> Bool {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
                return flag.boolValue
            }
            NicePlay.analytics.setConsent(firebase: granted(args["firebase"]), adjust: granted(args["adjust"]),
                                          diagnostics: granted(args["diagnostics"]))
            return [:]
        case "ops.setConsent":
            guard let value = NPAdjustPolicy.boolean(args["granted"]) else {
                throw NPError(NPErrorCode.badRequest, "ops.setConsent: expected granted")
            }
            return ["accepted": NicePlay.ops.setConsent(value)]
        case "ops.setPlayable":
            guard let value = NPAdjustPolicy.boolean(args["playable"]) else {
                throw NPError(NPErrorCode.badRequest, "ops.setPlayable: expected playable")
            }
            NicePlay.ops.setPlayable(value)
            return [:]
        case "ops.report":
            guard let params = args["params"] as? [String: Any] else {
                throw NPError(NPErrorCode.badRequest, "ops.report: expected params")
            }
            let board = (args["boardId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let status = await NicePlay.ops.report(try required("eventName"), params: params,
                                                   boardId: board, eventId: try required("eventId"))
            return ["status": status]
        case "analytics.trackEvent":
            let params = (args["params"] as? [String: Any])?.mapValues { text($0) }
            NicePlay.analytics.trackEvent(try required("eventToken"), params: params)
            return [:]

        default: break
        }
        // 扩展命令按完整路由匹配，确保发布包可逐项验收。Unity 仍使用原始短命令。
        switch "niceplay.sdk." + method {
        case "niceplay.sdk.features.setFloating":
            return ["value": NicePlay.features.setFloating(visible: NPAdjustPolicy.boolean(args["visible"]) == true)]
        case "niceplay.sdk.features.openWeb":
            guard let page = NPWebPage(rawValue: try required("page")) else { throw NPError(NPErrorCode.badRequest, "Unknown web page") }
            return ["value": NicePlay.features.openWeb(page)]
        case "niceplay.sdk.features.share":
            guard let type = NPShareType(rawValue: try required("type")) else { throw NPError(NPErrorCode.badRequest, "Unknown share type") }
            let status = try await NicePlay.features.share(type: type, value: try required("value"), text: args["text"] as? String ?? "")
            return ["status": status.rawValue]
        case "niceplay.sdk.qr.create":
            let challenge = try await NicePlay.qr.create()
            return ["qrText": challenge.qrText, "expiresIn": challenge.expiresIn]
        case "niceplay.sdk.qr.poll": return ["status": try await NicePlay.qr.poll().rawValue]
        case "niceplay.sdk.qr.confirm": return ["value": try await NicePlay.qr.confirm(qrText: try required("qrText"))]
        case "niceplay.sdk.qr.pick": return ["value": try await NicePlay.qr.pick()]
        case "niceplay.sdk.ads.showBanner": return ["value": await NicePlay.ads.showBanner(top: NPAdjustPolicy.boolean(args["top"]) == true)]
        case "niceplay.sdk.ads.hideBanner": return ["value": NicePlay.ads.hideBanner()]
        case "niceplay.sdk.ads.loadAppOpen": return ["value": await NicePlay.ads.loadAppOpen()]
        case "niceplay.sdk.ads.showAppOpen": return ["value": await NicePlay.ads.showAppOpen(placement: args["placement"] as? String ?? "")]
        default: throw NPError(NPErrorCode.badResponse, "Unknown bridge method: \(method)")
        }
    }

    // MARK: 数据格式（和 Android 的桥接保持一致）

    private static func userJSON(_ user: NPUser) -> [String: Any] {
        ["userId": user.userId, "token": user.token, "expireAt": user.expireAt, "authType": user.authType, "newUser": user.newUser,
         "isGuest": user.isGuest, "offline": user.offline, "loginReason": user.loginReason, "deleteAt": user.deleteAt,
         "binds": user.binds.map { ["authType": $0.authType, "nickname": $0.nickname, "avatar": $0.avatar] }]
    }

    private static func configJSON(_ config: NPInitConfig) -> [String: Any] {
        ["appId": config.appId, "gameName": config.gameName, "loginChannels": config.loginChannels.map { $0.channel },
         "adsEnabled": config.ads.enabled && NPStartupPolicy.hasAdMobAppID && config.ads.matchesInstalledApp, "removeAdsProductCode": config.ads.removeAdsProductCode,
         "privacyPolicyUrl": config.privacy.privacyPolicyUrl, "termsUrl": config.privacy.termsUrl,
         "supportUrl": config.privacy.supportUrl, "supportEmail": config.privacy.supportEmail,
         "floatingEnabled": config.privacy.floatingEnabled, "embeddedWebEnabled": config.privacy.embeddedWebEnabled,
         "shareEnabled": config.privacy.shareEnabled, "qrLoginEnabled": config.privacy.qrLoginEnabled,
         "deleteAccountEnabled": config.privacy.deleteAccountEnabled, "agreementVersion": config.privacy.agreementVersion,
         "deleteCoolingDays": config.privacy.deleteCoolingDays, "guestPayEnabled": config.privacy.guestPayEnabled]
    }

    private static func orderJSON(_ order: NPOrder) -> [String: Any] {
        ["orderId": order.orderId, "productCode": order.productCode, "productType": order.productType, "payChannel": order.payChannel,
         "status": order.status, "deliveryMode": order.deliveryMode, "deliveryStatus": order.deliveryStatus,
         "paidAmount": order.paidAmount.map { String($0) } ?? "", "paidCurrency": order.paidCurrency,
         "needClientDeliver": order.needClientDeliver, "sandbox": order.sandbox, "cpOrderId": order.cpOrderId, "extra": order.extra]
    }

    private static func parse(_ json: String?) -> [String: Any] {
        guard let data = json?.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return object
    }

    private static func string(_ json: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func text(_ value: Any?) -> String {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return ""
    }
}

// MARK: 给引擎调用的 C 接口

/// 引擎注册两个 C 回调。回调里的字符串只在回调期间有效，引擎要自己复制。都在主线程回调。
@_cdecl("np_bridge_set_callbacks")
public func np_bridge_set_callbacks(_ onResult: (@convention(c) (Int32, Int32, UnsafePointer<CChar>?) -> Void)?,
                                    _ onEvent: (@convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void)?) {
    npBridgeOnMain {
        NicePlayBridge.setHandlers(
            onResult: onResult.map { callback in { id, code, payload in payload.withCString { callback(id, code, $0) } } },
            onEvent: onEvent.map { callback in { name, payload in name.withCString { n in payload.withCString { p in callback(n, p) } } } })
    }
}

@_cdecl("np_bridge_init")
public func np_bridge_init(_ optionsJson: UnsafePointer<CChar>?) {
    let options = optionsJson.map { String(cString: $0) } ?? "{}"
    npBridgeOnMain { NicePlayBridge.initialize(optionsJson: options) }
}

@_cdecl("np_bridge_invoke")
public func np_bridge_invoke(_ requestId: Int32, _ method: UnsafePointer<CChar>?, _ argsJson: UnsafePointer<CChar>?) {
    let name = method.map { String(cString: $0) } ?? ""
    let args = argsJson.map { String(cString: $0) }
    npBridgeOnMain { NicePlayBridge.invoke(requestId: requestId, method: name, argsJson: args) }
}

/// 返回的字符串由调用方用 free 释放（Unity 的字符串封送会自动做）。
@_cdecl("np_bridge_query")
public func np_bridge_query(_ method: UnsafePointer<CChar>?, _ argsJson: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    let name = method.map { String(cString: $0) } ?? ""
    let args = argsJson.map { String(cString: $0) }
    var result = "{}"
    npBridgeOnMain { result = NicePlayBridge.query(name, argsJson: args) }
    return strdup(result)
}

/// 引擎的脚本线程在 iOS 上就是主线程；万一从别的线程调进来，同步切到主线程执行。
private func npBridgeOnMain(_ work: @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(work)
    } else {
        DispatchQueue.main.sync { MainActor.assumeIsolated(work) }
    }
}
