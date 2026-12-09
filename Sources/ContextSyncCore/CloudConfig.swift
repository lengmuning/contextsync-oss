import Foundation
import Security

/// 云同步配置。
///
/// 来源优先级：环境变量（CONTEXTSYNC_OSS_CLOUD_WS_URL / CONTEXTSYNC_OSS_TOKEN，兼容 CONTEXTSYNC_CLOUD_WS_URL / CONTEXTSYNC_TOKEN）> 设置界面。
public struct CloudConfig: Sendable, Equatable {
    public enum Source: Sendable, Equatable { case environment, settings, none }

    public var wsURL: URL?
    public var httpURL: URL?
    public var token: String?
    /// URL 里自带的 project_id：始终保持该项目的连接（兼容旧配置）。
    public var pinnedProjectID: String?
    public var source: Source

    public init(wsURL: URL?, httpURL: URL?, token: String?, pinnedProjectID: String?, source: Source) {
        self.wsURL = wsURL
        self.httpURL = httpURL
        self.token = token
        self.pinnedProjectID = pinnedProjectID
        self.source = source
    }

    public var isEnabled: Bool { wsURL != nil && token?.isEmpty == false }

    /// 脱敏后的 Worker 地址展示（不含 query / 用户信息 / Token），用于审计记录与状态输出。
    public var sanitizedWorkerDisplay: String? {
        guard let wsURL, var components = URLComponents(url: wsURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string
    }

    /// 已配置了部分参数但无法启用时的原因（如环境变量只设了一半、或钥匙串项丢失）。
    public var configurationProblem: String? {
        guard source != .none, !isEnabled else { return nil }
        switch source {
        case .environment:
            if wsURL == nil { return "已设置云同步环境变量，但 WebSocket 地址未填写或格式不正确。" }
            return "已设置云同步环境变量中的地址，但缺少 Token（CONTEXTSYNC_OSS_TOKEN / CONTEXTSYNC_TOKEN）。"
        case .settings:
            if wsURL == nil { return "云同步地址格式不正确，请点“配置…”重新填写。" }
            return "未能在钥匙串中读取云同步 Token，请点“配置…”重新保存。"
        case .none:
            return nil
        }
    }

    public static func load(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard,
        tokenLoader: () -> String? = { CloudSettings.storedToken }
    ) -> CloudConfig {
        let envURL = (environment["CONTEXTSYNC_OSS_CLOUD_WS_URL"] ?? environment["CONTEXTSYNC_CLOUD_WS_URL"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let envToken = (environment["CONTEXTSYNC_OSS_TOKEN"] ?? environment["CONTEXTSYNC_TOKEN"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitHTTP = environment["CONTEXTSYNC_OSS_CLOUD_HTTP_URL"] ?? environment["CONTEXTSYNC_CLOUD_HTTP_URL"]
        if !envURL.isEmpty || !envToken.isEmpty {
            return make(wsURL: envURL, token: envToken, explicitHTTP: explicitHTTP, source: .environment)
        }
        if let raw = CloudSettings.storedURL(defaults: defaults)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return make(wsURL: raw, token: tokenLoader(), explicitHTTP: nil, source: .settings)
        }
        return CloudConfig(wsURL: nil, httpURL: nil, token: nil, pinnedProjectID: nil, source: .none)
    }

    /// 规范化 WebSocket 地址：要求 ws:// 或 wss:// 且带主机名；路径为空或 "/" 时自动补齐 "/ws"。
    public static func normalizeWSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), (scheme == "wss" || scheme == "ws"),
              let host = components.host, !host.isEmpty else { return nil }
        components.scheme = scheme
        if components.path.isEmpty || components.path == "/" {
            components.path = "/ws"
        } else if components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        return components.url
    }

    private static func make(wsURL raw: String, token: String?, explicitHTTP: String?, source: Source) -> CloudConfig {
        let wsURL = normalizeWSURL(raw)
        let cleanToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        var httpURL = explicitHTTP?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? explicitHTTP.flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            : nil
        if httpURL == nil, let wsURL, var components = URLComponents(url: wsURL, resolvingAgainstBaseURL: false) {
            components.scheme = components.scheme == "ws" ? "http" : "https"
            if components.path.hasSuffix("/ws") {
                components.path = String(components.path.dropLast(3)) + "/mcp"
            } else {
                components.path = "/mcp"
            }
            components.query = nil
            httpURL = components.url
        }
        let pinned = wsURL
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first(where: { $0.name == "project_id" })?.value
            .flatMap { $0.isEmpty ? nil : $0 }
        return CloudConfig(
            wsURL: wsURL,
            httpURL: httpURL,
            token: cleanToken?.isEmpty == true ? nil : cleanToken,
            pinnedProjectID: pinned,
            source: source
        )
    }

    /// 设置界面输入的地址是否可用：必须是 ws:// 或 wss://，带主机名，且路径为空、"/" 或以 "/ws" 结尾。
    public static func validate(url raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed), let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            return "地址格式不正确"
        }
        guard scheme == "wss" || scheme == "ws" else { return "地址需要以 wss:// 开头" }
        let path = components.path.count > 1 && components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        if !path.isEmpty && path != "/" && !path.hasSuffix("/ws") {
            return "WebSocket 地址应以 /ws 结尾（或直接填写 Worker 根地址）"
        }
        return nil
    }
}

/// 设置界面保存的云同步配置。
public enum CloudSettings {
    private static let urlKey = AppConstants.cloudURLDefaultsKey
    private static let keychainService = AppConstants.keychainService
    private static let keychainAccount = AppConstants.keychainAccount

    public static func storedURL(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: urlKey)
    }

    public static var storedURL: String? { storedURL(defaults: .standard) }

    public static var storedToken: String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func save(url: String, token: String, defaults: UserDefaults = .standard) throws {
        let normalized = CloudConfig.normalizeWSURL(url)?.absoluteString ?? url.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(normalized, forKey: urlKey)
        SecItemDelete(baseQuery as CFDictionary)
        var item = baseQuery
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    public static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: urlKey)
        SecItemDelete(baseQuery as CFDictionary)
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
    }
}
