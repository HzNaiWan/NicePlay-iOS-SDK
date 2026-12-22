import Foundation

/// 登录方式。值与服务器的 authType 一致。
public enum NPAuthType {
    public static let guest = "GUEST"
    public static let google = "GOOGLE"
    public static let facebook = "FACEBOOK"
    public static let tiktok = "TIKTOK"
    public static let apple = "APPLE"
}

public enum NPPayChannel {
    public static let apple = "APPLE"
    public static let google = "GOOGLE"
    public static let mycard = "MYCARD"
}

typealias JSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func str(_ key: String) -> String {
        if let value = self[key] as? String { return value }
        if let value = self[key] as? NSNumber { return value.stringValue }
        return ""
    }
    func int(_ key: String, _ defaultValue: Int = 0) -> Int { (self[key] as? NSNumber)?.intValue ?? defaultValue }
    func int64(_ key: String) -> Int64 { (self[key] as? NSNumber)?.int64Value ?? 0 }
    func double(_ key: String) -> Double { (self[key] as? NSNumber)?.doubleValue ?? 0 }
    func bool(_ key: String, _ defaultValue: Bool = false) -> Bool { self[key] as? Bool ?? defaultValue }
    func object(_ key: String) -> JSON? { self[key] as? JSON }
    func objects(_ key: String) -> [JSON] { self[key] as? [JSON] ?? [] }
    func strings(_ key: String) -> [String] { self[key] as? [String] ?? [] }
}

public struct NPLoginChannel {
    public let channel: String
    public let params: [String: Any]

    /// Google、Apple 的客户端 ID 列表
    public var clientIds: [String] { params.strings("clientIds") }
    public var facebookAppId: String { params.str("appId") }
    public var tiktokClientKey: String { params.str("clientKey") }
    public var tiktokRedirectUri: String { params.str("redirectUri") }
}

public struct NPAdsConfig: Equatable {
    public let enabled: Bool
    public let admobAppId: String
    public let bannerUnitId: String
    public let appOpenUnitId: String
    public let appOpenIntervalSeconds: Int
    public let rewardedUnitId: String
    public let interstitialUnitId: String
    public let interstitialProtectLevel: Int
    public let interstitialProtectMinutes: Int
    public let interstitialIntervalSeconds: Int
    public let interstitialDailyCap: Int
    public let interstitialAfterRewardedSeconds: Int
    public let rewardedDailyCap: Int
    public let rewardedCooldownSeconds: Int
    public let removeAdsProductCode: String
    public let serverVerify: Bool
    public let testDeviceIds: [String]

    public init(json: [String: Any]?) {
        let j = json ?? [:]
        enabled = j.bool("enabled")
        admobAppId = j.str("admobAppId")
        bannerUnitId = j.str("bannerUnitId").trimmingCharacters(in: .whitespacesAndNewlines)
        appOpenUnitId = j.str("appOpenUnitId").trimmingCharacters(in: .whitespacesAndNewlines)
        let interval = j["appOpenIntervalSeconds"]
        let zero = NPAdjustPolicy.boolean(interval) == nil && (interval as? NSNumber)?.stringValue == "0"
        appOpenIntervalSeconds = zero ? 0 : NPAdjustPolicy.positiveVersion(interval) ?? 300
        rewardedUnitId = j.str("rewardedUnitId")
        interstitialUnitId = j.str("interstitialUnitId")
        interstitialProtectLevel = j.int("interstitialProtectLevel")
        interstitialProtectMinutes = j.int("interstitialProtectMinutes")
        interstitialIntervalSeconds = j.int("interstitialIntervalSeconds")
        interstitialDailyCap = j.int("interstitialDailyCap")
        interstitialAfterRewardedSeconds = j.int("interstitialAfterRewardedSeconds")
        rewardedDailyCap = j.int("rewardedDailyCap")
        rewardedCooldownSeconds = j.int("rewardedCooldownSeconds")
        removeAdsProductCode = j.str("removeAdsProductCode")
        serverVerify = j.bool("serverVerify")
        testDeviceIds = j.strings("testDeviceIds")
    }
}

