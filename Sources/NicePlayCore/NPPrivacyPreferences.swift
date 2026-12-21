import Foundation

/// 玩家偏好，不代表 ATT、UMP、宿主集成和服务端等条件已经满足。
public struct NPPrivacyPreferences: Equatable, Sendable {
    public var firebase: Bool
    public var adjust: Bool
    public var diagnostics: Bool
    public var ops: Bool

    public init(firebase: Bool, adjust: Bool, diagnostics: Bool, ops: Bool) {
        self.firebase = firebase
        self.adjust = adjust
        self.diagnostics = diagnostics
        self.ops = ops
    }

    public init(requireExplicitConsent: Bool = false) {
        let enabled = !requireExplicitConsent
        self.init(firebase: enabled, adjust: enabled, diagnostics: enabled, ops: enabled)
    }

    /// Unity 传入的值必须是四个 JSON 布尔值，拒绝数字、字符串和缺失字段。
    public init?(arguments: [String: Any]) {
        guard let firebase = NPAdjustPolicy.boolean(arguments["firebase"]),
              let adjust = NPAdjustPolicy.boolean(arguments["adjust"]),
              let diagnostics = NPAdjustPolicy.boolean(arguments["diagnostics"]),
              let ops = NPAdjustPolicy.boolean(arguments["ops"]) else { return nil }
        self.init(firebase: firebase, adjust: adjust, diagnostics: diagnostics, ops: ops)
    }
}

/// 存储由 NPStorageScope 隔离游戏及服务环境。Ops 已有独立的撤回队列，以其状态为准。
public final class NPPreferenceStore {
    private struct Record: Codable {
        let version: Int
        let firebase: Bool?
        let adjust: Bool?
        let diagnostics: Bool?
    }

    private let store: NPStore
    public let defaults: NPPrivacyPreferences

    public init(store: NPStore, requireExplicitConsent: Bool) {
        self.store = store
        defaults = NPPrivacyPreferences(requireExplicitConsent: requireExplicitConsent)
    }

    private func key(_ player: String) -> String {
        "np.preferences." + NPSigner.sha256Hex(Data(player.utf8))
    }

    private func record(_ raw: String?, version: Int) -> Record? {
        guard let raw else { return nil }
        guard let saved = try? JSONDecoder().decode(Record.self, from: Data(raw.utf8)) else {
            // 损坏的记录可能含有撤回，不能视作新玩家。
            return Record(version: version, firebase: false, adjust: false, diagnostics: false)
        }
        guard version != saved.version else { return saved }
        // 协议更新保留关闭项，旧版本的主动开启不再充当本版明示同意。
        return Record(version: version, firebase: saved.firebase == false ? false : nil,
                      adjust: saved.adjust == false ? false : nil, diagnostics: saved.diagnostics == false ? false : nil)
    }

    public func hasRecord(player: String) -> Bool {
        !player.isEmpty && store.string(key(player)) != nil
    }

    public func preferences(player: String, version: Int, ops: Bool, staged: NPPrivacyPreferences? = nil) -> NPPrivacyPreferences {
        guard !player.isEmpty else { return defaults }
        if var staged, !hasRecord(player: player) {
            // 旧接口可能在登录前已指定关闭。写入失败也应保留本次会话的选择，不能回退到默认开启。
            staged.ops = ops
            _ = save(staged, player: player, version: version, explicitAnalytics: true)
            return staged
        }
        let saved = record(store.string(key(player)), version: version)
        return NPPrivacyPreferences(firebase: saved?.firebase ?? defaults.firebase,
                                    adjust: saved?.adjust ?? defaults.adjust,
                                    diagnostics: saved?.diagnostics ?? defaults.diagnostics, ops: ops)
    }

    /// 保存设置时只记录玩家改变的项目，保留其余项目的默认来源。旧授权接口显式传入前三项。
    public func save(_ value: NPPrivacyPreferences, player: String, version: Int, explicitAnalytics: Bool = false,
                     commitOps: () -> Bool = { true }) -> Bool {
        guard !player.isEmpty else { return false }
        let name = key(player)
        let raw = store.string(name)
        let old = record(raw, version: version)
        func decision(_ previous: Bool?, _ next: Bool, _ fallback: Bool) -> Bool? {
            if explicitAnalytics || !fallback || next != (previous ?? fallback) { return next }
            return previous
        }
        let updated = Record(version: version, firebase: decision(old?.firebase, value.firebase, defaults.firebase),
                             adjust: decision(old?.adjust, value.adjust, defaults.adjust),
                             diagnostics: decision(old?.diagnostics, value.diagnostics, defaults.diagnostics))
        if updated.firebase == nil && updated.adjust == nil && updated.diagnostics == nil { return commitOps() }
        guard let data = try? JSONEncoder().encode(updated) else { return false }
        let encoded = String(decoding: data, as: UTF8.self)
        store.set(name, encoded)
        guard store.string(name) == encoded, commitOps() else {
            store.set(name, raw)
            return false
        }
        return true
    }

    public func delete(player: String) {
        if !player.isEmpty { store.set(key(player), nil) }
    }
}
