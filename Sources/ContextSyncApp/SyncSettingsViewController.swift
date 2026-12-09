import AppKit
import ContextSyncCore

@MainActor
final class SyncSettingsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private struct ScopeItem { let id: String; let title: String; let subtitle: String }

    private let policyStore: SyncPolicyStore
    private let store: SQLiteStore
    private var agents: [String] = []
    private var selectedAgent = AgentName.builtInKnown[0]
    private var items: [ScopeItem] = []

    private let agentTable = NSTableView()
    private let agentIcon = NSImageView()
    private let agentTitle = NSTextField(labelWithString: "")
    private let syncSwitch = NSSwitch()
    private let scopePopup = NSPopUpButton()
    private let scopeHint = NSTextField(wrappingLabelWithString: "")
    private let itemTable = NSTableView()
    private let itemScroll = BorderedScrollView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")

    private static let scopeTitles: [(AgentSyncPolicy.Scope, String)] = [
        (.all, "全部项目"),
        (.projects, "选定的项目"),
        (.sessions, "选定的会话")
    ]

    init(policyStore: SyncPolicyStore, store: SQLiteStore) {
        self.policyStore = policyStore
        self.store = store
        self.agents = AgentName.allKnownAgents(customRules: store.customRules())
        super.init(nibName: nil, bundle: nil)
        title = "同步范围"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let agentColumn = NSTableColumn(identifier: .init("agent"))
        agentTable.addTableColumn(agentColumn)
        agentTable.headerView = nil
        agentTable.style = .sourceList
        agentTable.rowHeight = 40
        agentTable.dataSource = self
        agentTable.delegate = self
        agentTable.focusRingType = .none
        let agentScroll = NSScrollView()
        agentScroll.documentView = agentTable
        agentScroll.drawsBackground = false
        agentScroll.hasVerticalScroller = true
        agentScroll.autohidesScrollers = true
        agentScroll.translatesAutoresizingMaskIntoConstraints = false

        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(agentScroll)

        agentIcon.translatesAutoresizingMaskIntoConstraints = false
        agentTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        let header = NSStackView(views: [agentIcon, agentTitle]); header.spacing = 8

        syncSwitch.target = self; syncSwitch.action = #selector(policyChanged)
        let switchLabel = NSTextField(labelWithString: "同步到 Cloudflare")
        let switchRow = NSStackView(views: [switchLabel, NSView(), syncSwitch])
        switchRow.distribution = .fill
        let switchHint = SettingsUI.secondaryLabel("关闭时，该 Agent 的上下文只保存在这台 Mac；其它 Agent 仍可在本机读取。", maxWidth: 420)

        scopePopup.addItems(withTitles: Self.scopeTitles.map(\.1))
        scopePopup.target = self; scopePopup.action = #selector(policyChanged)
        let scopeRow = NSStackView(views: [NSTextField(labelWithString: "范围"), NSView(), scopePopup])
        scopeHint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        scopeHint.textColor = .secondaryLabelColor

        let itemColumn = NSTableColumn(identifier: .init("item"))
        itemTable.addTableColumn(itemColumn)
        itemTable.headerView = nil
        itemTable.rowHeight = 38
        itemTable.style = .inset
        itemTable.usesAlternatingRowBackgroundColors = false
        itemTable.selectionHighlightStyle = .none
        itemTable.dataSource = self
        itemTable.delegate = self
        itemScroll.documentView = itemTable
        itemScroll.hasVerticalScroller = true
        itemScroll.borderType = .noBorder
        itemScroll.wantsLayer = true
        itemScroll.layer?.cornerRadius = 8
        itemScroll.layer?.borderWidth = 1
        itemScroll.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        itemScroll.addSubview(emptyLabel)

        let card = NSStackView(views: [switchRow, switchHint, SettingsUI.separator(), scopeRow, scopeHint])
        card.orientation = .vertical; card.alignment = .leading; card.spacing = 10
        for row in [switchRow, scopeRow] { row.widthAnchor.constraint(equalTo: card.widthAnchor).isActive = true }

        let detail = NSStackView(views: [header, card, itemScroll])
        detail.orientation = .vertical; detail.alignment = .leading; detail.spacing = 16
        detail.setCustomSpacing(20, after: header)
        detail.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalTo: detail.widthAnchor).isActive = true
        itemScroll.widthAnchor.constraint(equalTo: detail.widthAnchor).isActive = true

        let container = NSView()
        container.addSubview(sidebar)
        container.addSubview(detail)
        let divider = NSBox(); divider.boxType = .separator; divider.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(divider)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 680),
            container.heightAnchor.constraint(equalToConstant: 440),
            sidebar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: container.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 190),
            agentScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            agentScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            agentScroll.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 10),
            agentScroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: container.topAnchor),
            divider.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            detail.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 24),
            detail.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            detail.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            detail.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            agentIcon.widthAnchor.constraint(equalToConstant: 28),
            agentIcon.heightAnchor.constraint(equalToConstant: 28),
            emptyLabel.centerXAnchor.constraint(equalTo: itemScroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: itemScroll.centerYAnchor),
            emptyLabel.widthAnchor.constraint(equalTo: itemScroll.widthAnchor, constant: -48)
        ])
        view = container
        preferredContentSize = NSSize(width: 680, height: 440)
        NotificationCenter.default.addObserver(self, selector: #selector(agentIconsUpdated), name: RemoteAgentIcons.didUpdate, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(localDataChanged), name: ContextSyncNotifications.localDataDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(agentRulesChanged), name: ContextSyncNotifications.agentRulesDidChange, object: nil)
        reloadAgentList()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        reloadAgentList()
    }

    private func reloadAgentList() {
        agents = AgentName.allKnownAgents(customRules: store.customRules())
        if !agents.contains(selectedAgent), let first = agents.first {
            selectedAgent = first
        }
        agentTable.reloadData()
        if let row = agents.firstIndex(of: selectedAgent) {
            agentTable.selectRowIndexes([row], byExtendingSelection: false)
        }
        showAgent(selectedAgent)
    }

    private func showAgent(_ agent: String) {
        selectedAgent = agent
        let policy = policyStore.policy(for: agent)
        agentIcon.image = AgentStyle.image(for: agent, size: 28)
        agentTitle.stringValue = agent
        syncSwitch.state = policy.enabled ? .on : .off
        scopePopup.selectItem(at: Self.scopeTitles.firstIndex(where: { $0.0 == policy.scope }) ?? 0)
        reloadItems(policy: policy)
    }

    private func reloadItems(policy: AgentSyncPolicy) {
        scopePopup.isEnabled = policy.enabled
        let projects = (try? store.listProjects()) ?? []
        let projectTitles = Dictionary(projects.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let customRules = store.customRules()

        switch policy.scope {
        case .all:
            items = []
            scopeHint.stringValue = policy.enabled ? "将同步 \(selectedAgent) 在所有项目中的上下文。" : "开启同步后可选择范围。"
            itemScroll.isHidden = true
        case .projects:
            items = projects.map { ScopeItem(id: $0.id, title: $0.title, subtitle: "\($0.remote ?? $0.path ?? $0.id) · \(SettingsUI.relativeTime($0.lastActivity))") }
            for id in policy.projectIDs.sorted() where !items.contains(where: { $0.id == id }) {
                items.append(ScopeItem(id: id, title: id, subtitle: "本机暂无该项目的记录"))
            }
            scopeHint.stringValue = "只同步勾选项目中的上下文。项目会在 Agent 第一次调用 sync_pull 或 sync_push 后出现。"
            emptyLabel.stringValue = "还没有项目。\n在项目中让 Agent 调用 sync_pull 后会出现在这里。"
            itemScroll.isHidden = false
        case .sessions:
            let sessions = ((try? store.listSessions()) ?? []).filter {
                (AgentName.canonical($0.agent, customRules: customRules) ?? $0.agent) == selectedAgent
            }
            items = sessions.map { session in
                let project = projectTitles[session.projectID] ?? session.projectID
                let kind = session.isMainThread ? "主会话" : "子会话"
                return ScopeItem(id: session.id, title: "\(project) · \(kind)", subtitle: "\(session.id.prefix(12)) · \(SettingsUI.relativeTime(session.lastSeen))")
            }
            for id in policy.sessionIDs.sorted() where !items.contains(where: { $0.id == id }) {
                items.append(ScopeItem(id: id, title: String(id.prefix(12)), subtitle: "本机暂无该会话的记录"))
            }
            scopeHint.stringValue = "只同步勾选会话中的上下文。会话由 Agent 调用 session_register 或带 session_id 的 sync_push 时创建。"
            emptyLabel.stringValue = "\(selectedAgent) 还没有登记过会话。"
            itemScroll.isHidden = false
        }
        itemScroll.alphaValue = policy.enabled ? 1 : 0.5
        emptyLabel.isHidden = !items.isEmpty
        itemTable.reloadData()
    }

    @objc private func localDataChanged() {
        guard isViewLoaded, view.window?.isVisible == true else { return }
        reloadItems(policy: policyStore.policy(for: selectedAgent))
    }

    @objc private func agentRulesChanged() {
        guard isViewLoaded else { return }
        reloadAgentList()
    }

    @objc private func agentIconsUpdated() {
        AgentStyle.invalidateRemoteIcons()
        let selected = agentTable.selectedRowIndexes
        agentTable.reloadData()
        agentTable.selectRowIndexes(selected, byExtendingSelection: false)
        agentIcon.image = AgentStyle.image(for: selectedAgent, size: 28)
    }

    @objc private func policyChanged() {
        var policy = policyStore.policy(for: selectedAgent)
        policy.enabled = syncSwitch.state == .on
        policy.scope = Self.scopeTitles[max(scopePopup.indexOfSelectedItem, 0)].0
        policyStore.set(policy, for: selectedAgent)
        reloadItems(policy: policy)
        if let index = agents.firstIndex(of: selectedAgent) {
            agentTable.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: [0])
        }
    }

    @objc private func itemToggled(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < items.count else { return }
        var policy = policyStore.policy(for: selectedAgent)
        let id = items[sender.tag].id
        let checked = sender.state == .on
        switch policy.scope {
        case .projects: if checked { policy.projectIDs.insert(id) } else { policy.projectIDs.remove(id) }
        case .sessions: if checked { policy.sessionIDs.insert(id) } else { policy.sessionIDs.remove(id) }
        case .all: return
        }
        policyStore.set(policy, for: selectedAgent)
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === agentTable ? agents.count : items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        tableView === agentTable ? agentCell(row) : itemCell(row)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        tableView === agentTable
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard (notification.object as? NSTableView) === agentTable, agentTable.selectedRow >= 0 else { return }
        showAgent(agents[agentTable.selectedRow])
    }

    private func agentCell(_ row: Int) -> NSView {
        let agent = agents[row]
        let enabled = policyStore.policy(for: agent).enabled
        let icon = NSImageView(image: AgentStyle.image(for: agent, size: 24) ?? NSImage())
        let name = NSTextField(labelWithString: agent)
        let state = NSTextField(labelWithString: enabled ? "云同步已开启" : "仅本机")
        state.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        state.textColor = .secondaryLabelColor
        let text = NSStackView(views: [name, state]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        let stack = NSStackView(views: [icon, text]); stack.spacing = 8; stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let cell = NSTableCellView()
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func itemCell(_ row: Int) -> NSView {
        let item = items[row]
        let policy = policyStore.policy(for: selectedAgent)
        let checked = policy.scope == .projects ? policy.projectIDs.contains(item.id) : policy.sessionIDs.contains(item.id)
        let checkbox = NSButton(checkboxWithTitle: item.title, target: self, action: #selector(itemToggled(_:)))
        checkbox.state = checked ? .on : .off
        checkbox.tag = row
        checkbox.isEnabled = policy.enabled
        checkbox.lineBreakMode = .byTruncatingMiddle
        let subtitle = NSTextField(labelWithString: item.subtitle)
        subtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingMiddle
        let subtitleWrap = NSStackView(views: [subtitle])
        subtitleWrap.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        let stack = NSStackView(views: [checkbox, subtitleWrap]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSTableCellView()
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
}
