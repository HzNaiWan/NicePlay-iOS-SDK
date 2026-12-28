import SwiftUI
import AppTrackingTransparency
import CoreImage
import UniformTypeIdentifiers
import NicePlaySDK

/// 示例应用：把 SDK 的每个功能做成一个按钮，下方显示调用结果。
/// 服务地址、appId、appKey 换成 NICEPLAY 后台“游戏列表”里的值。
enum DemoConfig {
    static let baseURL = "https://api.niceplay.net"
    static let appId = "10001"
    static let appKey = "bb6c943fcd3e47cfb1522ae995ca8d5b"
    static let googleClientID = "982113317897-o8cegvujorbq50oe7s2gkgp7hg8jj70c.apps.googleusercontent.com"
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        var options = NicePlayOptions(baseURL: DemoConfig.baseURL, appId: DemoConfig.appId, appKey: DemoConfig.appKey)
        options.googleClientID = DemoConfig.googleClientID
        options.adjustSandbox = true
        options.debug = true
        options.autoGuestLogin = false
//        options.region = "US"
//        options.language = "en"
        guard NicePlay.initialize(options, application: application, launchOptions: launchOptions) else { return false }
        return true
    }
}

@main
struct DemoApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                // 第三方登录完成后跳回应用时，把地址交给 SDK
                .onOpenURL { url in NicePlay.application(open: url) }
        }
    }
}

@MainActor
final class DemoModel: ObservableObject {
    // SDK 状态和回调由整个进程共享，重建首页或打开第二个窗口不重复启动。
    static let shared = DemoModel()
    enum Startup { case idle, starting, ready, failed }
    @Published private(set) var startup = Startup.idle
    struct Entry: Identifiable {
        let id = UUID()
        let time: String
        let text: String
        let failed: Bool
        var color: Color { failed ? .orange : (text.hasPrefix("event ") || text.hasPrefix("ad ") ? .white : .mint) }
    }
    @Published var entries: [Entry] = []
    @Published var orders: [NPOrder] = []
    @Published var notices: [NPNotice] = []
    @Published var language = ""
    @Published var floating = false
    private let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    var chinese: Bool { (language.isEmpty ? Locale.preferredLanguages.first ?? "en" : language).hasPrefix("zh") }
    func t(_ cn: String, _ en: String) -> String { chinese ? cn : en }
    var accountStatus: String {
        guard let user else { return t("未登录", "Not signed in") }
        if user.offline { return t("离线", "Offline") }
        return user.isGuest ? t("游客", "Guest") : user.authType
    }
    var state: String {
        switch startup {
        case .idle: return t("等待初始化", "Waiting for initialization")
        case .starting: return t("正在初始化", "Initializing")
        case .ready: return t("初始化成功", "Initialized")
        case .failed: return t("初始化失败", "Initialization failed")
        }
    }
    func record(_ results: [NPOrder]) {
        for order in results {
            orders.removeAll { $0.orderId == order.orderId }
            orders.insert(order, at: 0)
        }
    }
    @Published var user: NPUser?
    @Published var products: [NPProduct] = []
    private var level = 0
    private var roleLevel = 1

    init() {
        NicePlay.onLogin = { [weak self] user in
            self?.user = user
            self?.products = []
            self?.add("onLogin guest=\(user.isGuest) offline=\(user.offline) reason=\(user.loginReason)")
        }
        NicePlay.onLogout = { [weak self] in
            self?.user = nil
            self?.floating = false
            self?.products = []
            self?.add("onLogout")
        }
        NicePlay.onBindingsChanged = { [weak self] user in
            self?.user = user
            self?.add("onBindingsChanged: binds=\(user.binds.map { $0.authType })")
        }
        // 初始化之后才有 analytics、ads，这里等界面出现时已经初始化过了
        NicePlay.analytics?.onEvent = { [weak self] name, _ in self?.add("event \(name)") }
        NicePlay.ads?.onAdEvent = { [weak self] event in self?.add("ad \(event.format) \(event.event) \(event.placement)") }
    }

    func add(_ line: String) {
        entries.append(Entry(time: clock.string(from: Date()), text: line, failed: line.contains("failed")))
        if entries.count > 300 { entries.removeFirst() }
    }

