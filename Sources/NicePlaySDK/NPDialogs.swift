import UIKit

/// SDK 自带的界面，按 NICEPLAY 的设计稿绘制：确认弹窗、登录方式选择、服务条款、通行证（账号中心）。
/// 游戏想要自己的界面时可以不用这些，直接调用 NicePlay 的 login(with:)、bind 等接口。
@MainActor
enum NPDialogs {
    /// 当前最上层的页面。游戏没传页面时用它来弹窗、弹广告。
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    /// 从 `presenter` 所在的那一摞页面的最上面弹出。SDK 的界面会叠在一起（通行证上面弹确认框），所以总是找到最上面那个再弹。
    @discardableResult
    static func present(_ controller: UIViewController, from presenter: UIViewController?) -> Bool {
        guard let top = top(from: presenter) else { return false }
        top.present(controller, animated: true)
        return true
    }

    /// `presenter` 上面叠着的最上层页面；没传时取当前窗口最上层的页面。
    static func top(from presenter: UIViewController?) -> UIViewController? {
        guard var top = presenter ?? topViewController() else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    struct Button {
        let title: String
        var primary = false
    }

    /// 设计稿里的居中弹窗：顶部五色条，标题、说明，一到两个按钮。返回玩家点的按钮序号；点外面关掉或弹不出来时返回 nil。
    static func modal(from presenter: UIViewController?, title: String?, message: String, buttons: [Button], useMark: Bool = false, dismissable: Bool = true) async -> Int? {
        await withCheckedContinuation { continuation in
            let controller = NPModalController(title: title, message: message, buttons: buttons, useMark: useMark, dismissable: dismissable) { continuation.resume(returning: $0) }
            if !present(controller, from: presenter) { continuation.resume(returning: nil) }
        }
    }

    /// 取消 / 确认。`title` 不传时用确认按钮上的字。`primary` 为 false 时确认按钮不突出显示（用于注销这类危险操作）。
    static func confirm(from presenter: UIViewController?, title: String? = nil, message: String, confirmTitle: String, primary: Bool = true) async -> Bool {
        await modal(from: presenter, title: title ?? confirmTitle, message: message,
                    buttons: [Button(title: NPStrings.get("cancel")), Button(title: confirmTitle, primary: primary)]) == 1
    }

    /// 一条需要玩家看完再点掉的提示。
    static func message(from presenter: UIViewController?, title: String? = nil, _ text: String) async {
        _ = await modal(from: presenter, title: title, message: text, buttons: [Button(title: NPStrings.get("close"), primary: true)])
    }

    /// 二选一，不能点外面关掉。返回玩家是否选了 `positiveTitle`；没有页面可弹时返回 false。
    static func choice(from presenter: UIViewController?, title: String? = nil, message: String, positiveTitle: String, negativeTitle: String) async -> Bool {
        await modal(from: presenter, title: title, message: message,
                    buttons: [Button(title: negativeTitle), Button(title: positiveTitle, primary: true)], dismissable: false) == 1
    }

    /// 用提示条显示一条错误。玩家自己取消的不提示。
    static func toast(from presenter: UIViewController?, _ error: NPError) async {
        if error.isCancelled { return }
        if let support = NicePlay.latestSupport, support.stage == "LOGIN", support.code == "SDK_\(error.code)" {
            NPToast.showSupport(support.traceId, message: NPStrings.message(for: error))
        } else {
            NPToast.show(NPStrings.message(for: error), seconds: 3.5)
        }
    }
}

/// 盖在游戏上面的半透明层。点空白处时调用 `onBackdropTap`。
class NPOverlayController: UIViewController, UIGestureRecognizerDelegate {
    var onBackdropTap: (() -> Void)?

    init() {
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NPTheme.shade
        let tap = UITapGestureRecognizer(target: self, action: #selector(backdropTapped))
        tap.delegate = self
        view.addGestureRecognizer(tap)
    }

    @objc private func backdropTapped() { onBackdropTap?() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touch.view === view
    }
}

final class NPModalController: NPOverlayController {
    private let heading: String?
    private let message: String
    private let buttons: [NPDialogs.Button]
    private let useMark: Bool
    private let done: (Int?) -> Void
    private var finished = false

