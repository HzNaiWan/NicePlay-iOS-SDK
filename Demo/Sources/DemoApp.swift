import SwiftUI
import CoreImage
import UniformTypeIdentifiers
#if canImport(NicePlayCore)
// Preview：用假数据查看 SDK 自带界面的入口，只给示例应用用；游戏接入时写 import NicePlaySDK 就够了
@_spi(Preview) import NicePlaySDK
#else
import NicePlaySDK
#endif

/// 示例应用：把 SDK 的每个功能做成一个按钮，下方显示调用结果。
/// 服务地址、appId、appKey 换成 NICEPLAY 后台“游戏列表”里的值。
enum DemoConfig {
    static let baseURL = "http://127.0.0.1:8081"
    static let appId = "10001"
    static let appKey = "replace-with-app-key"
    static let googleClientID = ""
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        var options = NicePlayOptions(baseURL: DemoConfig.baseURL, appId: DemoConfig.appId, appKey: DemoConfig.appKey)
        options.googleClientID = DemoConfig.googleClientID
        options.adjustSandbox = true
        options.debug = true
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
    @Published var log = ""
    @Published var user: NPUser?
    @Published var products: [NPProduct] = []
    @Published var allowFirebase = false { didSet { updateConsent() } }
    @Published var allowAdjust = false { didSet { updateConsent() } }
    @Published var allowDiagnostics = false { didSet { updateConsent() } }
    private var resettingConsent = false
    private var level = 0

    private func updateConsent() {
        if !resettingConsent {
            NicePlay.analytics?.setConsent(firebase: allowFirebase, adjust: allowAdjust, diagnostics: allowDiagnostics)
        }
    }

    // SDK 已在边界上清除选择，刷新开关时不能把上一位玩家的另一项授权重新传入。
    private func clearConsentControls() {
        resettingConsent = true
        allowFirebase = false
        allowAdjust = false
        allowDiagnostics = false
        resettingConsent = false
    }

    init() {
        NicePlay.onLogin = { [weak self] user in
            if self?.user?.userId != user.userId { self?.clearConsentControls() }
            self?.user = user
            self?.add("onLogin: \(user.userId.isEmpty ? "(offline guest)" : user.userId) guest=\(user.isGuest) offline=\(user.offline) reason=\(user.loginReason)")
        }
        NicePlay.onLogout = { [weak self] in
            self?.clearConsentControls()
            self?.user = nil
            self?.add("onLogout")
        }
        NicePlay.onBindingsChanged = { [weak self] user in
            self?.user = user
            self?.add("onBindingsChanged: binds=\(user.binds.map { $0.authType })")
        }
        // 初始化之后才有 analytics、ads，这里等界面出现时已经初始化过了
        NicePlay.analytics?.onEvent = { [weak self] name, params in self?.add("event \(name) \(params)") }
        NicePlay.ads?.onAdEvent = { [weak self] event in self?.add("ad \(event.format) \(event.event) \(event.placement)") }
    }

    func add(_ line: String) {
        log = line + "\n" + log
    }

    /// 执行一个 SDK 调用，把结果或错误写到日志里
    func run(_ name: String, _ work: @escaping () async throws -> String) {
        Task {
            do {
                add("\(name): \(try await work())")
            } catch let error as NPError {
                add("\(name) failed: \(error.code) \(error.message)")
            } catch {
                add("\(name) failed: \(error)")
            }
        }
    }

    func startAndLogin() {
        run("start + login") {
            let prior = NicePlay.initConfig.privacy.agreementVersion
            let config = try await NicePlay.start()
            if prior != config.privacy.agreementVersion { self.clearConsentControls() }
            let user = try await NicePlay.login()
            return "game=\(config.gameName) user=\(user.userId) new=\(user.newUser)"
        }
    }

    func loadProducts() {
        run("products") {
            let list = try await NicePlay.pay.queryProducts()
            self.products = list
            return list.map { "\($0.productCode) \($0.localizedPrice.isEmpty ? "(not on App Store)" : $0.localizedPrice)" }.joined(separator: ", ")
        }
    }

    func buy(_ product: NPProduct) {
        run("buy \(product.productCode)") {
            let order = try await NicePlay.pay.purchase(NPPurchaseRequest(productCode: product.productCode, roleId: "demo-role", cpOrderId: UUID().uuidString))
            // Demo 没有库存。实际接入时需按 orderId 幂等持久化权益后再调用 confirmDelivered。
            if order.needClientDeliver { return "order \(order.orderId) paid, awaiting client delivery" }
            return "order \(order.orderId) paid, sandbox=\(order.sandbox)"
        }
    }

    func reportRole() {
        run("reportRole") {
            let role = NPRole(roleId: "demo-role", roleName: "Demo", serverId: "1", serverName: "S1", level: self.level + 1)
            try await NicePlay.reportRole(NPRoleEvent.enter, role: role)
            return "enter \(role.roleId)"
        }
    }

    func passLevel() {
        level += 1
        NicePlay.ads.setPassedLevel(level)
        add("passed level \(level)")
    }
}

