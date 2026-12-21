import UIKit
import WebKit
import ImageIO
import AVFoundation

@MainActor
public final class NPFeatures {
    private var floating: NPFloatingButton?
    private weak var browser: NPWebController?
    private var sharing = false
    private var config: NPPrivacyConfig { NicePlay.initConfig.privacy }

    func reset() {
        setFloating(visible: false)
        browser?.close()
    }

    /// 挂在游戏根视图内。仅按钮区域接受触摸，宿主的全屏页面自然覆盖按钮。
    @discardableResult
    public func setFloating(visible: Bool) -> Bool {
        guard visible else {
            floating?.removeFromSuperview()
            floating = nil
            return true
        }
        guard NicePlay.featuresReady, config.floatingEnabled, NicePlay.currentUser != nil,
              let root = NPDialogs.topViewController(), root.presentingViewController == nil,
              root.viewIfLoaded?.window != nil else { return false }
        if floating?.superview !== root.view {
            floating?.removeFromSuperview()
            let button = NPFloatingButton(type: .system)
            button.install(in: root)
            floating = button
        }
        return true
    }

    @discardableResult
    public func openWeb(_ page: NPWebPage, from presenter: UIViewController? = nil) -> Bool {
        guard NicePlay.featuresReady, browser == nil,
              let url = NPFeatureRules.webURL(page, config: config),
              let host = NPDialogs.top(from: presenter), host.viewIfLoaded?.window != nil,
              !host.isBeingDismissed, !host.isBeingPresented else { return false }
        let screen = NPWebController(url: url)
        browser = screen
        host.present(screen, animated: true)
        return true
    }

    /// 文件必须位于宿主 Documents 或 Caches 中的 niceplay-share 子目录。分享面板返回完成不代表收件人已收到。
    public func share(type: NPShareType, value: String, text: String = "",
                      from presenter: UIViewController? = nil) async throws -> NPShareStatus {
        guard NicePlay.featuresReady, config.shareEnabled, !sharing else {
            throw NPError(NPErrorCode.busy, "Sharing unavailable")
        }
        sharing = true
        defer { sharing = false }
        let invalid = NPError(NPErrorCode.badRequest, "Unsupported sharing item")
        let item: URL
        if type == .link {
            guard let url = NPFeatureRules.shareURL(value) else { throw invalid }
            item = url
        } else {
            let files = FileManager.default
            let roots = files.urls(for: .documentDirectory, in: .userDomainMask) +
                files.urls(for: .cachesDirectory, in: .userDomainMask)
            guard let url = NPFeatureRules.localMediaURL(value, type: type, roots: roots) else { throw invalid }
            if type == .image {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { throw invalid }
            } else {
                guard let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video), !tracks.isEmpty else { throw invalid }
            }
            item = url
        }
        guard NicePlay.featuresReady, config.shareEnabled,
              let host = NPDialogs.top(from: presenter), host.viewIfLoaded?.window != nil,
              !host.isBeingPresented, !host.isBeingDismissed else { throw NPError(NPErrorCode.busy, "Sharing unavailable") }
        var items: [Any] = [item]
        if !text.isEmpty { items.append(text) }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = host.view
        controller.popoverPresentationController?.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
        return try await withCheckedThrowingContinuation { continuation in
            controller.completionWithItemsHandler = { activity, completed, _, error in
                if let error, (error as NSError).code != NSUserCancelledError {
                    continuation.resume(throwing: NPError(NPErrorCode.provider, "System sharing failed"))
                } else if !completed || error != nil {
                    continuation.resume(returning: .cancelled)
                } else {
                    continuation.resume(returning: activity == .airDrop ? .shared : .handedOff)
                }
            }
            host.present(controller, animated: true)
        }
    }
}

@MainActor
private final class NPFloatingButton: UIButton {
    private weak var host: UIViewController?
    private var x: NSLayoutConstraint?
    private var y: NSLayoutConstraint?

