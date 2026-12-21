import UIKit

/// 只编辑临时副本。导航返回、下滑和外部关闭均视为取消，结束回调只发送一次。
final class NPPreferencesController: UITableViewController {
    private let rows: [(String, WritableKeyPath<NPPrivacyPreferences, Bool>)] = [
        ("data_firebase", \.firebase), ("data_adjust", \.adjust),
        ("data_diagnostics", \.diagnostics), ("data_ops", \.ops)
    ]
    private var value: NPPrivacyPreferences
    private var saved = false
    private var completion: ((NPPrivacyPreferences?) -> Void)?

    init(_ value: NPPrivacyPreferences, completion: @escaping (NPPrivacyPreferences?) -> Void) {
        self.value = value
        self.completion = completion
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = NPStrings.get("data_preferences")
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: NPStrings.get("cancel"), style: .plain,
                                                          target: self, action: #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: NPStrings.get("data_save"), style: .done,
                                                           target: self, action: #selector(save))
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.allowsSelection = false
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "preference")
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "preference", for: indexPath)
        let (label, key) = rows[indexPath.row]
        let title = NPStrings.get(label)
        var content = cell.defaultContentConfiguration()
        content.text = title
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        let toggle = UISwitch()
        toggle.accessibilityLabel = title
        toggle.isOn = value[keyPath: key]
        toggle.tag = indexPath.row
        toggle.addTarget(self, action: #selector(change(_:)), for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }

    @objc private func change(_ sender: UISwitch) {
        value[keyPath: rows[sender.tag].1] = sender.isOn
    }

    @objc private func save() {
        saved = true
        dismiss(animated: true)
    }

    @objc func cancel() {
        saved = false
        dismiss(animated: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || navigationController?.isBeingDismissed == true ||
            navigationController?.presentingViewController == nil else { return }
        let done = completion
        completion = nil
        done?(saved ? value : nil)
    }
}
