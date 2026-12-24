import UIKit

/// 用假数据把 SDK 自带的每个界面直接弹出来，方便对照设计稿检查样式，不需要后台开通任何渠道。
/// 只给示例应用用：要写 `@_spi(Preview) import NicePlaySDK` 才看得到，游戏接入时请用 `NicePlay.start`、`showLogin`、`showAccountCenter`。
@_spi(Preview)
@MainActor
public enum NicePlayPreview {
    public static let screens = ["terms", "terms_decline", "terms_kr", "login", "pass_guest", "pass_apple", "pass_linked", "privacy_ask", "privacy_edit", "loading", "confirm", "message", "toast"]

    public static func title(_ screen: String) -> String {
        switch screen {
        case "terms": return "服务条款"
        case "terms_decline": return "服务条款 → 不同意后的确认"
        case "terms_kr": return "服务条款（韩国逐项同意）"
        case "login": return "登录方式选择"
        case "pass_guest": return "通行证（游客）"
        case "pass_apple": return "通行证（仅绑定 Apple）"
        case "pass_linked": return "通行证（已绑定）"
        case "privacy_ask": return "隐私偏好（首次授权）"
        case "privacy_edit": return "隐私偏好（设置）"
        case "loading": return NPLoading.Action.loading.title
        case "confirm": return "确认弹窗"
        case "message": return "提示弹窗"
        default: return "提示条"
        }
    }

    public static func show(_ screen: String) {
        switch screen {
        case "privacy_ask", "privacy_edit":
            let asking = screen == "privacy_ask"
            let page = NPPreferencesController(NPPrivacyPreferences(requireExplicitConsent: asking),
                                               asked: asking ? Set(NPDataPurpose.allCases) : nil,
                                               opsStatus: asking ? "" : "disabled") { _ in }
            NPDialogs.present(page, from: nil)
        case "loading":
            Task {
                await NPLoading.perform(.loading) { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            }
        case "terms", "terms_kr", "terms_decline":
            let page = NPTermsController(privacy: NicePlay.privacy, korean: screen == "terms_kr", pushOn: false, nightPushOn: false, previewLinks: true) { result in
                NPToast.show(result.map { "accept push=\($0.push) night=\($0.nightPush)" } ?? "decline")
            }
            NPDialogs.present(page, from: nil)
            if screen == "terms_decline" {
                Task {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    _ = await NPDialogs.modal(from: nil, title: NPStrings.get("terms_confirm_title"), message: NPStrings.get("terms_confirm_message"),
                                              buttons: [.init(title: NPStrings.get("exit")), .init(title: NPStrings.get("agreement_accept"), primary: true)], useMark: true)
                }
            }
        case "login":
            NPDialogs.present(NPLoginController(channels: [NPAuthType.apple, NPAuthType.google, NPAuthType.facebook, NPAuthType.tiktok]) { NPToast.show($0 ?? "cancel") }, from: nil)
        case "pass_guest", "pass_apple", "pass_linked":
            let multiple = screen == "pass_linked"
            let count = multiple ? 2 : (screen == "pass_apple" ? 1 : 0)
            let providers: [NPPassportController.Provider] = [
                .init(authType: NPAuthType.apple, state: multiple ? .unlink : (count == 1 ? .linked : .link)) { NPToast.show("Apple") },
                .init(authType: NPAuthType.google, state: multiple ? .unlink : .link) { NPToast.show("Google") },
                .init(authType: NPAuthType.facebook, state: .link) { NPToast.show("Facebook") },
                .init(authType: NPAuthType.tiktok, state: .link) { NPToast.show("TikTok") },
            ]
            let manage: [NPPassportController.Row] = [
                .init(icon: "switch", title: NPStrings.get("account_switch"), style: .highlight) { NPToast.show("switch") },
                .init(icon: "logout", title: NPStrings.get("account_logout")) { NPToast.show("logout") },
                .init(icon: "power", title: NPStrings.get("account_delete"), style: .danger) { NPToast.show("delete") },
            ]
            let more: [NPPassportController.Row] = [
                .init(icon: "file", title: NPStrings.get("terms")) { NPToast.show("terms") },
                .init(icon: "shield", title: NPStrings.get("privacy_policy")) { NPToast.show("privacy") },
                .init(icon: "support", title: NPStrings.get("support")) { NPToast.show("support") },
            ]
            let hint = count > 0 ? NPStrings.get("pass_linked_count", String(count)) : NPStrings.get("pass_guest_hint")
            NPPassportController.show(.init(userId: "1234567890123456789", linkedCount: count, hint: hint, providers: providers, manage: manage, more: more), from: nil)
        case "confirm":
            Task {
                _ = await NPDialogs.confirm(from: nil, title: NPStrings.get("account_unlink", "Google"), message: NPStrings.get("account_unlink_confirm", "Google"), confirmTitle: NPStrings.get("pass_unlink"))
            }
        case "message":
            Task { await NPDialogs.message(from: nil, title: NPStrings.get("account_delete"), NPStrings.get("account_delete_scheduled", "2026-12-15 10:00")) }
        default:
            NPToast.show(NPStrings.get("pass_uid_copied"))
        }
    }
}