    func install(in host: UIViewController) {
        self.host = host
        accessibilityLabel = NPStrings.get("account_title")
        setImage(UIImage(systemName: "person.crop.circle.fill"), for: .normal)
        tintColor = .white
        backgroundColor = UIColor.systemBlue.withAlphaComponent(0.9)
        layer.cornerRadius = 24
        translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(self)
        let area = host.view.safeAreaLayoutGuide
        let horizontal = trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -8)
        let vertical = centerYAnchor.constraint(equalTo: area.centerYAnchor)
        horizontal.priority = .defaultHigh
        vertical.priority = .defaultHigh
        x = horizontal
        y = vertical
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 48), heightAnchor.constraint(equalToConstant: 48),
            horizontal, vertical, leadingAnchor.constraint(greaterThanOrEqualTo: area.leadingAnchor),
            trailingAnchor.constraint(lessThanOrEqualTo: area.trailingAnchor),
            topAnchor.constraint(greaterThanOrEqualTo: area.topAnchor), bottomAnchor.constraint(lessThanOrEqualTo: area.bottomAnchor)
        ])
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))
    }

    @objc private func tapped() {
        guard let host, host.presentedViewController == nil, NicePlay.featuresReady,
              NicePlay.initConfig.privacy.floatingEnabled else { return }
        NicePlay.showAccountCenter(from: host)
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard let parent = superview else { return }
        let frame = parent.safeAreaLayoutGuide.layoutFrame
        let position = gesture.location(in: parent)
        x?.constant = min(0, max(48 - frame.width, position.x + 24 - frame.maxX))
        y?.constant = min(frame.height / 2 - 24, max(24 - frame.height / 2, position.y - frame.midY))
    }
}

/// 独立、无持久化的内置页面。不复用协议页，不传入身份、授权值或游戏对象。
@MainActor
private final class NPWebController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler {
    private let origin: URL
    private var web: WKWebView!
    private var timer: Task<Void, Never>?
    private var committed = false
    private var closed = false

    init(url: URL) {
        origin = url
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let controls = config.userContentController
        controls.add(self, name: "NicePlay")
        controls.addUserScript(WKUserScript(source: "window.NicePlay = window.webkit.messageHandlers.NicePlay;",
                                            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.translatesAutoresizingMaskIntoConstraints = false
        let button = UIButton(type: .close)
        button.accessibilityLabel = NPStrings.get("web_close")
        button.addTarget(self, action: #selector(close), for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        view.addSubview(button)
        let area = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: area.topAnchor), button.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 44), button.heightAnchor.constraint(equalToConstant: 44),
            web.topAnchor.constraint(equalTo: button.bottomAnchor), web.bottomAnchor.constraint(equalTo: area.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: area.leadingAnchor), web.trailingAnchor.constraint(equalTo: area.trailingAnchor)
        ])
        var request = URLRequest(url: origin, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(NPDevice.language, forHTTPHeaderField: "Accept-Language")
        web.load(request)
    }

    private func stop() {
        timer?.cancel()
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "NicePlay")
        web?.navigationDelegate = nil
        web?.stopLoading()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { stop() }
    }

    @objc func close() {
        guard !closed else { return }
        closed = true
        stop()
        dismiss(animated: true)
    }

    private func trusted(_ url: URL?) -> Bool {
        !closed && url.map { NPFeatureRules.allowsNavigation($0, origin: origin) } == true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = action.targetFrame?.isMainFrame == true && !action.shouldPerformDownload && trusted(action.request.url)
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.isForMainFrame && response.canShowMIMEType && trusted(response.response.url) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        committed = false
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            self?.close()
        }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if !trusted(webView.url) { close() }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { committed = trusted(webView.url) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { timer?.cancel() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { close() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !closed && (error as NSError).code != NSURLErrorCancelled {
            close()
            NPToast.show(NPStrings.get("web_error"))
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let sender = message.frameInfo.securityOrigin
        guard committed, message.webView === web, message.name == "NicePlay", message.frameInfo.isMainFrame,
              sender.protocol == "https", sender.host.lowercased() == origin.host?.lowercased(),
              [0, 443].contains(sender.port), trusted(web.url), message.body as? String == "close" else { return }
        close()
    }
}
