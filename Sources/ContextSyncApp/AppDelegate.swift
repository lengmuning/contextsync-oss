import AppKit
import ContextSyncCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var store: SQLiteStore?
    private var server: LocalMCPServer?
    private var cloud: CloudSyncClient?
    private let policyStore = SyncPolicyStore()
    private var settings: SettingsWindowController?

    private var instanceLock: Int32 = -1
    private var deletionQueue: [DeletionRequest] = []
    private var isConfirmingDeletion = false

    private let menu = NSMenu()
    private let serverItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let cloudItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var dynamicUnknownItems: [NSMenuItem] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let logo = AppResources.appLogoImage(size: 512) {
            NSApp.applicationIconImage = logo
        }
        guard acquireSingleInstanceLock() else { return }
        do {
            let store = try SQLiteStore()
            policyStore.setCustomRulesProvider { store.customRules() }
            let cloud = CloudSyncClient(store: store, policyStore: policyStore)
            cloud.start()
            self.cloud = cloud
            let server = try LocalMCPServer(store: store, policyStore: policyStore, cloud: cloud)
            self.store = store
            self.server = server
            server.onDeletionRequest = { [weak self] request in
                Task { @MainActor [weak self] in self?.confirmDeletion(request) }
            }
            server.start()
            setUpStatusItem()
            NotificationCenter.default.addObserver(self, selector: #selector(unknownClientsChanged), name: ContextSyncNotifications.unknownClientsDidChange, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(unknownClientsChanged), name: ContextSyncNotifications.agentRulesDidChange, object: nil)
            RemoteAgentIcons.refreshIfNeeded()
            if UserDefaults.standard.data(forKey: AppConstants.syncPoliciesDefaultsKey) == nil {
                openSettings(pane: .sync)
            } else if !LoginItem.launchedAtLogin() {
                openSettings(pane: .general)
            }
        } catch {
            NSLog("ContextSync OSS failed to start: %@", error.localizedDescription)
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "ContextSync OSS 无法启动"
            alert.informativeText = "无法打开本机数据库：\(error.localizedDescription)"
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    private func acquireSingleInstanceLock() -> Bool {
        let directory = AppConstants.applicationSupportDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent(AppConstants.instanceLockFileName).path, O_CREAT | O_RDWR, 0o600)
        if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 {
            instanceLock = fd
            return true
        }
        if fd >= 0 { close(fd) }
        let me = ProcessInfo.processInfo.processIdentifier
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.bundleIdentifier).first(where: { $0.processIdentifier != me }),
           let url = other.bundleURL {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            let alert = NSAlert()
            alert.messageText = "ContextSync OSS 已在运行"
            alert.informativeText = "另一个 ContextSync OSS 进程正在使用本机数据。请从菜单栏图标打开它的设置。"
            alert.runModal()
        }
        NSApp.terminate(nil)
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings(pane: .general)
        return false
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let url = AppResources.url(forResource: "ContextSyncTemplate", withExtension: "svg"),
           let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: 18, height: 18)
            icon.isTemplate = true
            icon.accessibilityDescription = AppConstants.appDisplayName
            statusItem.button?.image = icon
        } else {
            statusItem.button?.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: AppConstants.appDisplayName)
        }
        statusItem.button?.toolTip = AppConstants.appDisplayName

        menu.delegate = self
        menu.autoenablesItems = false
        serverItem.isEnabled = false
        cloudItem.isEnabled = false
        menu.addItem(serverItem)
        menu.addItem(cloudItem)
        menu.addItem(.separator())
        menu.addItem(item("拷贝 MCP 地址", #selector(copyEndpoint)))
        menu.addItem(item("活动与审计…", #selector(openActivityFromMenu)))
        menu.addItem(item("设置…", #selector(openSettingsFromMenu), key: ","))
        menu.addItem(.separator())
        menu.addItem(item("关于 ContextSync OSS", #selector(openAboutPanel)))
        menu.addItem(item("退出 ContextSync OSS", #selector(quit), key: "q"))
        statusItem.menu = menu
        refreshMenu()
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    func menuWillOpen(_ menu: NSMenu) { refreshMenu() }

    private func refreshMenu() {
        guard let server else { return }
        if let failure = server.failureDescription {
            serverItem.title = "本机服务未运行：\(failure)"
            serverItem.image = dot(.systemRed)
        } else {
            serverItem.title = "本机服务运行中 · 127.0.0.1:\(server.port)"
            serverItem.image = dot(.systemGreen)
        }

        if let status = cloud?.status(), status.configured {
            if let error = status.lastError {
                cloudItem.title = "云同步异常：\(error)"
                cloudItem.image = dot(.systemRed)
            } else {
                let pending = status.pendingItems > 0 ? " · \(status.pendingItems) 条待上传" : ""
                cloudItem.title = "云同步：\(status.connectedProjects) 个项目已连接\(pending)"
                cloudItem.image = dot(status.connectedProjects > 0 ? .systemGreen : .systemOrange)
            }
        } else if let problem = cloud?.status().configurationProblem {
            cloudItem.title = "云同步未就绪：\(problem)"
            cloudItem.image = dot(.systemOrange)
        } else {
            cloudItem.title = "云同步未配置"
            cloudItem.image = dot(.tertiaryLabelColor)
        }

        rebuildUnknownClientMenuItems()
        updateStatusBarBadge()
    }

    @objc private func unknownClientsChanged() {
        updateStatusBarBadge()
    }

    private func updateStatusBarBadge() {
        guard let button = statusItem?.button, let store else { return }
        let unknowns = (try? store.listUnknownClients(includeDismissed: false)) ?? []
        if unknowns.isEmpty {
            statusItem.length = NSStatusItem.squareLength
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = AppConstants.appDisplayName
        } else {
            statusItem.length = NSStatusItem.variableLength
            button.imagePosition = .imageLeading
            button.attributedTitle = NSAttributedString(
                string: " ●",
                attributes: [
                    .foregroundColor: NSColor.systemOrange,
                    .font: NSFont.systemFont(ofSize: 9, weight: .bold)
                ]
            )
            let names = unknowns.prefix(3).map(\.clientName).joined(separator: "、")
            let suffix = unknowns.count > 3 ? " 等 \(unknowns.count) 个" : ""
            button.toolTip = "\(AppConstants.appDisplayName) · 发现新的 Agent：\(names)\(suffix)"
        }
    }

    private func rebuildUnknownClientMenuItems() {
        for item in dynamicUnknownItems { menu.removeItem(item) }
        dynamicUnknownItems.removeAll()
        guard let store else { return }
        let unknowns = (try? store.listUnknownClients(includeDismissed: false)) ?? []
        guard !unknowns.isEmpty else { return }

        var insertionIndex = menu.index(of: cloudItem) + 1
        let knownAgents = AgentName.allKnownAgents(customRules: store.customRules())

        let sep = NSMenuItem.separator()
        menu.insertItem(sep, at: insertionIndex)
        dynamicUnknownItems.append(sep)
        insertionIndex += 1

        for record in unknowns.prefix(5) {
            let entry = NSMenuItem(title: "发现新的 Agent：\(record.clientName)", action: nil, keyEquivalent: "")
            entry.image = dot(.systemOrange)
            let submenu = NSMenu()
            for agent in knownAgents {
                let assign = NSMenuItem(title: "归类为 \(agent)", action: #selector(classifyUnknownFromMenu(_:)), keyEquivalent: "")
                assign.target = self
                assign.representedObject = [record.clientName, agent]
                assign.image = AgentStyle.image(for: agent, size: 15)
                submenu.addItem(assign)
            }
            submenu.addItem(.separator())
            let newRule = NSMenuItem(title: "新建规则…", action: #selector(newRuleFromMenu(_:)), keyEquivalent: "")
            newRule.target = self
            newRule.representedObject = record.clientName
            submenu.addItem(newRule)

            let dismiss = NSMenuItem(title: "忽略", action: #selector(dismissUnknownFromMenu(_:)), keyEquivalent: "")
            dismiss.target = self
            dismiss.representedObject = record.clientName
            submenu.addItem(dismiss)

            entry.submenu = submenu
            menu.insertItem(entry, at: insertionIndex)
            dynamicUnknownItems.append(entry)
            insertionIndex += 1
        }

        if unknowns.count > 5 {
            let more = item("查看全部 \(unknowns.count) 个未识别客户端…", #selector(openRecognitionFromMenu))
            menu.insertItem(more, at: insertionIndex)
            dynamicUnknownItems.append(more)
        }
    }

    private func dot(_ color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular).applying(.init(paletteColors: [color])))
    }

    @objc private func classifyUnknownFromMenu(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2, let store else { return }
        _ = try? store.classifyUnknownClient(pair[0], as: pair[1], matchKind: .exact)
        NotificationCenter.default.post(name: ContextSyncNotifications.agentRulesDidChange, object: nil)
        NotificationCenter.default.post(name: ContextSyncNotifications.unknownClientsDidChange, object: nil)
        refreshMenu()
    }

    @objc private func newRuleFromMenu(_ sender: NSMenuItem) {
        guard let clientName = sender.representedObject as? String else { return }
        ensureSettings()?.openNewRuleSheet(prefilledClient: clientName)
    }

    @objc private func dismissUnknownFromMenu(_ sender: NSMenuItem) {
        guard let clientName = sender.representedObject as? String, let store else { return }
        try? store.dismissUnknownClient(clientName)
        NotificationCenter.default.post(name: ContextSyncNotifications.unknownClientsDidChange, object: nil)
        refreshMenu()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func openAboutPanel() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func copyEndpoint() {
        guard let server else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(server.endpointURL, forType: .string)
    }

    @objc private func openSettingsFromMenu() { openSettings(pane: .general) }
    @objc private func openRecognitionFromMenu() { openSettings(pane: .recognition) }
    @objc private func openActivityFromMenu() { openSettings(pane: .activity) }

    @discardableResult
    private func ensureSettings() -> SettingsWindowController? {
        guard let store, let server else { return nil }
        if settings == nil {
            settings = SettingsWindowController(policyStore: policyStore, store: store, cloud: cloud, server: server)
        }
        return settings
    }

    private func openSettings(pane: SettingsWindowController.Pane) {
        ensureSettings()?.show(pane: pane)
    }

    private func confirmDeletion(_ request: DeletionRequest) {
        let isDuplicate = deletionQueue.contains {
            $0.projectID == request.projectID && $0.sessionID == request.sessionID && $0.scope == request.scope
        }
        guard !isDuplicate else { return }
        deletionQueue.append(request)
        processNextDeletion()
    }

    private func processNextDeletion() {
        guard !isConfirmingDeletion, let request = deletionQueue.first, let store else { return }
        isConfirmingDeletion = true
        defer {
            deletionQueue.removeFirst()
            isConfirmingDeletion = false
            if !deletionQueue.isEmpty { DispatchQueue.main.async { [weak self] in self?.processNextDeletion() } }
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = request.scope == "project" ? "删除这个项目的共享上下文？" : "删除这个会话的共享上下文？"
        let target = request.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? request.projectID
        alert.informativeText = "有 Agent 请求删除“\(target)”的上下文记录。不会删除任何代码文件。\n\n选择“同时删除云端”会一并清除 Cloudflare 和其它 Mac 上的记录；离线时会在联网后执行，只删除此刻之前的记录。"
        alert.addButton(withTitle: "仅删除本机")
        let cloudButton = alert.addButton(withTitle: "同时删除云端")
        cloudButton.hasDestructiveAction = true
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let deletedAt = Date()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            try? store.softDelete(projectID: request.projectID, sessionID: request.sessionID, upTo: deletedAt)
            _ = try? store.appendAudit(AuditEntry(
                action: .delete,
                eventID: request.requestID,
                projectID: request.projectID,
                sessionID: request.sessionID,
                summary: request.scope == "project" ? "删除项目本机上下文" : "删除会话本机上下文",
                reason: "用户确认：仅删除本机（水位线 \(SettingsUI.formatTimestamp(deletedAt))）"
            ))
        case .alertSecondButtonReturn:
            try? store.softDelete(projectID: request.projectID, sessionID: request.sessionID, upTo: deletedAt)
            cloud?.enqueueDeletion(request, at: deletedAt)
            _ = try? store.appendAudit(AuditEntry(
                action: .delete,
                eventID: request.requestID,
                projectID: request.projectID,
                sessionID: request.sessionID,
                summary: request.scope == "project" ? "删除项目本机并排队删除云端上下文" : "删除会话本机并排队删除云端上下文",
                targetWorker: cloud?.status().targetWorker,
                reason: "用户确认：同时删除云端（水位线 \(SettingsUI.formatTimestamp(deletedAt))）"
            ))
        default:
            return
        }
        NotificationCenter.default.post(name: ContextSyncNotifications.localDataDidChange, object: nil)
        NotificationCenter.default.post(name: ContextSyncNotifications.auditLogDidChange, object: nil)
    }
}