public struct NPPrivacyConfig: Equatable {
    public let privacyPolicyUrl: String
    public let termsUrl: String
    public let floatingEnabled: Bool
    public let embeddedWebEnabled: Bool
    public let shareEnabled: Bool
    public let qrLoginEnabled: Bool
    public let activityUrl: String
    public let webAllowedHosts: [String]
    public let supportUrl: String
    public let supportEmail: String
    public let consentEnabled: Bool
    public let attEnabled: Bool
    public let agreementRequired: Bool
    public let deleteAccountEnabled: Bool
    /// 协议版本号。后台加 1 后，同意过旧版本的玩家会被重新征求同意
    public let agreementVersion: Int
    /// 韩国地区是否用逐项勾选的条款页（必选两项，推送两项可选）
    public let krTermsEnabled: Bool
    /// 注销冷静期天数，0 表示立即注销
    public let deleteCoolingDays: Int
    /// 只有服务端明确返回布尔 true 才允许在线游客新下单。最终权限由下单接口复核。
    public let guestPayEnabled: Bool

    public init(json: [String: Any]?) {
        let j = json ?? [:]
        privacyPolicyUrl = j.str("privacyPolicyUrl")
        termsUrl = j.str("termsUrl")
        floatingEnabled = NPAdjustPolicy.boolean(j["floatingEnabled"]) == true
        embeddedWebEnabled = NPAdjustPolicy.boolean(j["embeddedWebEnabled"]) == true
        shareEnabled = NPAdjustPolicy.boolean(j["shareEnabled"]) == true
        qrLoginEnabled = NPAdjustPolicy.boolean(j["qrLoginEnabled"]) == true
        activityUrl = j.str("activityUrl")
        webAllowedHosts = j.strings("webAllowedHosts").map { $0.lowercased() }.filter(NPAdjustPolicy.validHost)
        supportUrl = j.str("supportUrl")
        supportEmail = j.str("supportEmail")
        consentEnabled = j.bool("consentEnabled", true)
        attEnabled = j.bool("attEnabled", true)
        agreementRequired = j.bool("agreementRequired")
        deleteAccountEnabled = j.bool("deleteAccountEnabled", true)
        agreementVersion = j.int("agreementVersion", 1)
        krTermsEnabled = j.bool("krTermsEnabled")
        deleteCoolingDays = j.int("deleteCoolingDays")
        guestPayEnabled = NPAdjustPolicy.boolean(j["guestPayEnabled"]) == true
    }
}

/// init 接口的返回。`raw` 会被缓存到本地，下次启动连不上服务器时用上一次的配置。
public struct NPInitConfig {
    public let raw: [String: Any]
    public let appId: String
    public let gameName: String
    public let serverTime: Int64
    public let loginChannels: [NPLoginChannel]
    public let ads: NPAdsConfig
    public let privacy: NPPrivacyConfig

    public init(raw: [String: Any]) {
        self.raw = raw
        appId = raw.str("appId")
        gameName = raw.str("gameName")
        serverTime = raw.int64("serverTime")
        loginChannels = raw.objects("loginChannels").map { NPLoginChannel(channel: $0.str("channel"), params: $0.object("params") ?? [:]) }
        ads = NPAdsConfig(json: raw.object("ads"))
        privacy = NPPrivacyConfig(json: raw.object("privacy"))
    }

    public func loginChannel(_ channel: String) -> NPLoginChannel? { loginChannels.first { $0.channel == channel } }
}

public struct NPBind: Equatable {
    public let authType: String
    public let nickname: String
    public let avatar: String

    static func list(_ array: [JSON]) -> [NPBind] { array.map { NPBind(authType: $0.str("authType"), nickname: $0.str("nickname"), avatar: $0.str("avatar")) } }
}

/// 登录后的玩家。
///
/// `offline` 为 true 表示离线状态：服务器暂时连不上，SDK 先用本地信息让玩家进游戏。
/// 首次启动就没网的离线游客 `userId`、`token` 都为空；联网后 SDK 会自动补登录。
public struct NPUser: Equatable {
    public let userId: String
    public let token: String
    public let expireAt: Int64
    public let authType: String
    public let newUser: Bool
    public let binds: [NPBind]
    public let offline: Bool
    /// 账号在注销冷静期内时，是正式注销的时间（毫秒时间戳）；否则为 0
    public let deleteAt: Int64
    /// 这次登录是怎么来的，见 `NPLoginReason`。游戏可以据此决定要不要重新进服
    public let loginReason: String

    public var isGuest: Bool { !binds.contains { [NPAuthType.google, NPAuthType.facebook, NPAuthType.apple, NPAuthType.tiktok].contains($0.authType) } }

