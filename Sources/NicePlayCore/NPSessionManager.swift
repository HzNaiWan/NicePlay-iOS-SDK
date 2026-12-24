import Foundation

/// 管理登录状态：游客标识、令牌的保存与恢复、自动登录、离线游客。
///
/// 离线规则：服务器连不上时，游客登录和自动登录不会失败，而是返回 `offline` 为 true 的玩家，让游戏可以先进入；
/// 之后调用 `syncOffline()`（SDK 在回到前台时会自动调）补上真正的登录。
public final class NPSessionManager: @unchecked Sendable {
    public static let keyGuestId = "np.guest_id"
    public static let keyUser = "np.user"

    private let api: NPAPI
    private let store: NPStore
    private let lock = NSLock()
    private var _currentUser: NPUser?

    public init(api: NPAPI, store: NPStore) {
        self.api = api
        self.store = store
    }

    public var currentUser: NPUser? {
        lock.lock(); defer { lock.unlock() }
        return _currentUser
    }

    /// 设备上的游客标识，首次读取时生成并保存。
    public var guestId: String {
        lock.lock(); defer { lock.unlock() }
        if let saved = store.string(NPSessionManager.keyGuestId), saved.count >= 16 { return saved }
        let id = NPClient.randomHex(16)
        store.set(NPSessionManager.keyGuestId, id)
        return id
    }

    // 必须在生成新安装标识之前检查，否则无法区分旧版本升级和重装。
    @_spi(NativeCallbacks) public func validateInstallation() {
        lock.lock(); defer { lock.unlock() }
        guard let text = store.string(Self.keyUser) else { return }
        if let installation = NPStorageScope.existingInstallationId(in: store),
           let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSON {
            // 旧版缓存只在原安装仍存在时允许尝试登录。验证成功后由 save 补写。
            if json["loginDeviceId"] == nil || json["loginDeviceId"] as? String == installation { return }
        }
        clearLocked()
    }

    /// 上次登录保存下来的玩家，没有则为 nil。不发请求。
    public func cachedUser() -> NPUser? {
        guard let text = store.string(NPSessionManager.keyUser), let data = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let user = NPUser(json: json)
        return user.userId.isEmpty || user.token.isEmpty ? nil : user
    }

    /// 启动时的自动登录。
    /// - Returns: 登录后的玩家；本地没有登录状态或令牌已失效时返回 nil，此时应展示登录界面。服务器连不上时返回离线状态的玩家。
    /// - Throws: 账号被封禁（2102）等需要告诉玩家的情况
    public func autoLogin() async throws -> NPUser? {
        guard let cached = cachedUser() else { return nil }
        api.client.token = cached.token
        do {
            return save(try await api.loginToken().reason(NPLoginReason.auto))
        } catch let error as NPError {
            if error.isNetwork { return setCurrent(cached.with(offline: true, loginReason: NPLoginReason.auto)) }
            if error.code == NPErrorCode.serverTokenInvalid || error.code == NPErrorCode.serverAccountDeleted {
                clear()
                return nil
            }
            if error.code == NPErrorCode.serverBanned { clear() }
            throw error
        }
    }

    /// 游客登录。服务器连不上时返回离线游客。
    public func loginGuest() async throws -> NPUser {
        let id = guestId
        do {
            return save(try await api.loginGuest(guestId: id))
        } catch let error as NPError {
            guard error.isNetwork else { throw error }
            if let cached = cachedUser(), cached.authType == NPAuthType.guest { return setCurrent(cached.with(offline: true, loginReason: NPLoginReason.auto)) }
            return offlineGuest()
        }
    }

    /// 本地没有可验证的启动配置时，先允许匿名离线游玩。不发网络请求，不恢复旧令牌。
    public func offlineGuest() -> NPUser {
        api.client.token = nil
        return setCurrent(NPUser(userId: "", token: "", expireAt: 0, authType: NPAuthType.guest, newUser: false,
                                 binds: [NPBind(authType: NPAuthType.guest, nickname: "", avatar: "")], offline: true))
    }

    /// 只接收轮询接口成功返回的登录对象，并拒绝跨会话的迟到结果。
    public func acceptQRLogin(_ response: NPQRPoll, expectedToken: String?) throws -> NPUser {
        guard response.status == .approved, let user = response.login,
              currentUser?.token == expectedToken else {
            throw NPError(NPErrorCode.notLoggedIn, "QR login session changed")
        }
        return save(user)
    }

    public func loginThird(_ credential: NPCredential) async throws -> NPUser { save(try await api.loginThird(credential)) }

