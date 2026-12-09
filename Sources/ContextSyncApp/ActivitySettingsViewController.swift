import AppKit
import ContextSyncCore

@MainActor
final class ActivitySettingsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let store: SQLiteStore
    private var entries: [AuditEntry] = []
    private var projectTitles: [String: String] = [:]

    private let filterControl = NSSegmentedControl(labels: ["全部", "本机写入", "上传", "云端接收", "拒绝上传", "删除"], trackingMode: .selectOne, target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "")
    private let clearButton = NSButton(title: "清空记录…", target: nil, action: nil)
    private let tableView = NSTableView()
    private let scrollView = BorderedScrollView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "还没有活动记录。\n当 Agent 调用 sync_push、触发云端上传、被策略拒绝或执行删除时，这里会记录完整轨迹。")

    init(store: SQLiteStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        title = "活动"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        filterControl.selectedSegment = 0
        filterControl.target = self
        filterControl.action = #selector(filterChanged)

        countLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        countLabel.textColor = .secondaryLabelColor

        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small

        let toolbar = NSStackView(views: [filterControl, countLabel, NSView(), clearButton])
        toolbar.alignment = .centerY
        toolbar.spacing = 10

        tableView.addTableColumn(NSTableColumn(identifier: .init("activity")))
        tableView.headerView = nil
        tableView.rowHeight = 56
        tableView.style = .inset
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.wantsLayer = true
        scrollView.layer?.cornerRadius = 8
        scrollView.layer?.borderWidth = 1
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(emptyLabel)

        let stack = NSStackView(views: [toolbar, scrollView])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        toolbar.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 720),
            container.heightAnchor.constraint(equalToConstant: 460),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.widthAnchor.constraint(equalTo: scrollView.widthAnchor, constant: -64)
        ])
        view = container
        preferredContentSize = NSSize(width: 720, height: 460)

        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: ContextSyncNotifications.auditLogDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: ContextSyncNotifications.localDataDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: RemoteAgentIcons.didUpdate, object: nil)
        reloadData()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        reloadData()
    }

    private var selectedActionFilters: [AuditAction]? {
        switch filterControl.selectedSegment {
        case 1: return [.write]
        case 2: return [.uploadSent, .upload]
        case 3: return [.remoteReceived]
        case 4: return [.uploadDenied]
        case 5: return [.delete]
        default: return nil
        }
    }

    @objc private func filterChanged() {
        reloadData()
    }

    @objc private func reloadData() {
        let projects = (try? store.listProjects(limit: 500)) ?? []
        projectTitles = Dictionary(projects.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        entries = (try? store.listAuditEntries(actions: selectedActionFilters, limit: 300)) ?? []
        countLabel.stringValue = "\(entries.count) 条"
        clearButton.isEnabled = !entries.isEmpty
        emptyLabel.isHidden = !entries.isEmpty
        tableView.reloadData()
    }

    @objc private func clearClicked() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "清空活动审计记录？"
        alert.informativeText = "仅清空本地审计日志（audit_log），不会删除任何已保存的项目上下文。"
        alert.addButton(withTitle: "清空").hasDestructiveAction = true
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            try? self.store.clearAuditEntries()
            self.reloadData()
        }
    }

    @objc private func inspectPayloadClicked(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < entries.count else { return }
        presentDetailSheet(for: entries[row])
    }

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard row >= 0, row < entries.count else { return }
        presentDetailSheet(for: entries[row])
    }

    private func presentDetailSheet(for entry: AuditEntry) {
        guard let window = view.window else { return }
        let projectLabel = projectTitles[entry.projectID].map { "\($0) (\(entry.projectID))" } ?? entry.projectID
        let metaLines: [(String, String)] = [
            ("动作：", entry.action.displayTitle),
            ("时间：", SettingsUI.formatTimestamp(entry.createdAt)),
            ("Agent：", entry.agentName ?? "—"),
            ("原始客户端：", entry.clientName ?? "—"),
            ("项目：", projectLabel),
            ("会话 ID：", entry.sessionID ?? "—"),
            ("事件 ID：", entry.eventID ?? "—"),
            ("目标 Worker：", entry.targetWorker ?? "—"),
            ("原因 / 说明：", entry.reason ?? "—")
        ]
        let metaGrid = NSGridView(views: metaLines.map { label, val in
            let k = NSTextField(labelWithString: label)
            k.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            k.textColor = .secondaryLabelColor
            let v = NSTextField(wrappingLabelWithString: val)
            v.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            v.isSelectable = true
            v.preferredMaxLayoutWidth = 420
            return [k, v]
        })
        metaGrid.column(at: 0).xPlacement = .trailing
        metaGrid.rowSpacing = 4
        metaGrid.columnSpacing = 8

        let payloadTitle = NSTextField(labelWithString: "脱敏后实际上传的 Payload（已去除本机绝对路径与本地 git remote）")
        payloadTitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)

        let payloadText = entry.payload.map(SettingsUI.prettyJSON)
            ?? "（此记录无云端上传 Payload：仅存本机、未触发上传或上传前已被策略拒绝）"
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        textView.string = payloadText
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        let textScroll = BorderedScrollView()
        textScroll.documentView = textView
        textScroll.hasVerticalScroller = true
        textScroll.wantsLayer = true
        textScroll.layer?.cornerRadius = 6
        textScroll.layer?.borderWidth = 1
        textScroll.translatesAutoresizingMaskIntoConstraints = false
        textScroll.widthAnchor.constraint(equalToConstant: 520).isActive = true
        textScroll.heightAnchor.constraint(equalToConstant: 200).isActive = true

        let wrapper = NSStackView(views: [metaGrid, payloadTitle, textScroll])
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 10
        wrapper.frame = NSRect(x: 0, y: 0, width: 520, height: 390)

        let alert = NSAlert()
        alert.messageText = "活动详情 · \(entry.action.displayTitle)"
        alert.accessoryView = wrapper
        alert.addButton(withTitle: "关闭").keyEquivalent = "\u{1b}"
        if let rawPayload = entry.payload {
            let copyBtn = alert.addButton(withTitle: "拷贝 Payload")
            copyBtn.tag = 999
            alert.beginSheetModal(for: window) { response in
                if response == .alertSecondButtonReturn {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(SettingsUI.prettyJSON(rawPayload), forType: .string)
                }
            }
        } else {
            alert.beginSheetModal(for: window)
        }
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row]
        let badge = NSTextField(labelWithString: " \(entry.action.displayTitle) ")
        badge.font = .systemFont(ofSize: 11, weight: .semibold)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 4
        let badgeColor: NSColor = {
            switch entry.action {
            case .write: return .systemBlue
            case .uploadSent: return .systemTeal
            case .upload: return .systemGreen
            case .remoteReceived: return .systemPurple
            case .uploadDenied: return .systemOrange
            case .delete: return .systemRed
            }
        }()
        badge.textColor = badgeColor
        badge.layer?.backgroundColor = badgeColor.withAlphaComponent(0.14).cgColor

        let agentName = entry.agentName ?? "系统"
        let icon = NSImageView(image: AgentStyle.image(for: agentName, size: 16) ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 16).isActive = true

        let agentLabel = NSTextField(labelWithString: agentName)
        agentLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)

        let projectTitle = projectTitles[entry.projectID] ?? entry.projectID
        let projectLabel = NSTextField(labelWithString: "· \(projectTitle)")
        projectLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        projectLabel.textColor = .secondaryLabelColor
        projectLabel.lineBreakMode = .byTruncatingMiddle

        let timeLabel = NSTextField(labelWithString: SettingsUI.formatTimestamp(entry.createdAt))
        timeLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        timeLabel.textColor = .tertiaryLabelColor

        let topRow = NSStackView(views: [badge, icon, agentLabel, projectLabel, NSView(), timeLabel])
        topRow.alignment = .centerY
        topRow.spacing = 6

        var detailParts = [entry.summary]
        if let worker = entry.targetWorker,
           entry.action == .uploadSent || entry.action == .upload || entry.action == .remoteReceived || entry.action == .delete {
            detailParts.append("→ \(worker)")
        }
        if let reason = entry.reason, !reason.isEmpty {
            detailParts.append("· \(reason)")
        }
        let detailLabel = NSTextField(labelWithString: detailParts.joined(separator: " "))
        detailLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detailLabel.textColor = entry.action == .uploadDenied ? .systemOrange : .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail

        let inspectTitle = entry.payload != nil ? "查看 Payload…" : "详情…"
        let inspectButton = NSButton(title: inspectTitle, target: self, action: #selector(inspectPayloadClicked(_:)))
        inspectButton.bezelStyle = .rounded
        inspectButton.controlSize = .small
        inspectButton.tag = row

        let bottomRow = NSStackView(views: [detailLabel, NSView(), inspectButton])
        bottomRow.alignment = .centerY
        bottomRow.spacing = 8

        let stack = NSStackView(views: [topRow, bottomRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        topRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        bottomRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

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