    /// 账号是否已申请注销、还在冷静期内
    public var isDeletionPending: Bool { deleteAt > 0 }

    init(json: JSON, offline: Bool = false) {
        userId = json.str("userId")
        token = json.str("token")
        expireAt = json.int64("expireAt")
        authType = json.str("authType")
        newUser = json.bool("newUser")
        binds = NPBind.list(json.objects("binds"))
        self.offline = offline
        deleteAt = json.int64("deleteAt")
        loginReason = NPLoginReason.login
    }

    init(userId: String, token: String, expireAt: Int64, authType: String, newUser: Bool, binds: [NPBind], offline: Bool,
         deleteAt: Int64 = 0, loginReason: String = NPLoginReason.login) {
        self.userId = userId; self.token = token; self.expireAt = expireAt; self.authType = authType
        self.newUser = newUser; self.binds = binds; self.offline = offline
        self.deleteAt = deleteAt; self.loginReason = loginReason
    }

    func toJSON() -> JSON {
        ["userId": userId, "token": token, "expireAt": expireAt, "authType": authType, "deleteAt": deleteAt,
         "binds": binds.map { ["authType": $0.authType, "nickname": $0.nickname, "avatar": $0.avatar] }]
    }

    /// 改掉其中几项的副本。`newUser` 不传时变成 false（绑定、离线等后续状态都不是“新玩家”）
    public func with(binds: [NPBind]? = nil, offline: Bool? = nil, deleteAt: Int64? = nil, loginReason: String? = nil, newUser: Bool = false) -> NPUser {
        NPUser(userId: userId, token: token, expireAt: expireAt, authType: authType, newUser: newUser, binds: binds ?? self.binds,
               offline: offline ?? self.offline, deleteAt: deleteAt ?? self.deleteAt, loginReason: loginReason ?? self.loginReason)
    }

    /// 只换登录来由，其余（包括 `newUser`）不变
    public func reason(_ loginReason: String) -> NPUser { with(loginReason: loginReason, newUser: newUser) }
}

/// 登录回调的来由。
public enum NPLoginReason {
    /// 玩家这次启动的首次登录：选了登录方式、游客直接进入，或新注册
    public static let login = "LOGIN"
    /// 用本地保存的登录状态自动登录，玩家没有变
    public static let auto = "AUTO"
    /// 切换到了另一个玩家（账号中心里换号、绑定冲突后切换）。游戏应该按新玩家重新进服
    public static let switched = "SWITCH"
    /// 离线游客联网后补上了真正的登录。玩家 ID 可能从空变成真实 ID，游戏不需要重新进服
    public static let resync = "RESYNC"
}

/// 角色上报的时机。
public enum NPRoleEvent {
    public static let create = "CREATE"
    public static let enter = "ENTER"
    public static let levelUp = "LEVEL_UP"
    public static let exit = "EXIT"
}

/// 玩家在游戏里的角色。不分服的游戏 `serverId` 留空。
public struct NPRole: Equatable {
    public var roleId: String
    public var roleName: String?
    public var serverId: String?
    public var serverName: String?
    public var level: Int?
    public var vipLevel: Int?

    public init(roleId: String, roleName: String? = nil, serverId: String? = nil, serverName: String? = nil, level: Int? = nil, vipLevel: Int? = nil) {
        self.roleId = roleId; self.roleName = roleName; self.serverId = serverId
        self.serverName = serverName; self.level = level; self.vipLevel = vipLevel
    }

    init(json: JSON) {
        roleId = json.str("roleId")
        roleName = json["roleName"] as? String
        serverId = json["serverId"] as? String
        serverName = json["serverName"] as? String
        level = (json["level"] as? NSNumber)?.intValue
        vipLevel = (json["vipLevel"] as? NSNumber)?.intValue
    }

    func toJSON() -> JSON {
        var json: JSON = ["roleId": roleId]
        if let roleName = roleName { json["roleName"] = roleName }
        if let serverId = serverId { json["serverId"] = serverId }
        if let serverName = serverName { json["serverName"] = serverName }
        if let level = level { json["level"] = level }
        if let vipLevel = vipLevel { json["vipLevel"] = vipLevel }
        return json
    }
}

