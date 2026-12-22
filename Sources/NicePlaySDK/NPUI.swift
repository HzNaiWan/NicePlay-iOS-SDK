import UIKit

/// NICEPLAY 界面设计稿里的颜色、图形和基础控件。设计稿是一份 HTML（没有位图），
/// 这里把它的参数原样搬过来：1px = 1pt。Android 端对应的是 `NpUi.kt`。
@MainActor
enum NPTheme {
    static let brand = "NICEPLAY"
    static let brandSub = "奈玩网络"

    static let ink = UIColor(np: 0x17233F)
    static let pink = UIColor(np: 0xF0449A)
    static let deepBlue = UIColor(np: 0x0A28BC)
    static let blue = UIColor(np: 0x008EF1)
    static let green = UIColor(np: 0x49B96C)
    static let yellow = UIColor(np: 0xFFCF32)
    static let paper = UIColor(np: 0xF7F6F2)
    static let line = UIColor(np: 0xE8E7E2)
    static let muted = UIColor(np: 0x565D6E)
    static let shade = UIColor(np: 0x17233F, alpha: 0.73)
    static let onDark = UIColor(np: 0xE1E5ED)
    static let danger = UIColor(np: 0x9B3777)
    static let chevron = UIColor(np: 0x71768A)
    static let buttonText = ink
    static let buttonBorder = UIColor(np: 0xD9DCE4)
    static let pressed = UIColor(np: 0xF4F4F7)

    /// 内容区的最大宽度：横屏和 iPad 上不把手机稿拉得很宽。
    /// 设计稿的画面宽 340。手机比它宽，所以所有尺寸和字号按屏幕短边等比放大，最多放大到 1.25 倍，观感和设计稿的比例一致。
    static let scale: CGFloat = {
        let bounds = UIScreen.main.bounds
        return min(max(min(bounds.width, bounds.height) / 340, 1), 1.25)
    }()

    static var maxContentWidth: CGFloat { 440 * scale }

    typealias Shape = (color: UIColor, points: [CGFloat])

    /// 五色折纸标志，坐标是设计稿里的百分比。
    static let mark: [Shape] = [
        (pink, [0, 38.24, 6.25, 30.96, 33.44, 61.76, 0, 100]),
        (deepBlue, [6.25, 30.96, 33.48, 0, 33.48, 61.79]),
        (blue, [33.44, 0, 66.61, 38.24, 66.61, 100, 33.44, 61.76]),
        (green, [66.56, 38.24, 93.65, 69.04, 66.56, 100]),
        (yellow, [66.56, 38.24, 100, 0, 100, 61.76, 93.59, 69.04]),
    ]

    /// 弹窗顶部的五色条。
    static let stripe: [Shape] = [
        (pink, [0, 0, 15.5, 0, 14.5, 100, 0, 100]),
        (deepBlue, [15.5, 0, 34.5, 0, 33.5, 100, 14.5, 100]),
        (blue, [34.5, 0, 65.5, 0, 64.5, 100, 33.5, 100]),
        (green, [65.5, 0, 79.5, 0, 78.5, 100, 64.5, 100]),
        (yellow, [79.5, 0, 100, 0, 100, 100, 78.5, 100]),
    ]

    /// 底部弹层左上角的三色小标签。
    static let tab: [Shape] = [
        (pink, [7, 0, 31, 0, 27, 100, 0, 100]),
        (deepBlue, [31, 0, 58, 0, 54, 100, 27, 100]),
        (blue, [58, 0, 100, 0, 93, 100, 54, 100]),
    ]

    /// 账号卡片右侧的折角。已绑定时下面两块换成绿和黄。
    static func fold(linked: Bool) -> [Shape] {
        [
            (deepBlue, [70, 0, 100, 0, 100, 57]),
            (linked ? green : blue, [100, 51, 100, 100, 77, 100]),
            (linked ? yellow : pink, [100, 67, 100, 100, 85, 100]),
        ]
    }

    static func diamond(_ color: UIColor) -> [Shape] { [(color, [50, 0, 100, 50, 50, 100, 0, 50])] }