    init(title: String?, message: String, buttons: [NPDialogs.Button], useMark: Bool, dismissable: Bool, done: @escaping (Int?) -> Void) {
        self.heading = (title ?? "").isEmpty ? nil : title
        self.message = message
        self.buttons = buttons
        self.useMark = useMark
        self.done = done
        super.init()
        if dismissable { onBackdropTap = { [weak self] in self?.finish(nil) } }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func finish(_ index: Int?) {
        if finished { return }
        finished = true
        dismiss(animated: true) { [done] in done(index) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let shadow = UIView()
        shadow.layer.shadowColor = UIColor.black.cgColor
        shadow.layer.shadowOpacity = 0.2
        shadow.layer.shadowRadius = 18
        shadow.layer.shadowOffset = CGSize(width: 0, height: 16)
        let card = UIView()
        card.backgroundColor = .white
        card.layer.cornerRadius = npu(16)
        card.clipsToBounds = true
        let stripe = NPShapeView(NPTheme.stripe)
        let column = UIStackView()
        column.axis = .vertical
        column.alignment = .fill
        if useMark {
            let holder = UIStackView(arrangedSubviews: [NPShapeView(NPTheme.mark).sized(52, 26), UIView()])
            column.addArrangedSubview(holder)
            column.setCustomSpacing(npu(12), after: holder)
        }
        if let heading = heading {
            let label = NPTheme.label(heading, size: 21, weight: .bold, color: NPTheme.ink, lineHeight: 1.25, kern: -0.03)
            column.addArrangedSubview(label)
            column.setCustomSpacing(npu(8), after: label)
        }
        // 没有标题时正文就是主角，用深一点、大一点的字
        let body = heading == nil
            ? NPTheme.label(message, size: 14, color: NPTheme.ink, lineHeight: 1.6)
            : NPTheme.label(message, size: 12, color: NPTheme.muted, lineHeight: 1.75)
        column.addArrangedSubview(body)
        column.setCustomSpacing(npu(19), after: body)
        let actions = UIStackView()
        actions.axis = .horizontal
        actions.distribution = .fillEqually
        actions.spacing = npu(8)
        for (index, button) in buttons.enumerated() {
            actions.addArrangedSubview(NPTapView.cta(button.title, button.primary ? .primary : .secondary) { [weak self] in self?.finish(index) })
        }
        column.addArrangedSubview(actions)

        for item in [shadow, card, column] { item.translatesAutoresizingMaskIntoConstraints = false }
        view.addSubview(shadow)
        shadow.addSubview(card)
        card.addSubview(stripe)
        card.addSubview(column)
        let guide = view.safeAreaLayoutGuide
        let width = shadow.widthAnchor.constraint(equalToConstant: npu(320))
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            width,
            shadow.centerXAnchor.constraint(equalTo: guide.centerXAnchor), shadow.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
            shadow.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: npu(20)),
            shadow.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor, constant: npu(12)),
            card.topAnchor.constraint(equalTo: shadow.topAnchor), card.bottomAnchor.constraint(equalTo: shadow.bottomAnchor),
            card.leadingAnchor.constraint(equalTo: shadow.leadingAnchor), card.trailingAnchor.constraint(equalTo: shadow.trailingAnchor),
            stripe.topAnchor.constraint(equalTo: card.topAnchor), stripe.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stripe.trailingAnchor.constraint(equalTo: card.trailingAnchor), stripe.heightAnchor.constraint(equalToConstant: npu(5)),
            column.topAnchor.constraint(equalTo: card.topAnchor, constant: npu(21)), column.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: npu(-16)),
            column.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: npu(17)), column.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: npu(-17)),
        ])
    }
}

/// 设计稿里从底部升起的白色弹层。`launch` 为 true 时背后是深色的品牌背景（首次启动的服务条款），否则是半透明遮罩。
/// 子类在 `build()` 里往 `column` 里加内容。
class NPSheetController: NPOverlayController {
    let column = UIStackView()
    private let launch: Bool

