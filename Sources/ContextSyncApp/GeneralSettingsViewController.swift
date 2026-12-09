import AppKit
import ContextSyncCore

@MainActor
final class GeneralSettingsViewController: NSViewController {
    private let store: SQLiteStore
    private let cloud: CloudSyncClient?
    private let server: LocalMCPServer
    var onOpenRecognition: (() -> Void)?

    private let unknownBanner = NSView()
    private let unknownBannerLabel = NSTextField(wrappingLabelWithString: "")
    private let unknownBannerButton = NSButton(title: "去归类…", target: nil, action: nil)
    private var unknownBannerRow: NSGridRow?

    private let serverStatus = NSTextField(labelWithString: "")
    private let serverDot = NSImageView()
    private let cloudStatus = NSTextField(labelWithString: "")
    private lazy var cloudHint = SettingsUI.secondaryLabel("")
    private let configureCloudButton = NSButton(title: "配置…", target: nil, action: nil)
    private var cloudHintRow: NSGridRow?
    private var refreshTimer: Timer?
    private let launchAtLogin = NSButton(checkboxWithTitle: "登录时自动打开 ContextSync OSS", target: nil, action: nil)
    private lazy var launchHint = SettingsUI.secondaryLabel("")
    private let launchSettingsButton = NSButton(title: "打开“登录项”设置…", target: nil, action: nil)
    private var launchHintRow: NSGridRow?
    private let setupPopup = NSPopUpButton()
    private lazy var setupHint = SettingsUI.secondaryLabel("")
    private var setupCopyButton: CopyButton?

