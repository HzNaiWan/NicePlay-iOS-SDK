#if canImport(NicePlayCore)
@_spi(NativeQR) import NicePlayCore
#endif
import UIKit
import PhotosUI
import Vision
import ImageIO
import UniformTypeIdentifiers

/// 扫码登录。生成端仅保留一份进程内挑战。扫码端只能通过本机交互明确同意或拒绝。
@MainActor
public final class NPQRLogin {
    private let api: NPAPI
    private var challenge: NPQRChallenge?
    private var deadline: TimeInterval = 0
    private var generation = 0
    private var pending = false
    private var confirming = false
    private var picker: NPQRPicker?
    private var enabled: Bool { NicePlay.featuresReady && NicePlay.initConfig.privacy.qrLoginEnabled }
    private var unavailable: NPError { NPError(NPErrorCode.busy, "QR login unavailable") }

    init(api: NPAPI) { self.api = api }

    func reset() {
        generation += 1
        challenge = nil
        picker?.cancel()
    }

    public func create() async throws -> NPQRChallenge {
        guard enabled, !pending, !confirming else { throw unavailable }
        pending = true
        defer { pending = false }
        reset()
        let stamp = generation
        let started = ProcessInfo.processInfo.systemUptime
        let result = try await api.createQR()
        guard enabled, generation == stamp else { throw unavailable }
        deadline = started + TimeInterval(result.expiresIn)
        challenge = result
        return result
    }

    public func poll() async throws -> NPQRStatus {
        guard enabled, !pending, !confirming else { throw unavailable }
        guard let challenge, ProcessInfo.processInfo.systemUptime < deadline else { reset(); return .expired }
        pending = true
        defer { pending = false }
        let stamp = generation
        let token = NicePlay.currentUser?.token
        let result = try await api.pollQR(challenge)
        guard enabled, stamp == generation, NicePlay.currentUser?.token == token else { throw unavailable }
        guard ProcessInfo.processInfo.systemUptime < deadline else { reset(); return .expired }
        if result.status != .pending { reset() }
        if result.status == .approved { try await NicePlay.finishQRLogin(result, expectedToken: token) }
        return result.status
    }

    /// 宿主扫码输入原文，禁止把解析后的字符串直接作为登录凭证。
    public func confirm(qrText: String, from presenter: UIViewController? = nil) async throws -> Bool {
        try await review(text: qrText, from: presenter)
    }

    /// 仅访问用户在系统照片选择器中单独选中的一张图片，不请求整个相册权限。
    public func pick(from presenter: UIViewController? = nil) async throws -> Bool {
        try await review(text: nil, from: presenter)
    }

    private func review(text: String?, from presenter: UIViewController?) async throws -> Bool {
        guard enabled, !pending, !confirming, let host = NPDialogs.top(from: presenter),
              host.viewIfLoaded?.window != nil, !host.isBeingDismissed, !host.isBeingPresented else { throw unavailable }
        guard let user = NicePlay.currentUser, !user.token.isEmpty, !user.offline, user.token == api.client.token else {
            throw NPError(NPErrorCode.notLoggedIn, "Online login required")
        }
        guard !user.isGuest else { throw NPError(NPErrorCode.badRequest, "Link an account before confirming QR login") }
        confirming = true
        defer { confirming = false; picker = nil }
        let stamp = generation
        let raw: String
        if let text {
            raw = text
        } else {
            let picker = NPQRPicker()
            self.picker = picker
            raw = try await picker.scan(from: host)
        }
        guard enabled, stamp == generation, user.token == api.client.token,
              host.viewIfLoaded?.window != nil else { throw unavailable }
        guard NPQRChallenge.parse(raw) != nil, raw != challenge?.qrText else {
            throw NPError(NPErrorCode.badRequest, "Invalid login QR")
        }
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let answer = await NPDialogs.modal(from: host, title: chinese ? "扫码登录" : "QR login",
            message: chinese ? "允许显示此二维码的设备登录当前账号？仅在你本人操作该设备时允许。" :
                               "Allow the device showing this QR code to sign in to your account? Only approve your own device.",
            buttons: [.init(title: chinese ? "拒绝" : "Deny"), .init(title: chinese ? "允许登录" : "Allow sign-in", primary: true)],
            dismissable: false)
        guard let answer, enabled, generation == stamp, NicePlay.currentUser?.userId == user.userId,
              NicePlay.currentUser?.isGuest == false, NicePlay.currentUser?.offline == false,
              api.client.token == user.token else { throw NPError(NPErrorCode.cancelled, "QR login cancelled") }
        try await api.confirmQR(raw, approve: answer == 1, expectedToken: user.token)
        guard generation == stamp, enabled, api.client.token == user.token else { throw unavailable }
        return answer == 1
    }
}

@MainActor
private final class NPQRPicker: NSObject, PHPickerViewControllerDelegate {
    private var continuation: CheckedContinuation<String, Error>?
    private weak var controller: PHPickerViewController?

    func scan(from host: UIViewController) async throws -> String {
        var config = PHPickerConfiguration()
        config.selectionLimit = 1
        config.filter = .images
        let screen = PHPickerViewController(configuration: config)
        screen.delegate = self
        controller = screen
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            host.present(screen, animated: true)
        }
    }

    func cancel() {
        controller?.dismiss(animated: true)
        complete(.failure(NPError(NPErrorCode.cancelled, "Selection cancelled")))
    }

    private func complete(_ result: Result<String, Error>) {
        let callback = continuation
        continuation = nil
        callback?.resume(with: result)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true) { [weak self] in
            guard let self, self.continuation != nil else { return }
            guard let provider = results.first?.itemProvider else { self.cancel(); return }
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] url, _ in
                let text = url.flatMap(Self.read)
                Task { @MainActor in
                    if let text { self?.complete(.success(text)) }
                    else { self?.complete(.failure(NPError(NPErrorCode.badRequest, "Select one readable login QR code"))) }
                }
            }
        }
    }

    private nonisolated static func read(_ url: URL) -> String? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 2048]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return nil }
        guard let codes = request.results, codes.count == 1 else { return nil }
        return codes.first?.payloadStringValue
    }
}