    init(launch: Bool) {
        self.launch = launch
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    func build() {}

    override func viewDidLoad() {
        super.viewDidLoad()
        let guide = view.safeAreaLayoutGuide
        if launch {
            view.backgroundColor = NPTheme.ink
            let background = NPLaunchView()
            background.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(background)
            let brand = NPTheme.label(NPTheme.brand, size: 31, weight: .heavy, color: .white, kern: 0.15)
            let sub = NPTheme.label(NPTheme.brandSub, size: 12, weight: .medium, color: .white, kern: 0.38)
            let wordmark = UIStackView(arrangedSubviews: [brand, sub])
            wordmark.axis = .vertical
            wordmark.alignment = .center
            wordmark.spacing = npu(9)
            wordmark.isUserInteractionEnabled = false
            wordmark.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(wordmark)
            NSLayoutConstraint.activate([
                background.topAnchor.constraint(equalTo: view.topAnchor), background.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                background.leadingAnchor.constraint(equalTo: view.leadingAnchor), background.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                wordmark.topAnchor.constraint(equalTo: guide.topAnchor, constant: npu(45)), wordmark.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            ])
        }

        let sheet = UIView()
        sheet.backgroundColor = .white
        sheet.layer.cornerRadius = npu(24)
        sheet.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        sheet.clipsToBounds = true
        let scroll = UIScrollView()
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        column.axis = .vertical
        column.alignment = .fill
        let tab = NPShapeView(NPTheme.tab)
        for item in [sheet, scroll, column] { item.translatesAutoresizingMaskIntoConstraints = false }
        view.addSubview(sheet)
        sheet.addSubview(scroll)
        scroll.addSubview(column)
        sheet.addSubview(tab)

        let fullWidth = sheet.widthAnchor.constraint(equalTo: view.widthAnchor)
        fullWidth.priority = .defaultHigh
        // 内容不多时弹层和内容一样高；内容太多时最高到屏幕顶部附近，里面可以滚动
        let fit = scroll.heightAnchor.constraint(equalTo: column.heightAnchor, constant: npu(25 + 29))
        fit.priority = .defaultLow
        NSLayoutConstraint.activate([
            fullWidth,
            sheet.widthAnchor.constraint(lessThanOrEqualToConstant: NPTheme.maxContentWidth),
            sheet.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            sheet.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            sheet.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor, constant: npu(20)),
            scroll.topAnchor.constraint(equalTo: sheet.topAnchor), scroll.leadingAnchor.constraint(equalTo: sheet.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: sheet.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: sheet.safeAreaLayoutGuide.bottomAnchor),
            fit,
            column.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: npu(25)),
            column.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: npu(-29)),
            column.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: npu(22)),
            column.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: npu(-22)),
            tab.topAnchor.constraint(equalTo: sheet.topAnchor), tab.leadingAnchor.constraint(equalTo: sheet.leadingAnchor, constant: npu(24)),
            tab.widthAnchor.constraint(equalToConstant: npu(73)), tab.heightAnchor.constraint(equalToConstant: npu(5)),
        ])
        build()
    }

    func titleLabel(_ text: String) -> UILabel {
        NPTheme.label(text, size: 25, weight: .bold, color: NPTheme.ink, lineHeight: 1.25, kern: -0.03)
    }

    /// 带描边的圆角列表框，行与行之间有分隔线。
    static func listBox(_ rows: [UIView], rowHeight: CGFloat, radius: CGFloat = 11) -> UIView {
        let box = UIView()
        box.backgroundColor = .white
        box.layer.cornerRadius = npu(radius)
        box.layer.borderWidth = 1
        box.layer.borderColor = NPTheme.line.cgColor
        let stack = UIStackView()
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = UIView()
                line.backgroundColor = NPTheme.line
                line.heightAnchor.constraint(equalToConstant: npu(1)).isActive = true
                stack.addArrangedSubview(line)
            }
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: npu(rowHeight)).isActive = true
            stack.addArrangedSubview(row)
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: npu(1)), stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: npu(-1)),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: npu(10)), stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: npu(-10)),
        ])
        return box
    }

    /// 横排：若干个控件，中间用 `spacing` 隔开，垂直居中。
    static func line(_ views: [UIView], spacing: CGFloat = 8) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = npu(spacing)
        return stack
    }
}