/// SDK 自动记录的事件名。会交给事件监听、Firebase，以及（配置了对应令牌时）Adjust。两端的事件名一致。
public enum NPEvents {
    public static let loginBegin = "np_login_begin"
    public static let login = "np_login"
    public static let register = "np_register"
    public static let loginFailed = "np_login_failed"
    public static let bind = "np_bind"
    public static let agreementAccepted = "np_agreement_accepted"
    public static let roleCreate = "np_role_create"
    public static let enterGame = "np_enter_game"
    public static let firstEnterGame = "np_first_enter_game"
    public static let levelUp = "np_level_up"
    public static let exitGame = "np_exit_game"
    public static let purchaseStart = "np_purchase_start"
    public static let purchaseSuccess = "np_purchase_success"
    public static let purchaseFailed = "np_purchase_failed"
    public static let purchaseCancelled = "np_purchase_cancelled"
    public static let adRewarded = "np_ad_rewarded"
    public static let adInterstitialShown = "np_ad_interstitial_shown"
}

/// 申请注销账号的结果。
public struct NPDeleteResult: Equatable {
    /// true 已经正式注销；false 表示进入了冷静期，`deleteAt` 之前重新登录可以撤销
    public let deleted: Bool
    public let deleteAt: Int64

    init(json: JSON?) {
        deleted = json?.bool("deleted", true) ?? true
        deleteAt = json?.int64("deleteAt") ?? 0
    }
}

/// 第三方登录、绑定时提交给服务器的凭据，各渠道需要的字段见接口文档。
public struct NPCredential {
    public let authType: String
    public var idToken: String?
    public var accessToken: String?
    public var authCode: String?
    public var codeVerifier: String?
    public var nonce: String?

    public init(authType: String, idToken: String? = nil, accessToken: String? = nil, authCode: String? = nil, codeVerifier: String? = nil, nonce: String? = nil) {
        self.authType = authType; self.idToken = idToken; self.accessToken = accessToken
        self.authCode = authCode; self.codeVerifier = codeVerifier; self.nonce = nonce
    }

    func toJSON() -> JSON {
        var json: JSON = ["authType": authType]
        if let idToken = idToken { json["idToken"] = idToken }
        if let accessToken = accessToken { json["accessToken"] = accessToken }
        if let authCode = authCode { json["authCode"] = authCode }
        if let codeVerifier = codeVerifier { json["codeVerifier"] = codeVerifier }
        if let nonce = nonce { json["nonce"] = nonce }
        return json
    }
}

public struct NPBindResult {
    public let status: String
    public let binds: [NPBind]
    public let switchTicket: String
    public let conflictUserId: String

    /// 这个第三方账号已经属于另一个玩家，需要让玩家选择“切换到已有账号”或“取消”。
    public var isConflict: Bool { status == "CONFLICT" }

    init(json: JSON) {
        status = json.str("status")
        binds = NPBind.list(json.objects("binds"))
        switchTicket = json.str("switchTicket")
        conflictUserId = json.str("conflictUserId")
    }
}

public struct NPProduct {
    public let productCode: String
    public let name: String
    /// 1 消耗型，2 非消耗型
    public let type: Int
    /// 后台标价，只作参考；展示给玩家的价格用 `localizedPrice`
    public let price: Double
    public let currency: String
    public let googleProductId: String
    public let appleProductId: String
    public let owned: Bool
    /// App Store 返回的本地化价格（如 “฿35.00”），查询商店后由 SDK 填上，查不到时为空
    public var localizedPrice = ""

    public var isConsumable: Bool { type == 1 }

    init(json: JSON) {
        productCode = json.str("productCode")
        name = json.str("name")
        type = json.int("type", 1)
        price = json.double("price")
        currency = json.str("currency")
        googleProductId = json.str("googleProductId")
        appleProductId = json.str("appleProductId")
        owned = json.bool("owned")
    }
}

/// 下单参数。
public struct NPPurchaseRequest {
    public var productCode: String
    public var serverId: Int?
    public var roleId: String?
    public var roleName: String?
    public var cpOrderId: String?
    public var extra: String?
    /// 可选运营入口。仅支持 entryScene、viewId 和 blockId，不传任意透传内容。
    public var opsContext: [String: String]?

    public init(productCode: String, serverId: Int? = nil, roleId: String? = nil, roleName: String? = nil, cpOrderId: String? = nil, extra: String? = nil,
                opsContext: [String: String]? = nil) {
        self.productCode = productCode; self.serverId = serverId; self.roleId = roleId
        self.roleName = roleName; self.cpOrderId = cpOrderId; self.extra = extra
        self.opsContext = NPOps.checkoutContext(opsContext)
    }

