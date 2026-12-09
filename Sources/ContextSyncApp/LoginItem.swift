import AppKit
import ServiceManagement

/// “登录时自动打开”：基于 SMAppService（macOS 13+）把 App 自身注册为登录项。
@MainActor
enum LoginItem {
    enum State {
        case enabled
        case disabled
        case requiresApproval
    }

    static var state: State {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        default: return .disabled
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static var isInApplicationsFolder: Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        let folders = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask]).map(\.path)
        return folders.contains { path.hasPrefix($0 + "/") }
    }

    static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }

    static func launchedAtLogin() -> Bool {
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventID == kAEOpenApplication,
           event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            return true
        }
        return state == .enabled && ProcessInfo.processInfo.systemUptime < 180
    }
}