    static func fill(_ shapes: [Shape], in rect: CGRect, context: CGContext) {
        for shape in shapes {
            context.beginPath()
            var index = 0
            while index + 1 < shape.points.count {
                let point = CGPoint(x: rect.minX + rect.width * shape.points[index] / 100, y: rect.minY + rect.height * shape.points[index + 1] / 100)
                if index == 0 { context.move(to: point) } else { context.addLine(to: point) }
                index += 2
            }
            context.closePath()
            context.setFillColor(shape.color.cgColor)
            context.fillPath()
        }
    }

    /// `size` 是设计稿里的字号，这里会按 `scale` 放大。
    static func label(_ text: String, size designSize: CGFloat, weight: UIFont.Weight = .regular, color: UIColor, lines: Int = 0, lineHeight: CGFloat = 0, kern: CGFloat = 0) -> UILabel {
        let size = designSize * scale
        let label = UILabel()
        label.numberOfLines = lines
        label.textColor = color
        label.font = .systemFont(ofSize: size, weight: weight)
        if lineHeight > 0 || kern != 0 {
            let style = NSMutableParagraphStyle()
            if lineHeight > 0 {
                style.minimumLineHeight = size * lineHeight
                style.maximumLineHeight = size * lineHeight
            }
            style.lineBreakMode = .byWordWrapping
            label.attributedText = NSAttributedString(string: text, attributes: [.paragraphStyle: style, .kern: size * kern, .font: label.font as Any, .foregroundColor: color])
        } else {
            label.text = text
        }
        return label
    }
}

/// 把设计稿里的尺寸换成屏幕上的尺寸。
@MainActor
func npu(_ value: CGFloat) -> CGFloat { value * NPTheme.scale }

extension UIColor {
    convenience init(np hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// 按百分比坐标画若干个纯色多边形，随控件大小拉伸。
final class NPShapeView: UIView {
    private let shapes: [NPTheme.Shape]

    init(_ shapes: [NPTheme.Shape]) {
        self.shapes = shapes
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        NPTheme.fill(shapes, in: bounds, context: context)
    }

    func sized(_ width: CGFloat, _ height: CGFloat) -> NPShapeView {
        widthAnchor.constraint(equalToConstant: npu(width)).isActive = true
        heightAnchor.constraint(equalToConstant: npu(height)).isActive = true
        return self
    }
}

/// 设计稿里的线条图标和登录渠道标志，数据在 `NPIconData`（和 Android 的矢量图同源）。
final class NPIconView: UIView {
    private let name: String
    private let color: UIColor

    init(_ name: String, size: CGFloat, color: UIColor = NPTheme.ink) {
        self.name = name
        self.color = color
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: npu(size)).isActive = true
        heightAnchor.constraint(equalToConstant: npu(size)).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), let layers = NPIconData.all[name] else { return }
        let scale = bounds.width / 24
        if NPIconData.mirrored.contains(name) && effectiveUserInterfaceLayoutDirection == .rightToLeft {
            context.translateBy(x: bounds.width, y: 0)
            context.scaleBy(x: -1, y: 1)
        }
        context.scaleBy(x: scale, y: scale)
        for layer in layers {
            context.beginPath()
            let values = layer.path
            var index = 0
            while index < values.count {
                switch Int(values[index]) {
                case 0:
                    context.move(to: CGPoint(x: values[index + 1], y: values[index + 2]))
                    index += 3
                case 1:
                    context.addLine(to: CGPoint(x: values[index + 1], y: values[index + 2]))
                    index += 3
                case 2:
                    context.addCurve(to: CGPoint(x: values[index + 5], y: values[index + 6]),
                                     control1: CGPoint(x: values[index + 1], y: values[index + 2]),
                                     control2: CGPoint(x: values[index + 3], y: values[index + 4]))
                    index += 7
                default:
                    context.closePath()
                    index += 1
                }
            }
            if let fill = layer.fill {
                context.setFillColor(UIColor(np: fill).cgColor)
                context.fillPath()
            } else {
                context.setStrokeColor(color.cgColor)
                context.setLineWidth(1.65)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.strokePath()
            }
        }
    }
}

/// 可以点的容器：按下时换底色，点击时调用 `onTap`。里面放的图标和文字都不接收触摸。
final class NPTapView: UIControl {
    var onTap: (() -> Void)?
    private let normal: UIColor
    private let pressed: UIColor