    /// 没填角色的下单参数，用最近一次上报的角色补上（区服 ID 是数字时才补区服）
    public func withRole(_ role: NPRole?) -> NPPurchaseRequest {
        guard let role = role, roleId == nil else { return self }
        var filled = self
        filled.roleId = role.roleId
        if filled.roleName == nil { filled.roleName = role.roleName }
        if filled.serverId == nil, let serverId = role.serverId { filled.serverId = Int(serverId) }
        return filled
    }

    func toJSON(payChannel: String) -> JSON {
        var json: JSON = ["payChannel": payChannel, "productCode": productCode]
        if let serverId = serverId { json["serverId"] = serverId }
        if let roleId = roleId { json["roleId"] = roleId }
        if let roleName = roleName { json["roleName"] = roleName }
        if let cpOrderId = cpOrderId { json["cpOrderId"] = cpOrderId }
        if let extra = extra { json["extra"] = extra }
        if let context = NPOps.checkoutContext(opsContext) { json["opsContext"] = context }
        return json
    }
}

public struct NPOrderTicket {
    public let orderId: String
    public let productCode: String
    public let storeProductId: String
    /// 购买时传给 StoreKit 的 appAccountToken（UUID），服务器靠它把交易对回订单
    public let appAccountToken: String
    public let payUrl: String

    init(json: JSON) {
        orderId = json.str("orderId")
        productCode = json.str("productCode")
        storeProductId = json.str("storeProductId")
        appAccountToken = json.str("appAccountToken")
        payUrl = json.str("payUrl")
    }
}

public struct NPOrder {
    public let orderId: String
    public let productCode: String
    public let productType: Int
    public let payChannel: String
    /// 1 待支付，2 已支付，3 已关闭，4 已退款
    public let status: Int
    public let deliveryMode: Int
    public let deliveryStatus: Int
    /// 为 true 时由游戏客户端把道具发给玩家，发完调用 confirm
    public let needClientDeliver: Bool
    public let sandbox: Bool
    let isExplicitSandbox: Bool?
    let adjustClientVersion: Int?
    public let paidAmount: Double?
    public let paidCurrency: String
    public let cpOrderId: String
    public let extra: String

    public var isPaid: Bool { status == 2 }

    init(json: JSON) {
        orderId = json.str("orderId")
        productCode = json.str("productCode")
        productType = json.int("productType", 1)
        payChannel = json.str("payChannel")
        status = NPAdjustPolicy.positiveVersion(json["status"]) ?? 0
        deliveryMode = NPAdjustPolicy.positiveVersion(json["deliveryMode"]) ?? 0
        deliveryStatus = NPAdjustPolicy.positiveVersion(json["deliveryStatus"]) ?? 0
        needClientDeliver = json.bool("needClientDeliver")
        isExplicitSandbox = NPAdjustPolicy.boolean(json["sandbox"])
        adjustClientVersion = NPAdjustPolicy.positiveVersion(json["adjustClientVersion"])
        sandbox = isExplicitSandbox ?? false
        paidAmount = NPAdjustPolicy.amount(json["paidAmount"])
        paidCurrency = json["paidCurrency"] as? String ?? ""
        cpOrderId = json.str("cpOrderId")
        extra = json.str("extra")
    }
}

public struct NPNotice {
    public let id: Int64
    public let title: String
    public let content: String
    public let popup: Bool
    public let updateTime: Int64

    init(json: JSON) {
        id = json.int64("id")
        title = json.str("title")
        content = json.str("content")
        popup = json.bool("popup")
        updateTime = json.int64("updateTime")
    }
}

public struct NPItem: Equatable {
    public let itemId: String
    public let count: Int64
}

public struct NPGiftResult {
    public let batchId: Int64
    public let batchName: String
    public let items: [NPItem]

    init(json: JSON) {
        batchId = json.int64("batchId")
        batchName = json.str("batchName")
        items = json.objects("items").map { NPItem(itemId: $0.str("itemId"), count: $0.int64("count")) }
    }
}

public struct NPAdRewardStatus {
    public let verified: Bool
    public let rewardItem: String
    public let rewardAmount: Int
    public let transactionId: String

    init(json: JSON) {
        verified = json.bool("verified")
        rewardItem = json.str("rewardItem")
        rewardAmount = json.int("rewardAmount")
        transactionId = json.str("transactionId")
    }
}
