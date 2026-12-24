import UIKit

/// 通行证（账号中心）：账号卡片、登录方式的绑定与解绑、账号管理。整页显示，对应设计稿的“通行证”两个状态。
/// 设计稿只画了切换账号和注销账号；退出登录、隐私设置、协议和客服这些已有的入口用同样的行样式补在后面。
final class NPPassportController: UIViewController {
    struct Model {
        var userId: String
        var linkedCount: Int
        /// 卡片最下面的一句话；离线时是离线提示。
        var hint: String
        var providers: [Provider]
        var manage: [Row]
        var more: [Row]
    }

    enum ProviderState {
        /// 没绑定，可以绑定。
        case link
        /// 已绑定，可以解绑。
        case unlink
        /// 已绑定，但这是唯一的登录方式或当前离线，不能解绑。
        case linked
        /// 没绑定，当前也不能绑定（离线）。
        case none
    }

    struct Provider {
        var authType: String
        var state: ProviderState
        var action: () -> Void
    }

    enum RowStyle {
        case normal, highlight, danger
    }

    struct Row {
        var icon: String
        var title: String
        var style: RowStyle = .normal
        var action: () -> Void
    }

    private static weak var current: NPPassportController?

    /// 打开通行证。已经开着就只换内容（绑定、解绑之后用来刷新）。
    static func show(_ model: Model, from presenter: UIViewController?) {
        if let open = current, open.presentingViewController != nil, !open.isBeingDismissed {
            open.model = model
            open.rebuild()
            return
        }
        let controller = NPPassportController(model: model)
        if NPDialogs.present(controller, from: presenter) { current = controller }
    }