    /// 执行一个 SDK 调用，把结果或错误写到日志里
    func run(_ name: String, _ work: @escaping () async throws -> String) {
        Task {
            do {
                add("\(name): \(try await work())")
            } catch let error as NPError {
                add("\(name) failed code=\(error.code)")
                showSupport()
            } catch {
                add("\(name) failed")
            }
        }
    }

    func showSupport() {
        guard let item = NicePlay.latestSupport else { return }
        add("\(item.stage) \(item.code) • \(item.traceId) • prices \(item.priced)/\(item.requested)")
    }

    func markInitializing() {
        if startup == .idle { startup = .starting }
        Task { @MainActor in
            while startup == .starting {
                if NicePlay.isReady {
                    startup = .ready
                    add("initialize: ready")
                    return
                }
                if let code = NicePlay.initializationErrorCode {
                    startup = .failed
                    add("initialize failed: \(code)")
                    showSupport()
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    func login() {
        if startup == .idle { startup = .starting }
        run("login") {
            let user = try await NicePlay.login()
            self.startup = .ready
            return "new=\(user.newUser)"
        }
    }

    func loadProducts() {
        run("products") {
            let list = try await NicePlay.pay.queryProducts()
            self.products = list
            self.showSupport()
            return list.map { "\($0.productCode) \($0.localizedPrice.isEmpty ? "(not on App Store)" : $0.localizedPrice)" }.joined(separator: ", ")
        }
    }

    func buy(_ product: NPProduct) {
        run("buy \(product.productCode)") {
            let order = try await NicePlay.pay.purchase(NPPurchaseRequest(productCode: product.productCode, roleId: "demo-role", cpOrderId: UUID().uuidString))
            self.record([order])
            // Demo 没有库存。实际接入时需按 orderId 幂等持久化权益后再调用 confirmDelivered。
            if order.needClientDeliver { return "Order paid, awaiting client delivery" }
            return "Order paid, sandbox=\(order.sandbox)"
        }
    }

    func reportRole(_ event: String) {
        run("reportRole") {
            if event == NPRoleEvent.levelUp { self.roleLevel += 1 }
            let role = NPRole(roleId: "demo-role", roleName: "Demo", serverId: "1", serverName: "S1", level: self.roleLevel)
            try await NicePlay.reportRole(event, role: role)
            return "\(event) level=\(self.roleLevel) \(role.roleId)"
        }
    }

    func passLevel() {
        level += 1
        NicePlay.ads.setPassedLevel(level)
        add("passed level \(level)")
    }
}


private enum Tool: Int, CaseIterable, Identifiable {
    case account, privacy, payment, ads, role, qr, other, language, debug
    var id: Int { rawValue }
    var info: (String, String) {
        switch self {
        case .account: return ("账号与登录", "Account & Login")
        case .privacy: return ("隐私与授权", "Privacy & Consent")
        case .payment: return ("商品与支付", "Products & Payment")
        case .ads: return ("广告", "Advertising")
        case .role: return ("角色与统计", "Role & Analytics")
        case .qr: return ("扫码登录", "QR Login")
        case .other: return ("其他功能", "Other Features")
        case .language: return ("语言", "Language")
        case .debug: return ("调试工具", "Debug Tools")
        }
    }
}

struct ContentView: View {
    @StateObject private var model = DemoModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            NavigationView {
                ScrollView {
                    VStack(spacing: 16) {
                        summary
                        VStack(spacing: 0) {
                            ForEach(Tool.allCases) { item in
                                let info = item.info
                                NavigationLink(destination: ToolPage(model: model, tool: item)) {
                                    HStack(spacing: 12) {
                                        Text(model.t(info.0, info.1)).foregroundColor(.primary)
                                        Spacer()
                                        if item == .account {
                                            Text(model.accountStatus).font(.footnote).foregroundColor(.secondary)
                                        }
                                        if item == .language { Text(model.language.isEmpty ? model.t("系统", "System") : model.language).font(.footnote).foregroundColor(.secondary) }
                                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundColor(.secondary)
                                    }.padding(.horizontal, 14).frame(minHeight: 50).contentShape(Rectangle())
                                }
                                if item != .debug { Divider().padding(.leading, 14) }
                            }
                        }.background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    }.padding(16).frame(maxWidth: 620)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationBarHidden(true)
            }.navigationViewStyle(.stack)
            LogPanel(model: model)
        }
        .task(id: scenePhase) {
            if scenePhase == .active { model.markInitializing() }
        }
    }

    private var summary: some View {
        let tint: Color = model.startup == .ready ? .green : (model.startup == .failed ? .red : .orange)
        return HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text("NicePlay Demo").font(.system(.title, design: .rounded).bold())
                Text("SDK \(npSDKVersion)  ·  App ID \(DemoConfig.appId)")
                    .font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
            }
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(model.state).font(.caption.weight(.medium))
            }.padding(.horizontal, 10).padding(.vertical, 6).background(tint.opacity(0.12), in: Capsule())
        }.padding(.horizontal, 4).padding(.vertical, 6)
    }
}

