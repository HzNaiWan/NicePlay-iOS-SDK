import UIKit

/// 只编辑临时副本。导航返回、下滑和外部关闭均视为取消，结束回调只发送一次。
final class NPPreferencesController: UITableViewController {
    private let rows: [NPDataPurpose]
    private let asking: Bool
    private let blocked: Set<NPDataPurpose>
    private let opsStatus: String
    private var value: NPPrivacyPreferences
    private var saved = false
    struct Selection {
        let value: NPPrivacyPreferences
        let touched: Set<NPDataPurpose>
    }
    private var touched = Set<NPDataPurpose>()
    private var completion: ((Selection?) -> Void)?

    init(_ value: NPPrivacyPreferences, asked: Set<NPDataPurpose>? = nil, blocked: Set<NPDataPurpose> = [],
         opsStatus: String = "", completion: @escaping (Selection?) -> Void) {
        self.rows = NPDataPurpose.allCases.filter { asked?.contains($0) ?? true }
        self.asking = asked != nil
        self.blocked = blocked
        self.opsStatus = opsStatus
        self.value = value
        self.completion = completion
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = NPStrings.get("data_preferences")
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: NPStrings.get(asking ? "data_decline" : "cancel"),
                                                          style: .plain, target: self,
                                                          action: asking ? #selector(decline) : #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: NPStrings.get("data_save"), style: .done,
                                                           target: self, action: #selector(save))
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.allowsSelection = false
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "preference")
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        var notes: [String] = []
        if asking { notes.append(NPStrings.get("data_ask")) }
        switch opsStatus {
        case "grant_pending": notes.append(NPStrings.get("data_pending"))
        case "revoke_pending": notes.append(NPStrings.get("data_withdrawal"))
        case "incompatible": notes.append(NPStrings.get("data_incompatible"))
        case "reconfirmation_required": notes.append(NPStrings.get("data_reconfirm"))
        default: break
        }
        if !blocked.isEmpty || opsStatus == "disabled" {
            notes.append(NPStrings.get("data_paused"))
        }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "preference", for: indexPath)
        let key = rows[indexPath.row]
        let title: String
        switch key {
        case .firebase: title = NPStrings.get("data_firebase")
        case .adjust: title = NPStrings.get("data_adjust")
        case .diagnostics: title = NPStrings.get("data_diagnostics")
        case .ops: title = NPStrings.get("data_ops")
        }
        var content = cell.defaultContentConfiguration()
        content.text = title
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        let toggle = UISwitch()
        toggle.accessibilityLabel = title
        toggle.isOn = value[key]
        toggle.isEnabled = !blocked.contains(key) || toggle.isOn
        toggle.tag = indexPath.row
        toggle.addTarget(self, action: #selector(change(_:)), for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }

    @objc private func change(_ sender: UISwitch) {
        let key = rows[sender.tag]
        touched.insert(key)
        value[key] = sender.isOn
        if blocked.contains(key) { sender.isEnabled = sender.isOn }
    }

    @objc private func decline() {
        for key in rows { value[key] = false }
        save()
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
        done?(saved ? Selection(value: value, touched: touched) : nil)
    }
}
