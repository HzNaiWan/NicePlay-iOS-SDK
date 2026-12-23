import UIKit

/// Summary and individual choices share a single presentation. Nothing is saved while editing.
final class NPPreferencesController: NPOverlayController {
    struct Selection {
        let value: NPPrivacyPreferences
        let touched: Set<NPDataPurpose>
    }

    private let rows: [NPDataPurpose]
    private let asking: Bool
    private let blocked: Set<NPDataPurpose>
    private let opsStatus: String
    private let region: String?
    private var value: NPPrivacyPreferences
    private var touched = Set<NPDataPurpose>()
    private var completion: ((Selection?) -> Void)?
    private var submitted: Selection?
    private var finishing = false
    private let stack = UIStackView()
    private let scroll = UIScrollView()

    init(_ initial: NPPrivacyPreferences, asked: Set<NPDataPurpose>? = nil, blocked: Set<NPDataPurpose> = [],
         opsStatus: String = "", region: String?, completion: @escaping (Selection?) -> Void) {
        self.rows = NPDataPurpose.allCases.filter { field in
            asked.map { $0.contains(field) && !blocked.contains(field) } ?? true
        }
        self.asking = asked != nil
        self.blocked = blocked
        self.opsStatus = opsStatus
        self.region = region
        self.value = initial
        self.completion = completion
        super.init()
        if asking { for field in rows { value[field] = false } }
        onBackdropTap = { [weak self] in self?.cancel() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func text(_ key: String) -> String { NPStrings.preference(key, region: region) }
    private func fieldText(_ field: NPDataPurpose) -> String { text("data_" + field.rawValue) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityViewIsModal = true
        let direction: UISemanticContentAttribute = NPLanguage.privacyLanguage(region) == "ar" ? .forceRightToLeft : .forceLeftToRight
        view.semanticContentAttribute = direction
        scroll.semanticContentAttribute = direction
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        view.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = npu(10)
        stack.semanticContentAttribute = direction
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = .init(top: npu(20), leading: npu(17), bottom: npu(17), trailing: npu(17))
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.backgroundColor = NPTheme.paper
        stack.layer.cornerRadius = npu(17)
        stack.clipsToBounds = true
        scroll.addSubview(stack)
        let stripe = NPShapeView(NPTheme.stripe)
        stack.addSubview(stripe)
        let safe = view.safeAreaLayoutGuide
        let width = scroll.widthAnchor.constraint(equalToConstant: npu(326))
        width.priority = .defaultHigh
        let height = scroll.heightAnchor.constraint(equalTo: stack.heightAnchor)
        height.priority = .defaultLow
        NSLayoutConstraint.activate([
            width, height,
            scroll.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -24),
            scroll.heightAnchor.constraint(lessThanOrEqualTo: safe.heightAnchor, constant: -24),
            scroll.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            scroll.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stripe.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            stripe.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            stripe.topAnchor.constraint(equalTo: stack.topAnchor),
            stripe.heightAnchor.constraint(equalToConstant: npu(5))
        ])
        render(summary: asking)
    }

    private func render(summary: Bool) {
        for child in stack.arrangedSubviews { child.removeFromSuperview() }
        let logo = NPTheme.label(NPTheme.brand, size: 13, weight: .heavy, color: NPTheme.ink, kern: 0.13)
        let brand = UIStackView(arrangedSubviews: [NPShapeView(NPTheme.mark).sized(33, 17), logo])
        brand.semanticContentAttribute = .forceLeftToRight
        brand.spacing = npu(8)
        brand.alignment = .center
        let holder = UIView()
        holder.addSubview(brand)
        brand.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            brand.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            brand.topAnchor.constraint(equalTo: holder.topAnchor),
            brand.bottomAnchor.constraint(equalTo: holder.bottomAnchor)
        ])
        stack.addArrangedSubview(holder)
        let title = NPTheme.label(text(asking && !summary ? "data_manage" : "data_preferences"),
                                  size: 18, weight: .bold, color: NPTheme.ink)
        title.textAlignment = .center
        title.accessibilityTraits = .header
        stack.addArrangedSubview(title)
        let alignment: NSTextAlignment = stack.semanticContentAttribute == .forceRightToLeft ? .right : .left
        func note(_ key: String) {
            let label = NPTheme.label(text(key), size: 13, color: NPTheme.muted)
            label.textAlignment = alignment
            stack.addArrangedSubview(label)
        }
        if asking {
            if summary && rows.count == NPDataPurpose.allCases.count {
                let prompt = NPTheme.label(text("data_ask"), size: 14, color: NPTheme.ink)
                prompt.textAlignment = alignment
                stack.addArrangedSubview(prompt)
            }
            note("data_note")
        } else {
            switch opsStatus {
            case "grant_pending": note("data_pending")
            case "revoke_pending": note("data_withdrawal")
            case "incompatible": note("data_incompatible")
            case "reconfirmation_required": note("data_reconfirm")
            default: if !blocked.isEmpty || opsStatus == "disabled" { note("data_paused") }
            }
        }
        if summary { addDetailsLink() } else { addOptions() }
        let actions = UIStackView()
        actions.spacing = npu(9)
        actions.distribution = .fillEqually
        actions.semanticContentAttribute = stack.semanticContentAttribute
        func action(_ key: String, primary: Bool = true, _ work: @escaping (NPPreferencesController) -> Void) {
            let button = NPTapView.cta(text(key), primary ? .primary : .secondary) { [weak self] in
                guard let self, !self.finishing else { return }
                work(self)
            }
            button.accessibilityIdentifier = "niceplay.privacy." + key
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: npu(46)).isActive = true
            actions.addArrangedSubview(button)
        }
        if summary {
            action("data_decline") { $0.finish(all: false) }
            action("data_allow") { $0.finish(all: true) }
        } else {
            action("cancel", primary: false) { page in
                if page.asking { page.render(summary: true) } else { page.cancel() }
            }
            action("data_save") { $0.finish(all: nil) }
        }
        stack.addArrangedSubview(actions)
        scroll.setContentOffset(.zero, animated: false)
        UIAccessibility.post(notification: .screenChanged, argument: title)
    }

    private func addDetailsLink() {
        let title = text("data_manage")
        let detail = rows.count == NPDataPurpose.allCases.count ? text("data_purposes") :
            rows.map(fieldText).joined(separator: "\n")
        let button = NPTapView(normal: .white, radius: 10, border: NPTheme.line) { [weak self] in
            self?.render(summary: false)
        }
        let blue = UIColor(np: 0x076EBC)
        let lines = UIStackView(arrangedSubviews: [
            NPTheme.label(title, size: 13, weight: .semibold, color: blue),
            NPTheme.label(detail, size: 12, color: NPTheme.muted)
        ])
        lines.axis = .vertical
        lines.spacing = npu(3)
        let rtl = stack.semanticContentAttribute == .forceRightToLeft
        for case let label as UILabel in lines.arrangedSubviews {
            label.textAlignment = rtl ? .right : .left
        }
        let arrow = UIImageView(image: UIImage(systemName: rtl ? "chevron.left" : "chevron.right"))
        arrow.tintColor = blue
        arrow.setContentHuggingPriority(.required, for: .horizontal)
        arrow.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [lines, arrow])
        row.semanticContentAttribute = stack.semanticContentAttribute
        row.spacing = npu(8)
        row.alignment = .center
        button.fill(row, insets: .init(top: 10, left: 12, bottom: 10, right: 12))
        button.isAccessibilityElement = true
        button.accessibilityLabel = title + ". " + detail
        button.accessibilityIdentifier = "niceplay.privacy.data_manage"
        button.accessibilityTraits = .button
        stack.addArrangedSubview(button)
    }

    private func addOptions() {
        let group = UIStackView()
        group.axis = .vertical
        group.backgroundColor = .white
        group.layer.cornerRadius = npu(10)
        group.isLayoutMarginsRelativeArrangement = true
        group.directionalLayoutMargins = .init(top: 4, leading: 10, bottom: 4, trailing: 10)
        for (index, field) in rows.enumerated() {
            let toggle = UISwitch()
            toggle.isOn = value[field]
            toggle.isEnabled = !blocked.contains(field) || toggle.isOn
            toggle.accessibilityIdentifier = "niceplay.privacy." + field.rawValue
            toggle.accessibilityLabel = fieldText(field)
            toggle.tag = index
            toggle.addTarget(self, action: #selector(change(_:)), for: .valueChanged)
            // Keep the full system control inside its row even for long translations.
            toggle.setContentCompressionResistancePriority(.required, for: .horizontal)
            toggle.setContentHuggingPriority(.required, for: .horizontal)
            let label = NPTheme.label(fieldText(field), size: 13, color: NPTheme.ink)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            label.textAlignment = stack.semanticContentAttribute == .forceRightToLeft ? .right : .left
            label.isAccessibilityElement = false
            let row = UIStackView(arrangedSubviews: [label, toggle])
            row.semanticContentAttribute = stack.semanticContentAttribute
            row.alignment = .center
            row.spacing = npu(8)
            row.isLayoutMarginsRelativeArrangement = true
            row.directionalLayoutMargins = .init(top: 6, leading: 0, bottom: 6, trailing: 0)
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: npu(46)).isActive = true
            group.addArrangedSubview(row)
        }
        stack.addArrangedSubview(group)
    }

    @objc private func change(_ sender: UISwitch) {
        let key = rows[sender.tag]
        touched.insert(key)
        value[key] = sender.isOn
        if blocked.contains(key) { sender.isEnabled = sender.isOn }
    }

    private func finish(all: Bool?) {
        guard !finishing else { return }
        if let all { for field in rows { value[field] = all } }
        submitted = Selection(value: value, touched: touched)
        finishing = true
        dismiss(animated: true)
    }

    func cancel() {
        submitted = nil
        guard !finishing else { return }
        finishing = true
        dismiss(animated: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        let done = completion
        completion = nil
        done?(submitted)
    }
}