private struct LogPanel: View {
    @ObservedObject var model: DemoModel
    @State private var expanded = false
    @State private var copied = false
    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 18) {
                Button { expanded.toggle() } label: {
                    Label(model.t("运行日志", "Logs"), systemImage: expanded ? "chevron.down" : "chevron.up")
                }.foregroundColor(.white)
                Spacer()
                Button(copied ? model.t("已复制", "Copied") : model.t("复制", "Copy")) {
                    UIPasteboard.general.string = model.entries.map { "\($0.time)  \(NPRedactor.redact($0.text))" }.joined(separator: "\n")
                    copied = true
                }
                Button(model.t("清空", "Clear")) { model.entries.removeAll() }
            }.font(.subheadline.bold()).foregroundColor(.cyan).frame(minHeight: 32)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(model.entries) { row in
                            HStack(alignment: .top, spacing: 9) {
                                Text(row.time).foregroundColor(.white.opacity(0.65))
                                Text(row.text).foregroundColor(row.color)
                            }.id(row.id)
                        }
                    }.font(.system(size: 12, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading)
                }.onChange(of: model.entries.last?.id) { id in
                    copied = false
                    if let id { reader.scrollTo(id, anchor: .bottom) }
                }
            }.frame(height: expanded ? 210 : 78)
        }.padding(.horizontal, 16).padding(.vertical, 8).background(Color(red: 0.08, green: 0.11, blue: 0.18))
    }
}