    init(normal: UIColor = .clear, pressed: UIColor = NPTheme.pressed, radius: CGFloat = 0, border: UIColor? = nil, onTap: (() -> Void)? = nil) {
        self.normal = normal
        self.pressed = pressed
        self.onTap = onTap
        super.init(frame: .zero)
        backgroundColor = normal
        layer.cornerRadius = npu(radius)
        if let border = border {
            layer.borderWidth = 1
            layer.borderColor = border.cgColor
        }
        translatesAutoresizingMaskIntoConstraints = false
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? pressed : normal }
    }

    override var isEnabled: Bool {
        didSet { alpha = isEnabled ? 1 : 0.4 }
    }

    @objc private func tapped() { onTap?() }

    /// 把内容铺进来。`content` 不再接收触摸，整块区域都算点在这个控件上。
    @discardableResult
    func fill(_ content: UIView, insets: UIEdgeInsets = .zero) -> NPTapView {
        content.isUserInteractionEnabled = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: npu(insets.top)),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -npu(insets.bottom)),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: npu(insets.left)),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -npu(insets.right)),
        ])
        return self
    }

    enum Style {
        case primary, secondary, quiet
    }

    /// 设计稿里的按钮：黄色主按钮、白底描边的次按钮、只有文字的弱按钮。
    static func cta(_ title: String, _ style: Style, onTap: @escaping () -> Void) -> NPTapView {
        let button: NPTapView
        switch style {
        case .primary: button = NPTapView(normal: NPTheme.yellow, pressed: UIColor(np: 0xF1C533), radius: 9, onTap: onTap)
        case .secondary: button = NPTapView(normal: .white, pressed: NPTheme.pressed, radius: 9, border: NPTheme.buttonBorder, onTap: onTap)
        case .quiet: button = NPTapView(normal: .clear, pressed: NPTheme.pressed, radius: 9, onTap: onTap)
        }
        let label = style == .quiet
            ? NPTheme.label(title, size: 12, color: NPTheme.muted, lines: 2)
            : NPTheme.label(title, size: 13, weight: .bold, color: NPTheme.buttonText, lines: 2)
        label.textAlignment = .center
        button.fill(label, insets: UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 10))
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: npu(42)).isActive = true
        button.accessibilityLabel = title
        button.accessibilityTraits = .button
        button.isAccessibilityElement = true
        return button
    }
}

/// 设计稿里的深色提示条，显示在屏幕底部，过一会儿自己消失。加在窗口上，不挡后面要弹的界面。
@MainActor
enum NPToast {
    private static weak var current: UIView?

    static func showSupport(_ id: String, message: String? = nil) {
        let text = [message, NPStrings.get("support_id", id), NPStrings.get("support_copy")].compactMap { $0 }
        show(text.joined(separator: "\n"), seconds: 6, supportId: id)
    }

    static func show(_ text: String, seconds: Double = 2.2, supportId: String? = nil) {
        guard let window = NPDialogs.topViewController()?.view.window else { return }
        current?.removeFromSuperview()
        let label = NPTheme.label(text, size: 12, color: .white)
        label.textAlignment = .center
        label.numberOfLines = 0
        let box = UIControl()
        box.backgroundColor = NPTheme.ink
        box.layer.cornerRadius = npu(8)
        box.layer.shadowColor = UIColor.black.cgColor
        box.layer.shadowOpacity = 0.2
        box.layer.shadowRadius = 6
        box.layer.shadowOffset = CGSize(width: 0, height: 4)
        box.isUserInteractionEnabled = supportId != nil
        if let supportId {
            box.isAccessibilityElement = true
            box.accessibilityLabel = text
            box.accessibilityTraits = .button
            box.addAction(UIAction { _ in
                guard NicePlay.latestSupport?.traceId == supportId else { return }
                _ = NicePlay.copySupportId()
            }, for: .touchUpInside)
        }
        box.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        window.addSubview(box)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: npu(9)), label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: npu(-9)),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: npu(12)), label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: npu(-12)),
            box.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            box.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: npu(-21)),
            box.widthAnchor.constraint(lessThanOrEqualTo: window.widthAnchor, multiplier: 0.88),
        ])
        current = box
        box.alpha = 0
        UIView.animate(withDuration: 0.15) { box.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak box] in
            UIView.animate(withDuration: 0.2, animations: { box?.alpha = 0 }, completion: { _ in box?.removeFromSuperview() })
        }
    }
}
