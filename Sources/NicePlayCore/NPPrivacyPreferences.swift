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

/// 选项展示和采集许可分开。显示旧偏好时，临时暂停不会变成撤回或开启。
public struct NPPreferenceResolution: Equatable, Sendable {
    public let value: NPPrivacyPreferences
    public let ask: Set<NPDataPurpose>
    public let explicit: Set<NPDataPurpose>
    public let automatic: Set<NPDataPurpose>

    public func permits(_ purpose: NPDataPurpose, policy: NPPurposePolicy?) -> Bool {
        value[purpose] && policy?.permits(purpose, choice: explicit.contains(purpose) ? true : nil) == true
    }
}

/// 存储由 NPStorageScope 隔离游戏及服务环境。Ops 已有独立的撤回队列，以其状态为准。
public final class NPPreferenceStore {
    private struct Decision: Codable {
        let field: String
        let selected: Bool
        let source: String
        let agreementVersion: Int
        let purposeVersion: Int?
        let timeMs: Int64?
    }

    private struct Record: Codable {
        let version: Int
        var firebase: Bool?
        var adjust: Bool?
        var diagnostics: Bool?
        var sources: [String: Decision]?
        var history: [Decision]?

        subscript(_ field: NPDataPurpose) -> Bool? {
            get {
                switch field {
                case .firebase: return firebase
                case .adjust: return adjust
                case .diagnostics: return diagnostics
                case .ops: return nil
                }
            }
            set {
                switch field {
                case .firebase: firebase = newValue
                case .adjust: adjust = newValue
                case .diagnostics: diagnostics = newValue
                case .ops: break
                }
            }
        }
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
        var result = saved
        // 旧记录没有可证明的授权时间和来源。保留拒绝，不能把迁移当作新明示同意。
        for purpose in Self.analyticsFields where result.sources?[purpose.rawValue] == nil {
            guard let selected = result[purpose] else { continue }
            var sources = result.sources ?? [:]
            sources[purpose.rawValue] = Decision(field: purpose.rawValue, selected: selected, source: "MIGRATED",
                                                 agreementVersion: saved.version, purposeVersion: nil, timeMs: nil)
            result.sources = sources
        }
        guard version != saved.version else { return result }
        // 协议更新保留关闭项，旧版本的主动开启不再充当本版明示同意。
        return Record(version: version, firebase: saved.firebase == false ? false : nil,
                      adjust: saved.adjust == false ? false : nil, diagnostics: saved.diagnostics == false ? false : nil,
                      sources: result.sources, history: result.history)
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

    private static let analyticsFields: Set<NPDataPurpose> = [.firebase, .adjust, .diagnostics]

    private func recordDefaults(_ fields: Set<NPDataPurpose>, player: String, version: Int, policy: NPPurposePolicy) {
        guard !fields.isEmpty else { return }
        let name = key(player) + ".defaults"
        var records = store.string(name).flatMap { try? JSONDecoder().decode([String: Decision].self, from: Data($0.utf8)) } ?? [:]
        var changed = false
        for field in fields {
            let previous = records[field.rawValue]
            if previous?.purposeVersion == policy.version && previous?.agreementVersion == version { continue }
            records[field.rawValue] = Decision(field: field.rawValue, selected: true, source: "DEFAULT",
                                               agreementVersion: version, purposeVersion: policy.version, timeMs: npSystemClock())
            changed = true
        }
        if changed, let encoded = try? JSONEncoder().encode(records) {
            store.set(name, String(decoding: encoded, as: UTF8.self))
        }
    }

    /// 0.3.11 客户端只从在线策略恢复默认值。无策略时保留玩家记录但不调用采集服务。
    public func resolve(player: String, version: Int, policy: NPPurposePolicy?, ops: Bool,
                        staged: NPPrivacyPreferences? = nil) -> NPPreferenceResolution {
        var value = NPPrivacyPreferences(requireExplicitConsent: true)
        value.ops = ops
        guard !player.isEmpty else { return NPPreferenceResolution(value: value, ask: [], explicit: [], automatic: []) }
        var saved = record(store.string(key(player)), version: version)
        if let staged, saved == nil {
            // 登录前调用的旧接口没有对应的在线玩家和策略，只能保留关闭，不能作为明示同意。
            let disabled = Self.analyticsFields.filter { !staged[$0] }
            if !disabled.isEmpty {
                _ = saveDecisions(staged, player: player, version: version, policy: policy, fields: disabled)
                saved = record(store.string(key(player)), version: version)
                if saved == nil {
                    var temporary = Record(version: version)
                    for field in disabled { temporary[field] = false }
                    saved = temporary
                }
            }
        }
        var ask = Set<NPDataPurpose>()
        var explicit = Set<NPDataPurpose>()
        var automatic = Set<NPDataPurpose>()
        for field in Self.analyticsFields {
            if saved?[field] == false { continue }
            let previous = saved?.sources?[field.rawValue]
            if saved?[field] == true, previous?.source == "EXPLICIT", previous?.agreementVersion == version,
               previous?.purposeVersion == policy?.version, policy != nil {
                value[field] = true
                explicit.insert(field)
                continue
            }
            let rule = policy?.rule(field) ?? .off
            value[field] = rule == .defaultOn && defaults[field]
            if value[field] { automatic.insert(field) }
            if rule == .off && saved?[field] == true { value[field] = true }
            if rule == .ask || (rule == .defaultOn && !defaults[field]) { ask.insert(field) }
        }
        if let policy { recordDefaults(automatic, player: player, version: version, policy: policy) }
        return NPPreferenceResolution(value: value, ask: ask, explicit: explicit, automatic: automatic)
    }

    /// 保存设置时只记录玩家改变的项目，保留其余项目的默认来源。旧授权接口显式传入前三项。
    public func save(_ value: NPPrivacyPreferences, player: String, version: Int, explicitAnalytics: Bool = false,
                     commitOps: () -> Bool = { true }) -> Bool {
        guard !player.isEmpty else { return false }
        let name = key(player)
        let raw = store.string(name)
        let old = record(raw, version: version)
        let changed = Self.analyticsFields.filter { field in
            explicitAnalytics || !defaults[field] || value[field] != (old?[field] ?? defaults[field])
        }
        return saveDecisions(value, player: player, version: version, policy: nil, fields: changed, commitOps: commitOps)
    }

    /// 仅修改本次表单实际征求的用途，保留其他字段及其原始来源、协议版本和时间。
    public func saveDecisions(_ value: NPPrivacyPreferences, player: String, version: Int,
                              policy: NPPurposePolicy?, fields: Set<NPDataPurpose>, commitOps: () -> Bool = { true }) -> Bool {
        guard !player.isEmpty else { return false }
        let changed = fields.intersection(Self.analyticsFields)
        guard !changed.isEmpty else { return commitOps() }
        let name = key(player)
        let raw = store.string(name)
        var updated = record(raw, version: version) ?? Record(version: version)
        var sources = updated.sources ?? [:]
        var history = updated.history ?? []
        let now = npSystemClock()
        for field in NPDataPurpose.allCases where changed.contains(field) {
            let selected = value[field]
            updated[field] = selected
            let decision = Decision(field: field.rawValue, selected: selected, source: selected ? "EXPLICIT" : "WITHDRAWN",
                                    agreementVersion: version, purposeVersion: policy?.version, timeMs: now)
            sources[field.rawValue] = decision
            history.append(decision)
        }
        updated.sources = sources
        updated.history = Array(history.suffix(16))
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
        if !player.isEmpty {
            store.set(key(player), nil)
            store.set(key(player) + ".defaults", nil)
        }
    }
}