    init(store: SQLiteStore, cloud: CloudSyncClient?, server: LocalMCPServer) {
        self.store = store
        self.cloud = cloud
        self.server = server
        super.init(nibName: nil, bundle: nil)
        title = "通用"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        unknownBanner.wantsLayer = true
        unknownBanner.layer?.cornerRadius = 8
        unknownBanner.layer?.borderWidth = 1
        unknownBanner.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.45).cgColor
        unknownBanner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.1).cgColor
        unknownBannerLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        unknownBannerButton.target = self
        unknownBannerButton.action = #selector(openRecognition)
        unknownBannerButton.bezelStyle = .rounded
        unknownBannerButton.controlSize = .small
        let bannerStack = NSStackView(views: [unknownBannerLabel, NSView(), unknownBannerButton])
        bannerStack.alignment = .centerY
        bannerStack.spacing = 8
        bannerStack.translatesAutoresizingMaskIntoConstraints = false
        unknownBanner.addSubview(bannerStack)
        NSLayoutConstraint.activate([
            bannerStack.leadingAnchor.constraint(equalTo: unknownBanner.leadingAnchor, constant: 10),
            bannerStack.trailingAnchor.constraint(equalTo: unknownBanner.trailingAnchor, constant: -10),
            bannerStack.topAnchor.constraint(equalTo: unknownBanner.topAnchor, constant: 8),
            bannerStack.bottomAnchor.constraint(equalTo: unknownBanner.bottomAnchor, constant: -8)
        ])

        let endpoint = NSTextField(labelWithString: server.endpointURL)
        endpoint.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        endpoint.isSelectable = true
        let copyEndpoint = copyButton("拷贝", text: server.endpointURL)

        let copySetup = copyButton("拷贝配置", text: "")
        setupCopyButton = copySetup
        setupPopup.target = self
        setupPopup.action = #selector(setupAgentChanged)
        reloadSetupAgents()

        NotificationCenter.default.addObserver(self, selector: #selector(agentIconsUpdated), name: RemoteAgentIcons.didUpdate, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(agentRulesChanged), name: ContextSyncNotifications.agentRulesDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(unknownClientsChanged), name: ContextSyncNotifications.unknownClientsDidChange, object: nil)

        configureCloudButton.target = self
        configureCloudButton.action = #selector(configureCloud)
        configureCloudButton.bezelStyle = .rounded

        serverDot.translatesAutoresizingMaskIntoConstraints = false
        let serverRow = NSStackView(views: [serverDot, serverStatus]); serverRow.spacing = 6

        launchAtLogin.target = self
        launchAtLogin.action = #selector(launchAtLoginChanged(_:))
        launchSettingsButton.target = self
        launchSettingsButton.action = #selector(openLoginItems)
        launchSettingsButton.bezelStyle = .rounded
        launchSettingsButton.controlSize = .small
        let launchHintStack = NSStackView(views: [launchHint, launchSettingsButton])
        launchHintStack.orientation = .vertical; launchHintStack.alignment = .leading; launchHintStack.spacing = 6

        let machine = SettingsUI.secondaryLabel(MachineIdentity.current)
        machine.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        machine.isSelectable = true

        let grid = NSGridView(views: [
            [NSGridCell.emptyContentView, unknownBanner],
            [SettingsUI.rowLabel("启动："), launchAtLogin],
            [NSGridCell.emptyContentView, launchHintStack],
            [SettingsUI.rowLabel("MCP 地址："), SettingsUI.hstack([endpoint, copyEndpoint])],
            [SettingsUI.rowLabel("接入 Agent："), SettingsUI.hstack([setupPopup, copySetup])],
            [NSGridCell.emptyContentView, setupHint],
            [SettingsUI.rowLabel("本机服务："), serverRow],
            [SettingsUI.rowLabel("云同步："), SettingsUI.hstack([cloudStatus, configureCloudButton])],
            [NSGridCell.emptyContentView, cloudHint],
            [SettingsUI.rowLabel("本机标识："), machine]
        ])
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        unknownBannerRow = grid.row(at: 0)
        grid.row(at: 2).topPadding = -6
        launchHintRow = grid.row(at: 2)
        grid.row(at: 3).topPadding = 8
        grid.row(at: 5).topPadding = -6
        grid.row(at: 6).topPadding = 8
        grid.row(at: 8).topPadding = -6
        cloudHintRow = grid.row(at: 8)
        grid.translatesAutoresizingMaskIntoConstraints = false

        let logoView = NSImageView()
        logoView.image = AppResources.appLogoImage(size: 40)
        logoView.imageScaling = .scaleProportionallyUpOrDown
        logoView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            logoView.widthAnchor.constraint(equalToConstant: 40),
            logoView.heightAnchor.constraint(equalToConstant: 40)
        ])

        let appTitle = NSTextField(labelWithString: AppConstants.appDisplayName)
        appTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        let appSubtitle = NSTextField(labelWithString: "版本 \(AppConstants.appVersion) · Mac 多 Agent 协作控制中心")
        appSubtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        appSubtitle.textColor = .secondaryLabelColor
        let brandText = NSStackView(views: [appTitle, appSubtitle])
        brandText.orientation = .vertical
        brandText.alignment = .leading
        brandText.spacing = 2
        let brandRow = NSStackView(views: [logoView, brandText])
        brandRow.alignment = .centerY
        brandRow.spacing = 12
        brandRow.translatesAutoresizingMaskIntoConstraints = false

        let brandDivider = SettingsUI.separator()
        brandDivider.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(brandRow)
        container.addSubview(brandDivider)
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            brandRow.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            brandRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 32),
            brandRow.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -32),
            brandDivider.topAnchor.constraint(equalTo: brandRow.bottomAnchor, constant: 14),
            brandDivider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 32),
            brandDivider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -32),
            grid.topAnchor.constraint(equalTo: brandDivider.bottomAnchor, constant: 16),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 32),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -32),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -28),
            unknownBanner.widthAnchor.constraint(equalToConstant: 410),
            container.widthAnchor.constraint(equalToConstant: 600)
        ])
        view = container
        refresh()
        preferredContentSize = container.fittingSize
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func reloadSetupAgents() {
        let previous = setupPopup.titleOfSelectedItem
        setupPopup.removeAllItems()
        let agents = AgentName.allKnownAgents(customRules: store.customRules())
        for agent in agents {
            setupPopup.addItem(withTitle: agent)
            setupPopup.lastItem?.image = AgentStyle.image(for: agent, size: 16)
        }
        if let previous, agents.contains(previous) {
            setupPopup.selectItem(withTitle: previous)
        }
        setupAgentChanged()
    }

    private func refresh() {
        refreshUnknownBanner()
        refreshLaunchAtLogin()
        if let failure = server.failureDescription {
            serverStatus.stringValue = "未运行：\(failure)"
            serverDot.image = SettingsUI.statusDot(.systemRed)
        } else {
            serverStatus.stringValue = "运行中，仅接受本机连接（端口 \(server.port)）"
            serverDot.image = SettingsUI.statusDot(.systemGreen)
        }
        cloudHint.textColor = .secondaryLabelColor
        let status = cloud?.status()
        guard let status, status.configured else {
            if let problem = status?.configurationProblem {
                cloudStatus.stringValue = "配置不完整，云同步未启用"
                cloudHint.stringValue = problem
                cloudHint.textColor = .systemOrange
                configureCloudButton.title = status?.source == .environment ? "说明…" : "配置…"
            } else {
                cloudStatus.stringValue = "未配置，所有上下文只保存在这台 Mac"
                cloudHint.stringValue = "点“配置…”填写 Cloudflare Worker 地址和 Token，即可在多台电脑间同步。"
                configureCloudButton.title = "配置…"
            }
            cloudHintRow?.isHidden = false
            return
        }
        configureCloudButton.title = "修改…"
        let pending = status.pendingItems == 0 ? "没有待上传内容" : "\(status.pendingItems) 条待上传"
        cloudStatus.stringValue = "已配置 · \(status.connectedProjects) 个项目已连接 · \(pending)"
        if let error = status.lastError {
            cloudHint.stringValue = error
            cloudHint.textColor = .systemRed
            cloudHintRow?.isHidden = false
        } else if status.source == .environment {
            cloudHint.stringValue = "当前使用环境变量中的云同步配置。"
            cloudHintRow?.isHidden = false
        } else {
            cloudHintRow?.isHidden = true
        }
    }

    private func refreshUnknownBanner() {
        let unknowns = (try? store.listUnknownClients(includeDismissed: false)) ?? []
        if unknowns.isEmpty {
            unknownBannerRow?.isHidden = true
        } else {
            let names = unknowns.prefix(3).map(\.clientName).joined(separator: "、")
            let extra = unknowns.count > 3 ? " 等 \(unknowns.count) 个" : ""
            unknownBannerLabel.stringValue = "发现新的 Agent：\(names)\(extra)"
            unknownBannerRow?.isHidden = false
        }
    }

    @objc private func openRecognition() {
        onOpenRecognition?()
    }

    @objc private func unknownClientsChanged() {
        refreshUnknownBanner()
        if isViewLoaded { preferredContentSize = view.fittingSize }
    }

    @objc private func agentRulesChanged() {
        reloadSetupAgents()
    }

    @objc private func configureCloud() {
        guard let window = view.window, let cloud else { return }
        if cloud.config.source == .environment {
            let info = NSAlert()
            info.messageText = "云同步由环境变量配置"
            info.informativeText = "当前进程设置了云同步环境变量，环境变量优先于这里的设置。去掉环境变量后重新启动即可在这里配置。"
            info.beginSheetModal(for: window)
            return
        }
        let urlField = NSTextField(string: CloudSettings.storedURL ?? "")
        urlField.placeholderString = "wss://your-worker.example.workers.dev/ws"
        let tokenField = NSSecureTextField(string: CloudSettings.storedToken ?? "")
        tokenField.placeholderString = "部署 Worker 时设置的 AUTH_TOKEN"
        for field in [urlField, tokenField] { field.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        let form = NSGridView(views: [[NSTextField(labelWithString: "Worker 地址："), urlField], [NSTextField(labelWithString: "Token："), tokenField]])
        form.column(at: 0).xPlacement = .trailing
        form.rowSpacing = 10
        form.frame = NSRect(x: 0, y: 0, width: 400, height: 56)

        let alert = NSAlert()
        alert.messageText = "云同步设置"
        alert.informativeText = "填写已部署的 Cloudflare Worker 的 WebSocket 地址（以 /ws 结尾）和 Token。Token 保存在钥匙串中。"
        alert.accessoryView = form
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        if CloudSettings.storedURL != nil { alert.addButton(withTitle: "停用云同步").hasDestructiveAction = true }
        alert.window.initialFirstResponder = urlField
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                let url = urlField.stringValue.trimmingCharacters(in: .whitespaces)
                let token = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if let problem = CloudConfig.validate(url: url) ?? (token.isEmpty ? "Token 不能为空" : nil) {
                    DispatchQueue.main.async { self.showCloudError(problem) }
                    return
                }
                do { try CloudSettings.save(url: url, token: token) } catch {
                    DispatchQueue.main.async { self.showCloudError("无法保存到钥匙串：\(error.localizedDescription)") }
                    return
                }
            case .alertThirdButtonReturn:
                CloudSettings.clear()
            default:
                return
            }
            cloud.reconfigure()
            self.refresh()
            self.preferredContentSize = self.view.fittingSize
        }
    }

    private func showCloudError(_ message: String) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法保存云同步设置"
        alert.informativeText = message
        alert.beginSheetModal(for: window) { [weak self] _ in self?.configureCloud() }
    }

    private func refreshLaunchAtLogin() {
        let state = LoginItem.state
        launchAtLogin.state = state == .disabled ? .off : .on
        switch state {
        case .requiresApproval:
            launchHint.stringValue = "需要在 系统设置 → 通用 → 登录项 中允许 ContextSync OSS，才会在登录时打开。"
            launchSettingsButton.isHidden = false
            launchHintRow?.isHidden = false
        case .enabled where !LoginItem.isInApplicationsFolder, .disabled where !LoginItem.isInApplicationsFolder:
            launchHint.stringValue = "ContextSync OSS 不在“应用程序”文件夹中。建议先移过去，否则移动或删除这个副本后自动打开会失效。"
            launchSettingsButton.isHidden = true
            launchHintRow?.isHidden = false
        default:
            launchHintRow?.isHidden = true
        }
    }

    @objc private func launchAtLoginChanged(_ sender: NSButton) {
        do {
            try LoginItem.setEnabled(sender.state == .on)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = sender.state == .on ? "无法设置为登录时打开" : "无法取消登录时打开"
            alert.informativeText = "\(error.localizedDescription)\n\n可以在 系统设置 → 通用 → 登录项 中手动调整。"
            alert.addButton(withTitle: "好")
            alert.addButton(withTitle: "打开“登录项”设置…")
            if let window = view.window {
                alert.beginSheetModal(for: window) { response in
                    if response == .alertSecondButtonReturn { LoginItem.openSystemSettings() }
                }
            } else if alert.runModal() == .alertSecondButtonReturn {
                LoginItem.openSystemSettings()
            }
        }
        refreshLaunchAtLogin()
        preferredContentSize = view.fittingSize
    }

    @objc private func agentIconsUpdated() {
        AgentStyle.invalidateRemoteIcons()
        for item in setupPopup.itemArray { item.image = AgentStyle.image(for: item.title, size: 16) }
    }

    @objc private func setupAgentChanged() {
        let agent = setupPopup.titleOfSelectedItem ?? AgentName.builtInKnown[0]
        let snippet = AgentSetup.snippet(for: agent, endpoint: server.endpointURL)
        setupCopyButton?.payload = snippet.text
        setupHint.stringValue = snippet.hint
        if isViewLoaded { preferredContentSize = view.fittingSize }
    }

    @objc private func openLoginItems() { LoginItem.openSystemSettings() }

    private func copyButton(_ title: String, text: String) -> CopyButton {
        let button = CopyButton(title: title, target: nil, action: nil)
        button.payload = text
        button.target = self
        button.action = #selector(copy(_:))
        button.bezelStyle = .rounded
        button.controlSize = .regular
        return button
    }

    @objc private func copy(_ sender: CopyButton) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sender.payload, forType: .string)
        let original = sender.title
        sender.title = "已拷贝"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { sender.title = original }
    }
}