/// 首次启动背景上的那条倾斜的大标志。
final class NPLaunchView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = NPTheme.ink
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        drawTexture(context)
        drawRibbon(context)
    }

    /// 设计稿：顶部 64 到高度 68% 之间铺 133 度的细斜线，每 58 一条，从左到右由透明渐显。
    private func drawTexture(_ context: CGContext) {
        let area = CGRect(x: 0, y: npu(64), width: bounds.width, height: bounds.height * 0.68 - npu(64))
        guard area.height > 0, area.width > 0 else { return }
        let space = CGColorSpaceCreateDeviceRGB()
        context.saveGState()
        context.clip(to: area)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        // 斜线垂直于 133 度方向
        let angle = 133 * CGFloat.pi / 180
        let dx = sin(angle), dy = -cos(angle)
        let reach = area.width + area.height
        let step = npu(58)
        context.setStrokeColor(UIColor(np: 0xF4F6FF, alpha: 9.0 / 255.0).cgColor)
        context.setLineWidth(npu(1))
        var offset = -reach
        while offset <= reach {
            let px = area.midX + dx * offset, py = area.midY + dy * offset
            context.move(to: CGPoint(x: px + dy * reach, y: py - dx * reach))
            context.addLine(to: CGPoint(x: px - dy * reach, y: py + dx * reach))
            offset += step
        }
        context.strokePath()
        // 105 度方向的渐变遮罩：左侧透明，右侧完全显示
        let fade = 105 * CGFloat.pi / 180
        let fx = sin(fade), fy = -cos(fade)
        let half = (abs(area.width * fx) + abs(area.height * fy)) / 2
        let colors = [UIColor(white: 0, alpha: 0).cgColor, UIColor(white: 0, alpha: 1).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
            context.setBlendMode(.destinationIn)
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: area.midX - fx * half, y: area.midY - fy * half),
                end: CGPoint(x: area.midX + fx * half, y: area.midY + fy * half),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// 设计稿：标志宽度是屏幕的 174%，水平居中，顶部在 124 处，38% 不透明，上沿向下由淡变实。
    private func drawRibbon(_ context: CGContext) {
        let base = min(bounds.width, npu(520))
        let width = base * 1.74
        let height = width * 323 / 640
        let area = CGRect(x: (bounds.width - width) / 2, y: npu(124), width: width, height: height)
        context.saveGState()
        context.clip(to: area)
        context.setAlpha(0.38)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        NPTheme.fill(NPTheme.mark, in: area, context: context)
        let colors = [UIColor(white: 0, alpha: 1.0 / 3.0).cgColor, UIColor(white: 0, alpha: 1).cgColor, UIColor(white: 0, alpha: 1).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.42, 1]) {
            context.setBlendMode(.destinationIn)
            context.drawLinearGradient(
                gradient, start: CGPoint(x: 0, y: area.minY), end: CGPoint(x: 0, y: area.maxY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

/// 设计稿风格的勾选框。
final class NPCheckView: UIView {
    private let tick = NPIconView("check", size: 14, color: NPTheme.ink)

    var isChecked = false {
        didSet { render() }
    }

    init() {
        super.init(frame: .zero)
        layer.cornerRadius = npu(5)
        layer.borderWidth = 1
        isUserInteractionEnabled = false
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(tick)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: npu(18)), heightAnchor.constraint(equalToConstant: npu(18)),
            tick.centerXAnchor.constraint(equalTo: centerXAnchor), tick.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func render() {
        backgroundColor = isChecked ? NPTheme.yellow : .white
        layer.borderColor = (isChecked ? NPTheme.yellow : UIColor(np: 0xC9CDD8)).cgColor
        tick.isHidden = !isChecked
    }
}

/// 服务条款。普通地区：用户协议、隐私协议两个入口，“同意并继续”和“不同意”。
/// 韩国：用户协议、隐私政策必须勾选才能继续；活动推送、夜间推送可以不勾。
/// 点“不同意”会先弹一次确认，选“退出”才算拒绝。结果通过 `done` 返回，拒绝时为 nil。
final class NPTermsController: NPSheetController {
    struct Result {
        let push: Bool
        let nightPush: Bool
    }

    private weak var privacy: NPPrivacy?
    private let korean: Bool
    private let previewLinks: Bool
    private let done: (Result?) -> Void
    private var finished = false
    private let all = NPCheckView()
    private let terms = NPCheckView()
    private let policy = NPCheckView()
    private let push = NPCheckView()
    private let nightPush = NPCheckView()
    private var acceptButton: NPTapView?

    /// - Parameter previewLinks: 界面预览用：不管后台有没有配协议地址，都把两个协议入口显示出来。
    init(privacy: NPPrivacy, korean: Bool, pushOn: Bool, nightPushOn: Bool, previewLinks: Bool = false, done: @escaping (Result?) -> Void) {
        self.privacy = privacy
        self.korean = korean
        self.previewLinks = previewLinks
        self.done = done
        super.init(launch: true)
        push.isChecked = pushOn
        nightPush.isChecked = nightPushOn
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var hasTerms: Bool { previewLinks || privacy?.hasTerms == true }
    private var hasPolicy: Bool { previewLinks || privacy?.hasPrivacyPolicy == true }

    override func build() {
        let title = titleLabel(NPStrings.get("terms_title"))
        column.addArrangedSubview(title)
        column.setCustomSpacing(npu(9), after: title)
        let message = NPTheme.label(NPStrings.get(korean ? "agreement_message" : "terms_message"), size: 12, color: NPTheme.muted, lineHeight: 1.75)
        column.addArrangedSubview(message)
        column.setCustomSpacing(npu(12), after: message)

        if korean {
            let allRow = checkRow(all, NPStrings.get("terms_agree_all"), bold: true, link: nil)
            column.addArrangedSubview(allRow)
            column.setCustomSpacing(npu(4), after: allRow)
            let box = NPSheetController.listBox([
                checkRow(terms, NPStrings.get("terms_item_terms"), link: hasTerms ? { [weak self] in self?.privacy?.openTerms() } : nil),
                checkRow(policy, NPStrings.get("terms_item_privacy"), link: hasPolicy ? { [weak self] in self?.privacy?.openPrivacyPolicy() } : nil),
                checkRow(push, NPStrings.get("terms_item_push"), link: nil),
                checkRow(nightPush, NPStrings.get("terms_item_night_push"), link: nil),
            ], rowHeight: 38)
            column.addArrangedSubview(box)
            column.setCustomSpacing(npu(17), after: box)
        } else {
            var rows: [UIView] = []
            if hasTerms { rows.append(linkRow("file", NPStrings.get("terms")) { [weak self] in self?.privacy?.openTerms() }) }
            if hasPolicy { rows.append(linkRow("shield", NPStrings.get("privacy_policy")) { [weak self] in self?.privacy?.openPrivacyPolicy() }) }
            if !rows.isEmpty {
                let box = NPSheetController.listBox(rows, rowHeight: 35)
                column.addArrangedSubview(box)
                column.setCustomSpacing(npu(17), after: box)
            }
        }
        let accept = NPTapView.cta(NPStrings.get("terms_accept"), .primary) { [weak self] in self?.accept() }
        acceptButton = accept
        column.addArrangedSubview(accept)
        column.addArrangedSubview(NPTapView.cta(NPStrings.get("agreement_decline"), .quiet) { [weak self] in self?.confirmDecline() })
        refresh()
    }

    private func linkRow(_ icon: String, _ text: String, open: @escaping () -> Void) -> UIView {
        let label = NPTheme.label(text, size: 12, weight: .bold, color: NPTheme.ink)
        let content = NPSheetController.line([NPIconView(icon, size: 17), label, NPIconView("next", size: 14, color: NPTheme.chevron)])
        return NPTapView(pressed: .clear, onTap: open).fill(content, insets: UIEdgeInsets(top: 0, left: 3, bottom: 0, right: 3))
    }

    private func checkRow(_ check: NPCheckView, _ text: String, bold: Bool = false, link: (() -> Void)?) -> UIView {
        let label = NPTheme.label(text, size: 12, weight: bold ? .bold : .regular, color: NPTheme.ink)
        let toggle = NPTapView(pressed: .clear) { [weak self, weak check] in
            guard let self = self, let check = check else { return }
            self.toggled(check)
        }
        toggle.fill(NPSheetController.line([check, label]), insets: UIEdgeInsets(top: 6, left: bold ? 13 : 3, bottom: 6, right: 3))
        guard let link = link else { return toggle }
        let more = NPTapView(pressed: .clear, onTap: link)
        let chevron = NPIconView("next", size: 14, color: NPTheme.chevron)
        more.addSubview(chevron)
        NSLayoutConstraint.activate([
            more.widthAnchor.constraint(equalToConstant: npu(36)), more.heightAnchor.constraint(greaterThanOrEqualToConstant: npu(30)),
            chevron.centerXAnchor.constraint(equalTo: more.centerXAnchor), chevron.centerYAnchor.constraint(equalTo: more.centerYAnchor),
        ])
        let row = UIStackView(arrangedSubviews: [toggle, more])
        row.axis = .horizontal
        row.alignment = .fill
        return row
    }

    private func toggled(_ check: NPCheckView) {
        check.isChecked.toggle()
        let items = [terms, policy, push, nightPush]
        if check === all {
            items.forEach { $0.isChecked = all.isChecked }
        } else {
            all.isChecked = items.allSatisfy { $0.isChecked }
        }
        refresh()
    }

    private func refresh() {
        if korean { acceptButton?.isEnabled = terms.isChecked && policy.isChecked }
    }

    private func accept() {
        finish(Result(push: push.isChecked, nightPush: nightPush.isChecked))
    }

    private func confirmDecline() {
        Task { [weak self] in
            let picked = await NPDialogs.modal(from: self, title: NPStrings.get("terms_confirm_title"), message: NPStrings.get("terms_confirm_message"),
                                               buttons: [NPDialogs.Button(title: NPStrings.get("exit")), NPDialogs.Button(title: NPStrings.get("agreement_accept"), primary: true)],
                                               useMark: true, dismissable: false)
            guard let self = self else { return }
            if picked == 1 { self.accept() } else if picked == 0 { self.finish(nil) }
        }
    }

    private func finish(_ result: Result?) {
        if finished { return }
        finished = true
        dismiss(animated: true) { [done] in done(result) }
    }
}

/// 登录方式选择：每个渠道一个带标志的按钮，最下面是游客。设计稿没有这一页，按同一套样式做。
final class NPLoginController: NPSheetController {
    private let channels: [String]
    private let done: (String?) -> Void
    private var finished = false

    /// - Parameter channels: 第三方渠道，按显示顺序；游客入口总是加在最后。
    init(channels: [String], done: @escaping (String?) -> Void) {
        self.channels = channels
        self.done = done
        super.init(launch: false)
        onBackdropTap = { [weak self] in self?.finish(nil) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func build() {
        let title = titleLabel(NPStrings.get("login_title"))
        column.addArrangedSubview(title)
        column.setCustomSpacing(npu(16), after: title)
        for type in channels {
            let label = NPTheme.label(NPStrings.loginLabel(type), size: 13, weight: .bold, color: NPTheme.ink)
            let content = NPSheetController.line([NPIconView("logo_" + type.lowercased(), size: 20), label], spacing: 10)
            let holder = UIView()
            content.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(content)
            NSLayoutConstraint.activate([
                content.centerXAnchor.constraint(equalTo: holder.centerXAnchor), content.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                content.leadingAnchor.constraint(greaterThanOrEqualTo: holder.leadingAnchor, constant: npu(12)),
                content.topAnchor.constraint(greaterThanOrEqualTo: holder.topAnchor, constant: npu(4)),
                holder.heightAnchor.constraint(greaterThanOrEqualToConstant: npu(44)),
            ])
            let button = NPTapView(normal: .white, pressed: NPTheme.pressed, radius: 9, border: NPTheme.buttonBorder) { [weak self] in self?.finish(type) }
            button.fill(holder)
            button.isAccessibilityElement = true
            button.accessibilityLabel = NPStrings.loginLabel(type)
            button.accessibilityTraits = .button
            column.addArrangedSubview(button)
            column.setCustomSpacing(npu(8), after: button)
        }
        column.addArrangedSubview(NPTapView.cta(NPStrings.loginLabel(NPAuthType.guest), .quiet) { [weak self] in self?.finish(NPAuthType.guest) })
        if let info = NicePlay.latestSupport, ["LOGIN", "INIT"].contains(info.stage) {
            column.addArrangedSubview(NPTapView.cta(NPStrings.get("support_copy"), .quiet) { _ = NicePlay.copySupportId() })
        }
    }

    private func finish(_ authType: String?) {
        if finished { return }
        finished = true
        dismiss(animated: true) { [done] in done(authType) }
    }
}
