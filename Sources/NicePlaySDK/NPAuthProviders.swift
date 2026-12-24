import AuthenticationServices
import UIKit
import GoogleSignIn
import TikTokOpenAuthSDK
import TikTokOpenSDKCore
#if canImport(FacebookLogin)
import FacebookLogin
import FacebookCore
#else
import FBSDKLoginKit
import FBSDKCoreKit
#endif

/// 调起各家的登录界面，换回要交给 NICEPLAY 服务器校验的凭据。
@MainActor
enum NPAuthProviders {
    /// iOS 上能用的第三方登录渠道
    static let supported: Set<String> = [NPAuthType.apple, NPAuthType.google, NPAuthType.facebook, NPAuthType.tiktok]

    private static var appleSession: AppleSession?
    private static var facebookStarted = false

    static func signIn(_ channel: NPLoginChannel, from presenter: UIViewController, options: NicePlayOptions) async throws -> NPCredential {
        switch channel.channel {
        case NPAuthType.apple: return try await apple(presenter)
        case NPAuthType.google: return try await google(presenter, options: options)
        case NPAuthType.facebook: return try await facebook(presenter)
        case NPAuthType.tiktok: return try await tiktok(channel)
        default: throw NPError(NPErrorCode.provider, "Login with \(channel.channel) is not supported on iOS")
        }
    }

    // MARK: Apple

    private static func apple(_ presenter: UIViewController) async throws -> NPCredential {
        // 随机串的 SHA-256 放进请求，Apple 会原样写进身份令牌，服务器比对这个值，防止令牌被拿去重放
        let nonce = NPSigner.sha256Hex(Data(NPClient.randomHex(16).utf8))
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = []
        request.nonce = nonce
        let session = AppleSession(window: presenter.view.window)
        appleSession = session
        defer { appleSession = nil }
        let token = try await session.run(request)
        return NPCredential(authType: NPAuthType.apple, idToken: token, nonce: nonce)
    }

    private final class AppleSession: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
        private let window: UIWindow?
        private var continuation: CheckedContinuation<String, Error>?

        init(window: UIWindow?) { self.window = window }

