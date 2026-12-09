import AppKit
import ContextSyncCore

@MainActor
final class RecognitionSettingsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let store: SQLiteStore
    private var unknownClients: [UnknownClientRecord] = []
    private var rules: [AgentRule] = []

    private let unknownTable = NSTableView()
    private let unknownScroll = BorderedScrollView()
    private let unknownEmpty = NSTextField(wrappingLabelWithString: "当前没有未识别的客户端")

    private let rulesTable = NSTableView()
    private let rulesScroll = BorderedScrollView()
    private let rulesEmpty = NSTextField(wrappingLabelWithString: "还没有自定义识别规则。\n自定义规则会排在内置规则前生效。")
    private let addRuleButton = NSButton(title: "新建规则…", target: nil, action: nil)
    private let deleteRuleButton = NSButton(title: "删除选中", target: nil, action: nil)

    init(store: SQLiteStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        title = "识别"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let unknownHeader = NSTextField(labelWithString: "未识别客户端（clientInfo.name 未命中规则）")
        unknownHeader.font = .systemFont(ofSize: 13, weight: .semibold)

        unknownTable.addTableColumn(NSTableColumn(identifier: .init("unknown")))
        unknownTable.headerView = nil
        unknownTable.rowHeight = 52
        unknownTable.style = .inset
        unknownTable.selectionHighlightStyle = .none
        unknownTable.dataSource = self
        unknownTable.delegate = self

        unknownScroll.documentView = unknownTable
        unknownScroll.hasVerticalScroller = true
        unknownScroll.borderType = .noBorder
        unknownScroll.wantsLayer = true
        unknownScroll.layer?.cornerRadius = 8
        unknownScroll.layer?.borderWidth = 1
        unknownScroll.translatesAutoresizingMaskIntoConstraints = false
        unknownEmpty.alignment = .center
        unknownEmpty.textColor = .secondaryLabelColor
        unknownEmpty.translatesAutoresizingMaskIntoConstraints = false
        unknownScroll.addSubview(unknownEmpty)

        let rulesHeader = NSTextField(labelWithString: "自定义识别规则（优先于内置规则）")
        rulesHeader.font = .systemFont(ofSize: 13, weight: .semibold)
        addRuleButton.target = self
        addRuleButton.action = #selector(addRuleClicked)
        addRuleButton.bezelStyle = .rounded
        addRuleButton.controlSize = .small
        deleteRuleButton.target = self
        deleteRuleButton.action = #selector(deleteRuleClicked)
        deleteRuleButton.bezelStyle = .rounded
        deleteRuleButton.controlSize = .small
        let rulesBar = NSStackView(views: [rulesHeader, NSView(), addRuleButton, deleteRuleButton])
        rulesBar.alignment = .centerY
        rulesBar.spacing = 8

        rulesTable.addTableColumn(NSTableColumn(identifier: .init("rule")))
        rulesTable.headerView = nil
        rulesTable.rowHeight = 38
        rulesTable.style = .inset
        rulesTable.dataSource = self
        rulesTable.delegate = self

        rulesScroll.documentView = rulesTable
        rulesScroll.hasVerticalScroller = true
        rulesScroll.borderType = .noBorder
        rulesScroll.wantsLayer = true
        rulesScroll.layer?.cornerRadius = 8
        rulesScroll.layer?.borderWidth = 1
        rulesScroll.translatesAutoresizingMaskIntoConstraints = false
        rulesEmpty.alignment = .center
        rulesEmpty.textColor = .secondaryLabelColor
        rulesEmpty.translatesAutoresizingMaskIntoConstraints = false
        rulesScroll.addSubview(rulesEmpty)

        let stack = NSStackView(views: [unknownHeader, unknownScroll, rulesBar, rulesScroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(16, after: unknownScroll)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for item in [unknownScroll, rulesBar, rulesScroll] {
            item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 680),
            container.heightAnchor.constraint(equalToConstant: 460),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            unknownScroll.heightAnchor.constraint(equalToConstant: 165),
            unknownEmpty.centerXAnchor.constraint(equalTo: unknownScroll.centerXAnchor),
            unknownEmpty.centerYAnchor.constraint(equalTo: unknownScroll.centerYAnchor),
            rulesEmpty.centerXAnchor.constraint(equalTo: rulesScroll.centerXAnchor),
            rulesEmpty.centerYAnchor.constraint(equalTo: rulesScroll.centerYAnchor)
        ])
        view = container
        preferredContentSize = NSSize(width: 680, height: 460)

        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: ContextSyncNotifications.unknownClientsDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: ContextSyncNotifications.agentRulesDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: RemoteAgentIcons.didUpdate, object: nil)
        reloadData()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        reloadData()
    }

    @objc private func reloadData() {
        unknownClients = (try? store.listUnknownClients(includeDismissed: false)) ?? []
        rules = store.listAgentRules()
        unknownEmpty.isHidden = !unknownClients.isEmpty
        rulesEmpty.isHidden = !rules.isEmpty
        unknownTable.reloadData()
        rulesTable.reloadData()
        deleteRuleButton.isEnabled = rulesTable.selectedRow >= 0
    }

    @objc private func addRuleClicked() {
        presentNewRuleSheet(prefilledClient: nil)
    }

    @objc private func deleteRuleClicked() {
        let row = rulesTable.selectedRow
        guard row >= 0, row < rules.count else { return }
        let rule = rules[row]
        try? store.removeAgentRule(id: rule.id)
        NotificationCenter.default.post(name: ContextSyncNotifications.agentRulesDidChange, object: nil)
        reloadData()
    }

    @objc private func classifyPopupChanged(_ sender: NSPopUpButton) {
        let row = sender.tag
        guard row >= 0, row < unknownClients.count else { return }
        let selectedIndex = sender.indexOfSelectedItem
        guard selectedIndex > 0, let agent = sender.titleOfSelectedItem else { return }
        let client = unknownClients[row]
        _ = try? store.classifyUnknownClient(client.clientName, as: agent, matchKind: .exact)
        NotificationCenter.default.post(name: ContextSyncNotifications.agentRulesDidChange, object: nil)
        NotificationCenter.default.post(name: ContextSyncNotifications.unknownClientsDidChange, object: nil)
        reloadData()
    }

    @objc private func newRuleForUnknown(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < unknownClients.count else { return }
        presentNewRuleSheet(prefilledClient: unknownClients[row].clientName)
    }

    @objc private func dismissUnknown(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < unknownClients.count else { return }
        try? store.dismissUnknownClient(unknownClients[row].clientName)
        NotificationCenter.default.post(name: ContextSyncNotifications.unknownClientsDidChange, object: nil)
        reloadData()
    }

    func presentNewRuleSheet(prefilledClient: String?) {
        guard let window = view.window else { return }
        let patternField = NSTextField(string: prefilledClient ?? "")
        patternField.placeholderString = "例如: cline-vscode 或 my-agent"
        patternField.widthAnchor.constraint(equalToConstant: 260).isActive = true

        let kindPopup = NSPopUpButton()
        for kind in AgentRule.MatchKind.allCases {
            kindPopup.addItem(withTitle: kind.displayTitle)
        }
        kindPopup.selectItem(at: prefilledClient == nil ? 1 : 0)

        let agentCombo = NSComboBox()
        let known = AgentName.allKnownAgents(customRules: store.customRules())
        agentCombo.addItems(withObjectValues: known)
        agentCombo.stringValue = known.first ?? ""
        agentCombo.placeholderString = "选择已有 Agent 或直接输入新名称"
        agentCombo.widthAnchor.constraint(equalToConstant: 260).isActive = true

        let form = NSGridView(views: [
            [NSTextField(labelWithString: "客户端关键词："), patternField],
            [NSTextField(labelWithString: "匹配方式："), kindPopup],
            [NSTextField(labelWithString: "归类为 Agent："), agentCombo]
        ])
        form.column(at: 0).xPlacement = .trailing
        form.rowSpacing = 10
        form.frame = NSRect(x: 0, y: 0, width: 410, height: 94)

        let alert = NSAlert()
        alert.messageText = "新建识别规则"
        alert.informativeText = "自定义规则会排在内置规则前执行。可直接输入新的 Agent 名称（新建后会自动出现在“同步范围”列表中）。"
        alert.accessoryView = form
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = prefilledClient == nil ? patternField : agentCombo

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let pattern = patternField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let agentName = agentCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = AgentRule.MatchKind.allCases[max(kindPopup.indexOfSelectedItem, 0)]
            guard !pattern.isEmpty, !agentName.isEmpty else {
                DispatchQueue.main.async { self.showRuleError("客户端关键词和目标 Agent 名称不能为空。") }
                return
            }
            if let prefilledClient, !prefilledClient.isEmpty {
                _ = try? self.store.classifyUnknownClient(prefilledClient, as: agentName, matchKind: kind, pattern: pattern)
            } else {
                _ = try? self.store.addAgentRule(agentName: agentName, matchKind: kind, pattern: pattern)
            }
            NotificationCenter.default.post(name: ContextSyncNotifications.agentRulesDidChange, object: nil)
            NotificationCenter.default.post(name: ContextSyncNotifications.unknownClientsDidChange, object: nil)
            self.reloadData()
        }
    }

    private func showRuleError(_ message: String) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法保存规则"
        alert.informativeText = message
        alert.beginSheetModal(for: window)
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === unknownTable ? unknownClients.count : rules.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        tableView === unknownTable ? unknownCell(row) : ruleCell(row)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard (notification.object as? NSTableView) === rulesTable else { return }
        deleteRuleButton.isEnabled = rulesTable.selectedRow >= 0
    }

    private func unknownCell(_ row: Int) -> NSView {
        let record = unknownClients[row]
        let title = NSTextField(labelWithString: "发现新的 Agent：\(record.clientName)")
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        var sub = "最近连接 \(SettingsUI.relativeTime(record.lastSeen)) · 共 \(record.seenCount) 次"
        if let reported = record.lastReportedAgent, !reported.isEmpty {
            sub += " · 自报: \(reported)"
        }
        let subtitle = NSTextField(labelWithString: sub)
        subtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitle.textColor = .secondaryLabelColor
        let textCol = NSStackView(views: [title, subtitle])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 2

        let classifyPopup = NSPopUpButton()
        classifyPopup.controlSize = .small
        classifyPopup.addItem(withTitle: "归类到…")
        for agent in AgentName.allKnownAgents(customRules: rules) {
            classifyPopup.addItem(withTitle: agent)
            classifyPopup.lastItem?.image = AgentStyle.image(for: agent, size: 14)
        }
        classifyPopup.tag = row
        classifyPopup.target = self
        classifyPopup.action = #selector(classifyPopupChanged(_:))

        let newRuleBtn = NSButton(title: "新建规则…", target: self, action: #selector(newRuleForUnknown(_:)))
        newRuleBtn.bezelStyle = .rounded
        newRuleBtn.controlSize = .small
        newRuleBtn.tag = row

        let dismissBtn = NSButton(title: "忽略", target: self, action: #selector(dismissUnknown(_:)))
        dismissBtn.bezelStyle = .rounded
        dismissBtn.controlSize = .small
        dismissBtn.tag = row

        let rowStack = NSStackView(views: [textCol, NSView(), classifyPopup, newRuleBtn, dismissBtn])
        rowStack.alignment = .centerY
        rowStack.spacing = 6
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        let cell = NSTableCellView()
        cell.addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            rowStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            rowStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func ruleCell(_ row: Int) -> NSView {
        let rule = rules[row]
        let icon = NSImageView(image: AgentStyle.image(for: rule.agentName, size: 18) ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 18).isActive = true

        let kindLabel = NSTextField(labelWithString: "[\(rule.matchKind.displayTitle)]")
        kindLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        kindLabel.textColor = .secondaryLabelColor

        let patternLabel = NSTextField(labelWithString: rule.pattern)
        patternLabel.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

        let arrowLabel = NSTextField(labelWithString: "→ \(rule.agentName)")
        arrowLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)

        let stack = NSStackView(views: [icon, kindLabel, patternLabel, NSView(), arrowLabel])
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let cell = NSTableCellView()
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
}