private struct ToolPage: View {
    @ObservedObject var model: DemoModel
    let tool: Tool
    @State private var qr: UIImage?
    @State private var expires: Date?
    @State private var scan = ""
    @State private var importing = false
    @State private var gift = ""
    @State private var event = "demo_event"
    @State private var confirmError = false
    private func t(_ cn: String, _ en: String) -> String { model.t(cn, en) }
    private func row(_ name: String, _ value: String) -> some View {
        HStack { Text(name); Spacer(); Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing) }
    }
    private func flag(_ name: String, _ value: Bool) -> some View {
        row(name, value ? t("开启", "On") : t("关闭", "Off"))
    }
    var body: some View {
        Form {
            switch tool {
            case .account: account
            case .privacy: privacy
            case .payment: payment
            case .ads: ads
            case .role: role
            case .qr: qrControls
            case .other: other
            case .language: languages
            case .debug: debug
            }
        }.disabled((tool == .payment || tool == .role) && model.user == nil)
         .navigationBarHidden(false).navigationTitle(t(tool.info.0, tool.info.1)).navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var account: some View {
        Section {
            row(t("登录状态", "Sign-in status"), model.accountStatus)
            if let user = model.user, !user.userId.isEmpty {
                row("UID", user.userId)
            }
        }
        Section {
            Button { model.login() } label: {
                Text(t("登录", "Login"))
            }.disabled(model.user != nil)
            Button {
                model.run("showLogin") { _ = try await NicePlay.showLogin(); return "Signed in" }
            } label: {
                Text(t("选择登录方式", "Choose login method"))
            }.disabled(model.user != nil)
            Button { NicePlay.showAccountCenter() } label: {
                Text(t("用户中心", "Account center"))
            }
            Button {
                Task {
                    await NicePlay.logout()
                    model.user = nil
                    model.add("logout")
                }
            } label: {
                Text(t("登出", "Logout"))
            }.disabled(model.user == nil)
            Button {
                model.run("switchAccount") {
                    let user = try await NicePlay.switchAccount()
                    model.user = user
                    return "new=\(user.newUser)"
                }
            } label: {
                Text(t("切换账号", "Switch account"))
            }.disabled(model.user == nil)
        }
    }

    @ViewBuilder private var privacy: some View {
        Section {
            Button(t("请求 ATT 授权", "Request ATT")) {
                Task { model.add("Tracking authorized: \(await NicePlay.privacy.requestTrackingAuthorization())") }
            }
            Button(t("请求 UMP 授权", "Request UMP Consent")) { Task { await NicePlay.privacy.requestConsent() } }
            Button(t("UMP 隐私选项", "UMP Privacy Options")) { Task { await NicePlay.privacy.showPrivacyOptions() } }
            Button(t("打开系统设置", "Open App Settings")) { NicePlay.openAppSettings() }
        }
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let privacy = NicePlay.privacy {
                let status = privacy.policyStatus
                let pref = privacy.preferences
                VStack(alignment: .leading, spacing: 14) {
                    Text(t("授权与策略", "Consent & policy")).font(.headline)
                    flag(t("UMP 入口", "UMP enabled"), NicePlay.initConfig.privacy.consentEnabled)
                    flag(t("ATT 入口", "ATT enabled"), NicePlay.initConfig.privacy.attEnabled)
                    row(t("系统跟踪授权", "ATT status"), att)
                    row(t("策略地区", "Policy region"), status.region)
                    row(t("策略版本", "Policy version"), String(status.version))
                    row(t("运营统计", "Ops status"), status.opsStatus)
                    flag(t("有待处理项", "Pending"), status.pending)
                    Divider()
                    Text(t("隐私偏好", "Preferences")).font(.headline)
                    flag("Firebase", pref.firebase)
                    flag("Adjust", pref.adjust)
                    flag(t("诊断", "Diagnostics"), pref.diagnostics)
                    flag(t("运营统计", "Ops"), pref.ops)
                }.padding(.vertical, 8)
            }
        }
    }
    private var att: String {
        switch ATTrackingManager.trackingAuthorizationStatus {
        case .authorized: return t("已允许", "Authorized")
        case .denied: return t("已拒绝", "Denied")
        case .restricted: return t("受限制", "Restricted")
        default: return t("未决定", "Not determined")
        }
    }

    @ViewBuilder private var payment: some View {
        Section {
            Button(t("加载商品", "Load products")) { model.loadProducts() }
            ForEach(model.products, id: \.productCode) { product in
                if product.productCode != NicePlay.initConfig.ads.removeAdsProductCode || NicePlay.ads?.canOfferRemoveAds == true {
                    Button(t("购买 ", "Buy ") + product.name + " " + product.localizedPrice) { model.buy(product) }
                        .disabled(product.localizedPrice.isEmpty || product.owned)
                }
            }
            Button(t("检查未完成订单", "Recover purchases")) {
                model.run("recover") {
                    let results = try await NicePlay.pay.recoverPurchases()
                    model.record(results)
                    return "\(results.count) order(s)"
                }
            }
            Button(t("恢复购买", "Restore purchases")) {
                model.run("restore") {
                    let results = try await NicePlay.pay.restorePurchases()
                    model.record(results)
                    return "\(results.count) order(s)"
                }
            }
        }
        Section(t("本次运行的订单", "Orders this run")) {
            if model.orders.isEmpty { Text(t("暂无订单", "No orders")).foregroundColor(.secondary) }
            ForEach(model.orders, id: \.orderId) { order in
                VStack(alignment: .leading) {
                    row(order.productCode, [1:t("待支付","Pending"), 2:t("已支付","Paid"), 3:t("已关闭","Closed"), 4:t("已退款","Refunded")][order.status] ?? "—")
                    Text(order.orderId).font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var role: some View {
        Section {
            Button(t("创建角色", "Create role")) { model.reportRole(NPRoleEvent.create) }
            Button(t("进入游戏", "Enter game")) { model.reportRole(NPRoleEvent.enter) }
            Button(t("角色升级", "Level up")) { model.reportRole(NPRoleEvent.levelUp) }
        }
        Section(t("自定义事件", "Custom event")) {
            TextField(t("事件标识", "Event token"), text: $event).autocorrectionDisabled().textInputAutocapitalization(.never)
            Button(t("记录事件", "Track event")) {
                NicePlay.analytics.trackEvent(event)
                model.add("trackEvent requested")
            }.disabled(event.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        Button(t("上报测试错误", "Report test error")) { confirmError = true }
            .confirmationDialog(t("向当前环境上报测试错误？", "Report a test error to this environment?"), isPresented: $confirmError, titleVisibility: .visible) {
                Button(t("确认上报", "Report")) {
                    NicePlay.reportError(code: "DEMO_TEST", message: "Demo test error")
                    model.add("reportError requested")
                }
            }
    }

    private var languages: some View {
        let choices = [("", t("跟随系统", "System")), ("zh-CN","简体中文"), ("zh-TW","繁體中文"), ("en","English"), ("ja","日本語"), ("ko","한국어"), ("th","ไทย"), ("vi","Tiếng Việt"), ("id","Bahasa Indonesia"), ("ar","العربية")]
        return Section {
            ForEach(choices, id: \.0) { choice in
                Button {
                    model.language = choice.0
                    NicePlay.setLanguage(choice.0)
                    model.add("language: \(choice.1)")
                } label: {
                    HStack {
                        Text(choice.1).foregroundColor(.primary)
                        Spacer()
                        if model.language == choice.0 { Image(systemName: "checkmark") }
                    }
                }
            }
        } footer: { Text(t("SDK 使用所选语言。Demo 菜单支持中文和英文，重启后跟随系统。", "The SDK uses the selected language. Demo menus use Chinese or English. Relaunch to reset.")) }
    }

    @ViewBuilder private var debug: some View {
        Section("SDK") {
            row(t("版本", "Version"), npSDKVersion)
            row("App ID", DemoConfig.appId)
            row(t("服务地址", "Server"), DemoConfig.baseURL)
            row(t("状态", "Status"), model.state)
            row(t("系统", "System"), "iOS " + UIDevice.current.systemVersion)
        }
        if model.startup == .ready {
            let config = NicePlay.initConfig
            Section(t("初始化配置", "Startup configuration")) {
                row(t("游戏", "Game"), config.gameName)
                row(t("登录渠道", "Channels"), config.loginChannels.map(\.channel).joined(separator: ", "))
                flag(t("广告", "Ads"), config.ads.enabled)
                flag(t("悬浮球", "Account shortcut"), config.privacy.floatingEnabled)
                flag(t("扫码登录", "QR login"), config.privacy.qrLoginEnabled)
                flag(t("分享", "Sharing"), config.privacy.shareEnabled)
            }
        }
        Button(t("复制客服编号", "Copy support ID")) { model.add("copySupportId = \(NicePlay.copySupportId())") }
    }

    @ViewBuilder private var other: some View {
        Section {
            Button(t("获取公告", "Load notices")) {
                model.run("notices") {
                    model.notices = try await NicePlay.notices()
                    return "\(model.notices.count)"
                }
            }
            ForEach(model.notices, id: \.id) { notice in
                DisclosureGroup(notice.title) { Text(notice.content) }
            }
        }
        Section {
            TextField(t("输入礼包码", "Gift code"), text: $gift).autocorrectionDisabled().textInputAutocapitalization(.never)
            Button(t("兑换礼包", "Redeem gift")) {
                let code = gift.trimmingCharacters(in: .whitespacesAndNewlines)
                model.run("redeem") { _ = try await NicePlay.redeemGift(code: code); gift = ""; return "OK" }
            }.disabled(gift.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        Section {
            Toggle(t("账号悬浮球", "Account shortcut"), isOn: Binding(get: { model.floating }, set: { value in
                let success = NicePlay.features.setFloating(visible: value)
                if success { model.floating = value }
                model.add(success ? "floating = \(value)" : "floating failed")
            }))
            Button(t("游戏评分", "Rate this game")) { model.add("requestReview: \(NicePlay.requestReview())") }
            Button(t("活动页面", "Activity page")) { model.add("opened = \(NicePlay.features.openWeb(.activity))") }
            Button(t("客服", "Support")) { model.add("support = \(NicePlay.privacy.openSupport())") }
            Button(t("分享链接", "Share link")) {
                model.run("share") { try await NicePlay.features.share(type: .link, value: "https://example.org/game").rawValue }
            }
            Button(t("分享照片或视频", "Share a photo or video file")) { importing = true }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.image, .movie]) { selection in
                    guard let file = try? selection.get() else { model.add("Selection cancelled"); return }
                    model.run("share") {
                        guard file.startAccessingSecurityScopedResource() else { throw NPError(NPErrorCode.badRequest, "File unavailable") }
                        defer { file.stopAccessingSecurityScopedResource() }
                        let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                        let directory = cache.appendingPathComponent("niceplay-share", isDirectory: true)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        let temporary = directory.appendingPathComponent(UUID().uuidString)
                            .appendingPathExtension(file.pathExtension)
                        try FileManager.default.copyItem(at: file, to: temporary)
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        let type: NPShareType = UTType(filenameExtension: file.pathExtension)?.conforms(to: .movie) == true ? .video : .image
                        return try await NicePlay.features.share(type: type, value: temporary.path).rawValue
                    }
                }
        }
    }

    @ViewBuilder private var qrControls: some View {
        Section {
            Button(t("生成登录二维码", "Create sign-in QR")) {
                model.run("create QR") {
                    qr = nil
                    let ticket = try await NicePlay.qr.create()
                    let filter = CIFilter(name: "CIQRCodeGenerator")
                    filter?.setValue(Data(ticket.qrText.utf8), forKey: "inputMessage")
                    guard let output = filter?.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
                          let image = CIContext().createCGImage(output, from: output.extent) else {
                        throw NPError(NPErrorCode.badResponse, "QR unavailable")
                    }
                    qr = UIImage(cgImage: image)
                    expires = Date().addingTimeInterval(TimeInterval(ticket.expiresIn))
                    return "Expires in \(ticket.expiresIn)s"
                }
            }
            if let qr, let expires {
                Image(uiImage: qr).interpolation(.none).resizable().frame(width: 200, height: 200)
                    .padding(16).background(Color.white).privacySensitive()
                    .task(id: expires) {
                        do { try await Task.sleep(nanoseconds: UInt64(max(0, expires.timeIntervalSinceNow) * 1_000_000_000)) }
                        catch { return }
                        self.qr = nil
                    }
            }
            Button(t("查询登录状态", "Poll sign-in status")) {
                model.run("poll QR") {
                    let status = try await NicePlay.qr.poll()
                    if status != .pending { qr = nil }
                    return status.rawValue
                }
            }
            Button(t("从相册识别二维码", "Review QR from Photos")) {
                model.run("photo QR") { try await NicePlay.qr.pick() ? "Approved" : "Denied" }
            }
            SecureField(t("粘贴扫码结果", "QR text from host scanner"), text: $scan).textFieldStyle(.roundedBorder)
            Button(t("确认扫码登录", "Review scanned QR")) {
                let input = scan
                scan = ""
                model.run("scan QR") { try await NicePlay.qr.confirm(qrText: input) ? "Approved" : "Denied" }
            }
        }
    }

    @ViewBuilder private var ads: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(spacing: 12) {
                row(t("激励广告", "Rewarded"), NicePlay.ads.isRewardedReady ? t("已就绪","Ready") : t("未就绪","Not ready"))
                row(t("插屏广告", "Interstitial"), NicePlay.ads.isInterstitialReady ? t("已就绪","Ready") : t("未就绪","Not ready"))
            }
        }
        Section {
            Button(t("模拟过关", "Pass a level")) { model.passLevel() }
            Button(t("展示激励广告", "Rewarded ad")) {
                model.run("rewarded") {
                    let result = try await NicePlay.ads.showRewarded(placement: "demo")
                    return "rewarded=\(result.rewarded) rewardId=\(result.rewardId)"
                }
            }
            Button(t("展示插屏广告", "Interstitial ad")) { model.run("interstitial") { "shown=\(await NicePlay.ads.showInterstitial(placement: "demo"))" } }
        }
        Section {
            Button(t("顶部展示横幅", "Show banner at top")) { model.run("banner") { "shown=\(await NicePlay.ads.showBanner(top: true))" } }
            Button(t("底部展示横幅", "Show banner at bottom")) { model.run("banner") { "shown=\(await NicePlay.ads.showBanner())" } }
            Button(t("隐藏横幅", "Hide banner")) { _ = NicePlay.ads.hideBanner() }
            Button(t("预加载开屏广告", "Preload app open")) { model.run("app open") { "loaded=\(await NicePlay.ads.loadAppOpen())" } }
            Button(t("展示开屏广告", "Show app open")) { model.run("app open") { "shown=\(await NicePlay.ads.showAppOpen(placement: "demo"))" } }
        }
    }
}