        func run(_ request: ASAuthorizationAppleIDRequest) async throws -> String {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let controller = ASAuthorizationController(authorizationRequests: [request])
                controller.delegate = self
                controller.presentationContextProvider = self
                controller.performRequests()
            }
        }

        func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { window ?? ASPresentationAnchor() }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential, let data = credential.identityToken,
                  let token = String(data: data, encoding: .utf8) else {
                finish(.failure(NPError(NPErrorCode.provider, "Apple returned no identity token")))
                return
            }
            finish(.success(token))
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
            if (error as? ASAuthorizationError)?.code == .canceled {
                finish(.failure(NPError(NPErrorCode.cancelled, "Cancelled")))
            } else {
                finish(.failure(NPError(NPErrorCode.provider, "APPLE: \((error as NSError).code) \(error.localizedDescription)")))
            }
        }

        private func finish(_ result: Result<String, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    // MARK: Google

    private static func google(_ presenter: UIViewController, options: NicePlayOptions) async throws -> NPCredential {
        let clientID = options.googleClientID.isEmpty ? (Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String ?? "") : options.googleClientID
        guard !clientID.isEmpty else { throw NPError(NPErrorCode.provider, "GOOGLE: set NicePlayOptions.googleClientID") }
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)
        do {
            let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter)
            guard let token = result.user.idToken?.tokenString else { throw NPError(NPErrorCode.provider, "Google returned no ID token") }
            return NPCredential(authType: NPAuthType.google, idToken: token)
        } catch let error as NPError {
            throw error
        } catch {
            if (error as NSError).domain == kGIDSignInErrorDomain, (error as NSError).code == GIDSignInError.canceled.rawValue {
                throw NPError(NPErrorCode.cancelled, "Cancelled")
            }
            throw NPError(NPErrorCode.provider, "GOOGLE: \((error as NSError).code) \(error.localizedDescription)")
        }
    }

    // MARK: Facebook

    /// 登录和绑定共用此入口，只读取当前 ATT 状态，不触发授权弹窗。
    private static func facebook(_ presenter: UIViewController) async throws -> NPCredential {
        guard facebookStarted else { throw NPError(NPErrorCode.provider, "FACEBOOK: login not configured") }
        let nonce = NPClient.randomHex(16)
        let useClassic = NicePlay.privacy?.isTrackingAuthorized == true
        guard let configuration = LoginConfiguration(permissions: ["public_profile"], tracking: useClassic ? .enabled : .limited, nonce: nonce) else {
            throw NPError(NPErrorCode.provider, "FACEBOOK: invalid login configuration")
        }
        return try await withCheckedThrowingContinuation { continuation in
            LoginManager().logIn(viewController: presenter, configuration: configuration) { result in
                switch result {
                case .cancelled:
                    continuation.resume(throwing: NPError(NPErrorCode.cancelled, "Cancelled"))
                case .failed(let error):
                    continuation.resume(throwing: NPError(NPErrorCode.provider, "FACEBOOK: \((error as NSError).code) \(error.localizedDescription)"))
                case .success(_, _, let accessToken):
                    if useClassic, let token = accessToken?.tokenString, !token.isEmpty {
                        continuation.resume(returning: NPCredential(authType: NPAuthType.facebook, accessToken: token))
                    } else if let token = AuthenticationToken.current, token.nonce == nonce, !token.tokenString.isEmpty {
                        // 受限登录或 Meta 自动降级时，只接受本次授权的身份令牌。
                        continuation.resume(returning: NPCredential(authType: NPAuthType.facebook, idToken: token.tokenString, nonce: nonce))
                    } else {
                        continuation.resume(throwing: NPError(NPErrorCode.provider, "Facebook returned no authentication token"))
                    }
                }
            }
        }
    }

    // MARK: TikTok

    private static var tiktokRequest: TikTokAuthRequest?

    private static func tiktok(_ channel: NPLoginChannel) async throws -> NPCredential {
        guard !channel.tiktokRedirectUri.isEmpty else { throw NPError(NPErrorCode.provider, "TIKTOK: redirect URI is not configured") }
        let request = TikTokAuthRequest(scopes: ["user.info.basic"], redirectURI: channel.tiktokRedirectUri)
        tiktokRequest = request
        return try await withCheckedThrowingContinuation { continuation in
            request.send { response in
                Task { @MainActor in tiktokRequest = nil }
                guard let response = response as? TikTokAuthResponse else {
                    continuation.resume(throwing: NPError(NPErrorCode.provider, "TIKTOK: unexpected response"))
                    return
                }
                if response.errorCode == .noError, let code = response.authCode, !code.isEmpty {
                    continuation.resume(returning: NPCredential(authType: NPAuthType.tiktok, authCode: code, codeVerifier: request.pkce.codeVerifier))
                } else if response.errorCode == .cancelled {
                    continuation.resume(throwing: NPError(NPErrorCode.cancelled, "Cancelled"))
                } else {
                    continuation.resume(throwing: NPError(NPErrorCode.provider, "TIKTOK: \(response.errorCode.rawValue) \(response.errorDescription ?? "")"))
                }
            }
        }
    }

    // MARK: 应用生命周期转发

    static func didFinishLaunching(_ application: UIApplication, _ launchOptions: [UIApplication.LaunchOptionsKey: Any]?) {
        guard !facebookStarted else { return }
        ApplicationDelegate.shared.application(application, didFinishLaunchingWithOptions: launchOptions)
        facebookStarted = true
    }

    static func open(_ url: URL, application: UIApplication, options: [UIApplication.OpenURLOptionsKey: Any]) -> Bool {
        if GIDSignIn.sharedInstance.handle(url) { return true }
        if TikTokURLHandler.handleOpenURL(url) { return true }
        return facebookStarted && ApplicationDelegate.shared.application(application, open: url, options: options)
    }

    static func signOutProviders() {
        GIDSignIn.sharedInstance.signOut()
        if facebookStarted { LoginManager().logOut() }
    }
}