    /// 当前是离线状态时尝试补登录。
    /// - Returns: 补登录成功后的玩家；当前不是离线状态、或仍然连不上时返回 nil
    public func syncOffline() async -> NPUser? {
        guard let user = currentUser, user.offline else { return nil }
        do {
            if !user.token.isEmpty {
                api.client.token = user.token
                return save(try await api.loginToken().reason(NPLoginReason.resync))
            }
            return save(try await api.loginGuest(guestId: guestId).reason(NPLoginReason.resync))
        } catch {
            if let error = error as? NPError,
               error.code == NPErrorCode.serverTokenInvalid || error.code == NPErrorCode.serverAccountDeleted || error.code == NPErrorCode.serverBanned {
                clear()
            }
            return nil
        }
    }

    /// 给当前玩家绑定第三方账号。返回冲突时不改变登录状态，由调用方决定是否 `switchAccount`。
    public func bind(_ credential: NPCredential) async throws -> NPBindResult {
        let user = try requireOnline()
        let result = try await api.bind(credential)
        if !result.isConflict { _ = save(user.with(binds: result.binds)) }
        return result
    }

    /// 解除一种第三方登录方式，返回更新后的玩家。唯一的登录方式不能解除（2112）
    public func unbind(authType: String) async throws -> NPUser {
        let user = try requireOnline()
        return save(user.with(binds: try await api.unbind(authType: authType)))
    }

    public func switchAccount(switchTicket: String) async throws -> NPUser {
        save(try await api.loginSwitch(switchTicket: switchTicket).reason(NPLoginReason.switched))
    }

    /// 退出登录。通知服务器失败也不影响本地退出。
    public func logout() async {
        if !(api.client.token ?? "").isEmpty { try? await api.logout() }
        clear()
    }

    /// 申请注销。立即注销时本地登录状态和游客标识都清掉；进入冷静期时只退出登录，
    /// 游客标识留着，这样玩家在到期前重新登录还能找回这个账号并撤销。
    @discardableResult
    public func deleteAccount() async throws -> NPDeleteResult {
        _ = try requireOnline()
        let result = try await api.deleteAccount()
        clear()
        // 正式注销后这台设备的游客标识也换掉，否则再点游客登录会被认成已注销的账号
        if result.deleted { store.set(NPSessionManager.keyGuestId, nil) }
        return result
    }

    /// 撤销注销申请（冷静期内）
    public func cancelDeleteAccount() async throws -> NPUser {
        let user = try requireOnline()
        return save(user.with(binds: try await api.cancelDeleteAccount(), deleteAt: 0))
    }

    /// 在切换到主线程前捕获被拒绝的玩家。自动登录失败时当前玩家可能仍只在缓存中。
    public func observeSessionRejection(_ handler: @escaping (NPError, NPUser) -> Void) {
        api.client.onRejectedToken = { [weak self] error, token in
            guard let self, let rejected = self.currentUser ?? self.cachedUser(), rejected.token == token else { return }
            handler(error, rejected)
        }
    }

    /// 切号或同账号令牌刷新后，旧响应不能清除新会话。
    public func onTokenInvalid(ifMatching rejected: NPUser) -> Bool {
        clear(ifMatching: rejected)
    }

    /// 服务器告知令牌失效（任意接口返回 2101 等）时调用，清掉本地登录状态。
    public func onTokenInvalid() { clear() }

    private func requireOnline() throws -> NPUser {
        guard let user = currentUser else { throw NPError(NPErrorCode.notLoggedIn, "Not logged in") }
        if user.offline { throw NPError(NPErrorCode.network, "Offline") }
        return user
    }

    private func save(_ loggedIn: NPUser) -> NPUser {
        let user = markSwitch(loggedIn)
        lock.lock(); defer { lock.unlock() }
        var json = user.toJSON()
        let installation = api.client.deviceId
        if !installation.isEmpty { json["loginDeviceId"] = installation }
        if let data = try? JSONSerialization.data(withJSONObject: json) {
            store.set(NPSessionManager.keyUser, String(decoding: data, as: UTF8.self))
        }
        api.client.token = user.token
        _currentUser = user
        return user
    }

    @discardableResult
    /// 这次运行里已经有一个玩家，新登录的是另一个玩家（账号中心里换号等）：来由统一记为 SWITCH，
    /// 游戏只看 `NPLoginReason.switched` 就知道要重新进服，不用自己比较玩家 ID。
    private func markSwitch(_ user: NPUser) -> NPUser {
        let previous = currentUser?.userId ?? ""
        let changed = !previous.isEmpty && !user.userId.isEmpty && previous != user.userId
        return changed && user.loginReason == NPLoginReason.login ? user.reason(NPLoginReason.switched) : user
    }

    private func setCurrent(_ user: NPUser) -> NPUser {
        lock.lock(); _currentUser = user; lock.unlock()
        return user
    }

    @discardableResult
    private func clear(ifMatching rejected: NPUser? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let rejected {
            guard _currentUser?.userId == rejected.userId, _currentUser?.token == rejected.token,
                  api.client.token == rejected.token else { return false }
        }
        clearLocked()
        return true
    }

    private func clearLocked() {
        store.set(NPSessionManager.keyUser, nil)
        api.client.token = nil
        _currentUser = nil
    }
}