struct ContentView: View {
    @StateObject private var model = DemoModel()

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 10) {
                    Text(model.user.map { "Player: \($0.userId.isEmpty ? "offline guest" : $0.userId)" } ?? "Not signed in").font(.headline)
                    Group {
                        Toggle("Allow Firebase statistics", isOn: $model.allowFirebase).disabled(model.user?.offline != false)
                        Toggle("Allow Adjust attribution", isOn: $model.allowAdjust).disabled(model.user?.offline != false)
                        Toggle("Allow crash diagnostics", isOn: $model.allowDiagnostics).disabled(model.user?.offline != false)
                        Button("Request tracking for attribution") {
                            Task { model.add("Tracking authorized: \(await NicePlay.privacy.requestTrackingAuthorization())") }
                        }.disabled(!model.allowAdjust || model.user?.offline != false)
                        Button("Start + Login") { model.startAndLogin() }
                        Button("Choose login method") { model.run("showLogin") { "user=\(try await NicePlay.showLogin().userId)" } }
                        Button("Account center") { NicePlay.showAccountCenter() }
                        Button("Report role (enter game)") { model.reportRole() }
                        Button("Notices") { model.run("notices") { try await NicePlay.notices().map { $0.title }.joined(separator: ", ") } }
                    }
                    Divider()
                    Group {
                        Button("Load products") { model.loadProducts() }
                        ForEach(model.products, id: \.productCode) { product in
                            Button("Buy \(product.name) \(product.localizedPrice)") { model.buy(product) }.disabled(product.localizedPrice.isEmpty || product.owned)
                        }
                        Button("Review unfinished purchases") { model.run("recover") { "reviewed \(try await NicePlay.pay.recoverPurchases().count) order(s)" } }
                        Button("Restore purchases") { model.run("restore") { "restored \(try await NicePlay.pay.restorePurchases().count) order(s)" } }
                    }
                    Divider()
                    Group {
                        Button("Pass a level") { model.passLevel() }
                        Button("Rewarded ad") {
                            model.run("rewarded") {
                                let result = try await NicePlay.ads.showRewarded(placement: "demo")
                                return "rewarded=\(result.rewarded) rewardId=\(result.rewardId)"
                            }
                        }
                        Button("Interstitial ad") { model.run("interstitial") { "shown=\(await NicePlay.ads.showInterstitial(placement: "demo"))" } }
                        Button("Retry UMP consent") { Task { await NicePlay.privacy.requestConsent() } }
                        Button("Privacy settings") { Task { await NicePlay.privacy.showPrivacyOptions() } }
                        Button("Rate this game") { model.add("requestReview: \(NicePlay.requestReview())") }
                        Button("Open app settings") { NicePlay.openAppSettings() }
                    }
                    FeatureControls(model: model)
                    #if canImport(NicePlayCore)
                    // 用假数据直接看 SDK 自带的各个界面，对照设计稿检查样式
                    Group {
                        ForEach(NicePlayPreview.screens, id: \.self) { screen in
                            Button("界面预览：" + NicePlayPreview.title(screen)) { NicePlayPreview.show(screen) }
                        }
                    }
                    #endif
                }
                .buttonStyle(.bordered)
                .padding()
            }
            Divider()
            ScrollView { Text(model.log).font(.system(.footnote, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding(8) }
                .frame(height: 220)
        }
        #if canImport(NicePlayCore)
        .onAppear {
            // 也可以用启动参数直接打开某个界面：xcrun simctl launch booted com.niceplay.demo.ios -preview pass_linked
            if let screen = UserDefaults.standard.string(forKey: "preview") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { NicePlayPreview.show(screen) }
            }
        }
        #endif
    }
}

/// 仅显示当前二维码，不把它、轮询凭证或相册原文写入日志。
private struct FeatureControls: View {
    @ObservedObject var model: DemoModel
    @State private var qr: UIImage?
    @State private var expires: Date?
    @State private var scan = ""
    @State private var importing = false

    var body: some View {
        Group {
            Divider()
            Button("Show account shortcut") { model.add("floating = \(NicePlay.features.setFloating(visible: true))") }
            Button("Hide account shortcut") { _ = NicePlay.features.setFloating(visible: false) }
            Button("Activity page") { model.add("opened = \(NicePlay.features.openWeb(.activity))") }
            Button("Support") { model.add("support = \(NicePlay.privacy.openSupport())") }
            Button("Share link") {
                model.run("share") { try await NicePlay.features.share(type: .link, value: "https://example.org/game").rawValue }
            }
            Button("Share a photo or video file") { importing = true }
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
        Group {
            Button("Create sign-in QR") {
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
            Button("Poll sign-in status") {
                model.run("poll QR") {
                    let status = try await NicePlay.qr.poll()
                    if status != .pending { qr = nil }
                    return status.rawValue
                }
            }
            Button("Review QR from Photos") {
                model.run("photo QR") { try await NicePlay.qr.pick() ? "Approved" : "Denied" }
            }
            SecureField("QR text from host scanner", text: $scan).textFieldStyle(.roundedBorder)
            Button("Review scanned QR") {
                let input = scan
                scan = ""
                model.run("scan QR") { try await NicePlay.qr.confirm(qrText: input) ? "Approved" : "Denied" }
            }
            Divider()
        }
        Group {
            Button("Show banner at top") { model.run("banner") { "shown=\(await NicePlay.ads.showBanner(top: true))" } }
            Button("Show banner at bottom") { model.run("banner") { "shown=\(await NicePlay.ads.showBanner())" } }
            Button("Hide banner") { _ = NicePlay.ads.hideBanner() }
            Button("Preload app open") { model.run("app open") { "loaded=\(await NicePlay.ads.loadAppOpen())" } }
            Button("Show app open") { model.run("app open") { "shown=\(await NicePlay.ads.showAppOpen(placement: "demo"))" } }
        }
    }
}
