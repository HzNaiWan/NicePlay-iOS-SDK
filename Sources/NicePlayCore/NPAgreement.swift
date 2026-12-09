import Foundation

/// 协议同意状态：玩家同意过的协议版本，以及（韩国条款页里的）推送同意情况。
/// 保存在本地；登录后由 SDK 同步给服务器留档。
public final class NPAgreement: @unchecked Sendable {
    public static let keyLegacy = "np.privacy.agreed"
    public static let keyVersion = "np.privacy.version"
    public static let keyPush = "np.privacy.push"
    public static let keyNightPush = "np.privacy.night_push"
    public static let keySynced = "np.privacy.synced"

    private let store: NPStore

    public init(store: NPStore) {
        self.store = store
    }

    /// 玩家同意过的协议版本，没同意过为 0。早期版本只记了“同意过”，按版本 1 算
    public var acceptedVersion: Int {
        if let saved = store.string(NPAgreement.keyVersion), let version = Int(saved) { return version }
        return store.string(NPAgreement.keyLegacy) == "1" ? 1 : 0
    }

    /// 是否同意接收活动推送；没征求过为 nil
    public var pushConsent: Bool? { flag(NPAgreement.keyPush) }

    /// 是否同意接收夜间推送；没征求过为 nil
    public var nightPushConsent: Bool? { flag(NPAgreement.keyNightPush) }

    /// 是否用韩国的逐项条款页
    public func usesKrTerms(_ config: NPPrivacyConfig, region: String) -> Bool {
        config.krTermsEnabled && region.uppercased() == "KR"
    }

    /// 现在是否要让玩家（重新）同意协议
    public func needsPrompt(_ config: NPPrivacyConfig, region: String) -> Bool {
        if !config.agreementRequired && !usesKrTerms(config, region: region) { return false }
        return acceptedVersion < config.agreementVersion
    }

    public func accept(version: Int, pushConsent: Bool? = nil, nightPushConsent: Bool? = nil) {
        store.set(NPAgreement.keyVersion, String(version))
        setPushConsent(pushConsent, nightPushConsent: nightPushConsent)
    }

    /// 修改推送同意（游戏设置界面里的开关）。传 nil 的那一项保持不变
    public func setPushConsent(_ pushConsent: Bool?, nightPushConsent: Bool?) {
        if let pushConsent = pushConsent { store.set(NPAgreement.keyPush, pushConsent ? "1" : "0") }
        if let nightPushConsent = nightPushConsent { store.set(NPAgreement.keyNightPush, nightPushConsent ? "1" : "0") }
    }

    /// 把同意记录同步给服务器。同一个玩家、同样的内容只报一次；失败了下次登录再报。
    /// - Returns: 是否发出了请求并成功
    @discardableResult
    public func sync(api: NPAPI, userId: String) async -> Bool {
        let version = acceptedVersion
        let push = pushConsent
        let night = nightPushConsent
        if userId.isEmpty || (version == 0 && push == nil && night == nil) { return false }
        let state = "\(userId)|\(version)|\(push.map { $0 ? "1" : "0" } ?? "-")|\(night.map { $0 ? "1" : "0" } ?? "-")"
        if store.string(NPAgreement.keySynced) == state { return false }
        do {
            try await api.saveConsent(agreementVersion: version > 0 ? version : nil, pushConsent: push, nightPushConsent: night)
            store.set(NPAgreement.keySynced, state)
            return true
        } catch {
            return false
        }
    }

    private func flag(_ key: String) -> Bool? {
        switch store.string(key) {
        case "1": return true
        case "0": return false
        default: return nil
        }
    }
}
