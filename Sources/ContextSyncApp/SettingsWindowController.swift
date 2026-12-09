import AppKit
import ContextSyncCore

@MainActor
final class SettingsWindowController: NSWindowController {
    enum Pane: Int {
        case general = 0
        case sync = 1
        case recognition = 2
        case activity = 3
    }

    private let tabs = NSTabViewController()
    private let recognitionController: RecognitionSettingsViewController

    init(policyStore: SyncPolicyStore, store: SQLiteStore, cloud: CloudSyncClient?, server: LocalMCPServer) {
        tabs.tabStyle = .toolbar
        let general = GeneralSettingsViewController(store: store, cloud: cloud, server: server)
        let sync = SyncSettingsViewController(policyStore: policyStore, store: store)
        let recognition = RecognitionSettingsViewController(store: store)
        let activity = ActivitySettingsViewController(store: store)
        self.recognitionController = recognition

        let generalItem = NSTabViewItem(viewController: general)
        generalItem.label = "通用"
        generalItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "通用")

        let syncItem = NSTabViewItem(viewController: sync)
        syncItem.label = "同步范围"
        syncItem.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "同步范围")

        let recognitionItem = NSTabViewItem(viewController: recognition)
        recognitionItem.label = "识别"
        recognitionItem.image = NSImage(systemSymbolName: "person.badge.shield.checkmark", accessibilityDescription: "识别")

        let activityItem = NSTabViewItem(viewController: activity)
        activityItem.label = "活动"
        activityItem.image = NSImage(systemSymbolName: "list.bullet.rectangle", accessibilityDescription: "活动")

        tabs.addTabViewItem(generalItem)
        tabs.addTabViewItem(syncItem)
        tabs.addTabViewItem(recognitionItem)
        tabs.addTabViewItem(activityItem)

        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        super.init(window: window)

        general.onOpenRecognition = { [weak self] in
            self?.show(pane: .recognition)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(pane: Pane) {
        tabs.selectedTabViewItemIndex = pane.rawValue
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func openNewRuleSheet(prefilledClient: String) {
        show(pane: .recognition)
        DispatchQueue.main.async { [weak self] in
            self?.recognitionController.presentNewRuleSheet(prefilledClient: prefilledClient)
        }
    }
}