    /// 关掉通行证（退出登录、注销之后）。
    static func close() async {
        guard let open = current, open.presentingViewController != nil, !open.isBeingDismissed else { return }
        current = nil
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            open.dismiss(animated: true) { continuation.resume() }
        }
    }

    private var model: Model
    private let body = UIStackView()

    private init(model: Model) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var preferredStatusBarStyle: UIStatusBarStyle { .darkContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NPTheme.paper
        let guide = view.safeAreaLayoutGuide

        // 导航：返回、标题、关闭
        let nav = UIView()
        let back = navButton("back")
        let close = navButton("close")
        let title = NPTheme.label(NPStrings.get("pass_title"), size: 15, weight: .bold, color: NPTheme.ink)
        let scroll = UIScrollView()
        scroll.showsVerticalScrollIndicator = false
        body.axis = .vertical
        body.alignment = .fill
        for item in [nav, title, scroll, body] { item.translatesAutoresizingMaskIntoConstraints = false }
        view.addSubview(nav)
        nav.addSubview(back)
        nav.addSubview(title)
        nav.addSubview(close)
        view.addSubview(scroll)
        scroll.addSubview(body)

        let fullWidth = nav.widthAnchor.constraint(equalTo: guide.widthAnchor)
        // 页面宽度由安全区和最大宽度决定，不能随登录方式行的内容收缩。
        fullWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            fullWidth,
            nav.widthAnchor.constraint(lessThanOrEqualToConstant: NPTheme.maxContentWidth),
            nav.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            nav.topAnchor.constraint(equalTo: guide.topAnchor, constant: npu(5)),
            nav.heightAnchor.constraint(equalToConstant: npu(32)),
            back.leadingAnchor.constraint(equalTo: nav.leadingAnchor, constant: npu(17)), back.centerYAnchor.constraint(equalTo: nav.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: nav.trailingAnchor, constant: npu(-17)), close.centerYAnchor.constraint(equalTo: nav.centerYAnchor),
            title.centerXAnchor.constraint(equalTo: nav.centerXAnchor), title.centerYAnchor.constraint(equalTo: nav.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: nav.bottomAnchor, constant: npu(8)), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: nav.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: nav.trailingAnchor),
            body.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: npu(2)),
            body.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: npu(-23)),
            body.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: npu(17)),
            body.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: npu(-17)),
        ])
        rebuild()
    }

    private func navButton(_ icon: String) -> UIView {
        let button = NPTapView(normal: .white, pressed: UIColor(np: 0xEBEAF1), radius: 9, border: NPTheme.line) { [weak self] in self?.dismiss(animated: true) }
        let image = NPIconView(icon, size: 17)
        button.addSubview(image)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: npu(33)), button.heightAnchor.constraint(equalToConstant: npu(32)),
            image.centerXAnchor.constraint(equalTo: button.centerXAnchor), image.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        button.isAccessibilityElement = true
        button.accessibilityLabel = NPStrings.get("close")
        button.accessibilityTraits = .button
        return button
    }

    private func rebuild() {
        guard isViewLoaded else { return }
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let card = identity()
        body.addArrangedSubview(card)
        if !model.providers.isEmpty {
            section(NPStrings.get("pass_methods"))
            body.addArrangedSubview(NPSheetController.listBox(model.providers.map { providerRow($0) }, rowHeight: 49, radius: 12))
        }
        if !model.manage.isEmpty {
            section(NPStrings.get("pass_manage"))
            rows(model.manage)
        }
        if !model.more.isEmpty {
            section(NPStrings.get("pass_more"))
            rows(model.more)
        }
    }

    private func section(_ title: String) {
        if let last = body.arrangedSubviews.last { body.setCustomSpacing(npu(19), after: last) }
        let label = NPTheme.label(title, size: 13, weight: .bold, color: NPTheme.ink, kern: 0.015)
        body.addArrangedSubview(label)
        body.setCustomSpacing(npu(8), after: label)
    }

    private func rows(_ items: [Row]) {
        for item in items {
            let view = row(item)
            body.addArrangedSubview(view)
            body.setCustomSpacing(npu(7), after: view)
        }
    }

    private func identity() -> UIView {
        let linked = model.linkedCount > 0
        let card = UIView()
        card.backgroundColor = NPTheme.ink
        card.layer.cornerRadius = npu(14)
        card.clipsToBounds = true
        let fold = NPShapeView(NPTheme.fold(linked: linked))
        card.addSubview(fold)

        // 未绑定 / 已绑定 的小标签，前面一个菱形点
        let badgeText = NPTheme.label(NPStrings.get(linked ? "pass_badge_linked" : "pass_badge_guest"), size: 10, weight: .semibold, color: .white)
        let badgeLine = NPSheetController.line([NPShapeView(NPTheme.diamond(linked ? NPTheme.yellow : NPTheme.blue)).sized(8, 8), badgeText], spacing: 5)
        let badge = UIView()
        badge.backgroundColor = UIColor.white.withAlphaComponent(0.125)
        badge.layer.cornerRadius = npu(4)
        badgeLine.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(badgeLine)
        NSLayoutConstraint.activate([
            badgeLine.topAnchor.constraint(equalTo: badge.topAnchor, constant: npu(4)), badgeLine.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: npu(-4)),
            badgeLine.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: npu(7)), badgeLine.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: npu(-7)),
        ])

        let column = UIStackView(arrangedSubviews: [badge])
        column.axis = .vertical
        column.alignment = .leading
        column.setCustomSpacing(npu(8), after: badge)
        let name = NPTheme.label(NPStrings.get(linked ? "pass_mine" : "pass_guest"), size: 23, weight: .bold, color: .white, kern: -0.03)
        column.addArrangedSubview(name)
        column.setCustomSpacing(npu(2), after: name)
        if !model.userId.isEmpty {
            let userId = model.userId
            let text = NPTheme.label("UID " + userId, size: 11, weight: .semibold, color: NPTheme.onDark, kern: 0.06)
            let copy = NPTapView(pressed: .clear) {
                UIPasteboard.general.string = userId
                NPToast.show(NPStrings.get("pass_uid_copied"))
            }
            copy.fill(NPSheetController.line([text, NPIconView("copy", size: 13, color: NPTheme.onDark)], spacing: 7), insets: UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 8))
            copy.semanticContentAttribute = .forceLeftToRight
            column.addArrangedSubview(copy)
            column.setCustomSpacing(npu(3), after: copy)
        }
        column.addArrangedSubview(NPTheme.label(model.hint, size: 10, color: NPTheme.onDark, lineHeight: 1.4))

        column.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(column)
        NSLayoutConstraint.activate([
            fold.topAnchor.constraint(equalTo: card.topAnchor), fold.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            fold.leadingAnchor.constraint(equalTo: card.leadingAnchor), fold.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: npu(140)),
            column.topAnchor.constraint(equalTo: card.topAnchor, constant: npu(16)),
            column.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: npu(-16)),
            column.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: npu(16)),
            // 右边留出折角的位置
            column.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: npu(-76)),
        ])
        return card
    }

    private func providerRow(_ item: Provider) -> UIView {
        let name = NPTheme.label(NPStrings.channelName(item.authType), size: 12, weight: .semibold, color: NPTheme.ink)
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var views: [UIView] = [NPIconView("logo_" + item.authType.lowercased(), size: 20), name]
        switch item.state {
        case .link:
            views.append(actionButton(NPStrings.get("pass_link"), fill: UIColor(np: 0xDBEFFD), pressed: UIColor(np: 0xC7E6FC), color: UIColor(np: 0x0E4C83), action: item.action))
        case .unlink:
            views.append(actionButton(NPStrings.get("pass_unlink"), fill: UIColor(np: 0xE6EAF8), pressed: UIColor(np: 0xD3D8F3), color: UIColor(np: 0x0D279D), action: item.action))
        case .linked:
            let label = NPTheme.label(NPStrings.get("pass_badge_linked"), size: 11, weight: .bold, color: NPTheme.muted)
            label.textAlignment = .center
            let linkWidth = (NPStrings.get("pass_link") as NSString).size(withAttributes: [.font: label.font!]).width + npu(20)
            let width = max(providerActionWidth, ceil(linkWidth), ceil(label.intrinsicContentSize.width))
            let preferredWidth = label.widthAnchor.constraint(equalToConstant: width)
            preferredWidth.priority = UILayoutPriority(998)
            preferredWidth.isActive = true
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            views.append(label)
        case .none:
            break
        }
        let line = NPSheetController.line(views, spacing: 13)
        line.setCustomSpacing(npu(8), after: name)
        return line
    }

    private var providerActionWidth: CGFloat { npu(51) }

    private func actionButton(_ title: String, fill: UIColor, pressed: UIColor, color: UIColor, action: @escaping () -> Void) -> UIView {
        let button = NPTapView(normal: fill, pressed: pressed, radius: 6, onTap: action)
        let label = NPTheme.label(title, size: 11, weight: .bold, color: color, lines: 1)
        label.textAlignment = .center
        button.fill(label, insets: UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        NSLayoutConstraint.activate([
            button.heightAnchor.constraint(equalToConstant: npu(30)), button.widthAnchor.constraint(greaterThanOrEqualToConstant: providerActionWidth),
        ])
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.isAccessibilityElement = true
        button.accessibilityLabel = title
        button.accessibilityTraits = .button
        return button
    }

    private func row(_ item: Row) -> UIView {
        let color = item.style == .danger ? NPTheme.danger : NPTheme.ink
        let button: NPTapView
        switch item.style {
        case .highlight: button = NPTapView(normal: UIColor(np: 0xFFF3CE), pressed: UIColor(np: 0xFFEFB9), radius: 8, border: UIColor(np: 0xFFEDB1), onTap: item.action)
        case .danger: button = NPTapView(normal: .white, pressed: UIColor(np: 0xFEECF5), radius: 8, border: NPTheme.line, onTap: item.action)
        case .normal: button = NPTapView(normal: .white, pressed: NPTheme.pressed, radius: 8, border: NPTheme.line, onTap: item.action)
        }
        let label = NPTheme.label(item.title, size: 12, weight: .bold, color: color)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.fill(NPSheetController.line([NPIconView(item.icon, size: 17, color: color), label, NPIconView("next", size: 14, color: color)]),
                    insets: UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 10))
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: npu(41)).isActive = true
        button.isAccessibilityElement = true
        button.accessibilityLabel = item.title
        button.accessibilityTraits = .button
        return button
    }
}
