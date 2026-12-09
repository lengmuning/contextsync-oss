import Foundation

public enum AppConstants {
    public static let defaultPort: UInt16 = 8766
    public static let bundleIdentifier = "dev.contextsync.oss"
    public static let appDisplayName = "ContextSync OSS"
    public static let appVersion = "0.1.0"
    public static let appSupportFolderName = "ContextSyncOSS"
    public static let sqliteFileName = "context.sqlite"
    public static let instanceLockFileName = "instance.lock"
    public static let keychainService = "dev.contextsync.oss.cloud"
    public static let keychainAccount = "token"
    public static let cloudURLDefaultsKey = "oss.cloud.wsURL.v1"
    public static let syncPoliciesDefaultsKey = "oss.syncPolicies.v1"
    public static let machineIDDefaultsKey = "oss.machineID.v1"

    public static func resolvedPort(environment: [String: String] = ProcessInfo.processInfo.environment) -> UInt16 {
        guard let raw = environment["CONTEXTSYNC_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = UInt16(raw),
              parsed > 0 else {
            return defaultPort
        }
        return parsed
    }

    public static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(appSupportFolderName, isDirectory: true)
    }
}

public enum ContextSyncNotifications {
    public static let localDataDidChange = Notification.Name("ContextSyncOSS.localDataDidChange")
    public static let syncPolicyDidChange = Notification.Name("ContextSyncOSS.syncPolicyDidChange")
    public static let agentRulesDidChange = Notification.Name("ContextSyncOSS.agentRulesDidChange")
    public static let unknownClientsDidChange = Notification.Name("ContextSyncOSS.unknownClientsDidChange")
    public static let auditLogDidChange = Notification.Name("ContextSyncOSS.auditLogDidChange")
}
