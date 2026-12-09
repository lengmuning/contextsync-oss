import Foundation

public struct AgentSyncPolicy: Codable, Sendable, Equatable {
    public var enabled: Bool = false
    public var scope: Scope = .all
    public var projectIDs: Set<String> = []
    public var sessionIDs: Set<String> = []

    public enum Scope: String, Codable, CaseIterable, Sendable {
        case all, projects, sessions

        public var displayTitle: String {
            switch self {
            case .all: return "全部项目"
            case .projects: return "选定的项目"
            case .sessions: return "选定的会话"
            }
        }
    }

    public init(enabled: Bool = false, scope: Scope = .all, projectIDs: Set<String> = [], sessionIDs: Set<String> = []) {
        self.enabled = enabled
        self.scope = scope
        self.projectIDs = projectIDs
        self.sessionIDs = sessionIDs
    }
}

public enum SyncPolicyDecision: Sendable, Equatable {
    case allowed
    case deniedUnrecognizedClient(clientName: String, reportedAgent: String?)
    case deniedAgentDisabled(agent: String)
    case deniedProjectNotSelected(agent: String, projectID: String)
    case deniedSessionMissing(agent: String)
    case deniedSessionNotSelected(agent: String, sessionID: String)

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }

    public var denialReason: String? {
        switch self {
        case .allowed:
            return nil
        case let .deniedUnrecognizedClient(clientName, reportedAgent):
            if let reportedAgent, !reportedAgent.isEmpty {
                return "客户端「\(clientName)」尚未识别归类（模型自报为「\(reportedAgent)」），完成归类前仅存本机"
            }
            return "客户端「\(clientName)」尚未识别归类，完成归类前仅存本机"
        case let .deniedAgentDisabled(agent):
            return "Agent「\(agent)」未开启云同步（仅存本机）"
        case let .deniedProjectNotSelected(agent, projectID):
            return "Agent「\(agent)」仅同步选定项目，当前项目（\(projectID)）未在同步列表中"
        case let .deniedSessionMissing(agent):
            return "Agent「\(agent)」仅同步选定会话，但本次请求未携带 session_id"
        case let .deniedSessionNotSelected(agent, sessionID):
            return "Agent「\(agent)」仅同步选定会话，当前会话（\(sessionID)）未在同步列表中"
        }
    }
}

/// 策略只决定“是否与 Cloudflare 同步”。本机缓存的读写对所有 Agent 始终可用。
public final class SyncPolicyStore: @unchecked Sendable {
    /// 任一 Agent 的策略改变后发出（用于立即清理已撤销授权的待上传事件）。
    public static let didChange = ContextSyncNotifications.syncPolicyDidChange

    private let defaults: UserDefaults
    private let key = AppConstants.syncPoliciesDefaultsKey
    private let queue = DispatchQueue(label: "dev.contextsync.oss.policy")
    private let rulesLock = NSLock()
    private var rulesProvider: (@Sendable () -> [AgentRule])?

    public init(defaults: UserDefaults = .standard, customRulesProvider: (@Sendable () -> [AgentRule])? = nil) {
        self.defaults = defaults
        self.rulesProvider = customRulesProvider
    }

    public func setCustomRulesProvider(_ provider: (@Sendable () -> [AgentRule])?) {
        rulesLock.withLock { rulesProvider = provider }
    }

    public func policy(for agent: String) -> AgentSyncPolicy {
        let name = canonical(agent)
        return queue.sync {
            guard let data = defaults.data(forKey: key),
                  let values = try? JSONDecoder().decode([String: AgentSyncPolicy].self, from: data) else {
                return AgentSyncPolicy()
            }
            return values[name] ?? AgentSyncPolicy()
        }
    }

    public func set(_ policy: AgentSyncPolicy, for agent: String) {
        let name = canonical(agent)
        queue.sync {
            var values: [String: AgentSyncPolicy] = [:]
            if let data = defaults.data(forKey: key) {
                values = (try? JSONDecoder().decode([String: AgentSyncPolicy].self, from: data)) ?? [:]
            }
            values[name] = policy
            defaults.set(try? JSONEncoder().encode(values), forKey: key)
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    public func evaluate(resolution: AgentResolution, projectID: String, sessionID: String?) -> SyncPolicyDecision {
        guard resolution.isRecognized else {
            return .deniedUnrecognizedClient(
                clientName: resolution.rawClientName ?? resolution.resolvedAgent,
                reportedAgent: resolution.reportedAgentName
            )
        }
        return evaluate(agent: resolution.resolvedAgent, projectID: projectID, sessionID: sessionID)
    }

    public func allows(resolution: AgentResolution, projectID: String, sessionID: String?) -> Bool {
        evaluate(resolution: resolution, projectID: projectID, sessionID: sessionID).isAllowed
    }

    public func evaluate(agent: String, projectID: String, sessionID: String?) -> SyncPolicyDecision {
        let resolvedName = canonical(agent)
        let value = policy(for: resolvedName)
        guard value.enabled else { return .deniedAgentDisabled(agent: resolvedName) }
        switch value.scope {
        case .all:
            return .allowed
        case .projects:
            return value.projectIDs.contains(projectID)
                ? .allowed
                : .deniedProjectNotSelected(agent: resolvedName, projectID: projectID)
        case .sessions:
            guard let sessionID, !sessionID.isEmpty else {
                return .deniedSessionMissing(agent: resolvedName)
            }
            return value.sessionIDs.contains(sessionID)
                ? .allowed
                : .deniedSessionNotSelected(agent: resolvedName, sessionID: sessionID)
        }
    }

    /// 该 Agent 在该项目 / 会话下产生的事件是否允许上传；也决定该 Agent 调用 sync_pull 时是否触发云端回填。
    public func allows(agent: String, projectID: String, sessionID: String?) -> Bool {
        evaluate(agent: agent, projectID: projectID, sessionID: sessionID).isAllowed
    }

    private func canonical(_ agent: String) -> String {
        let rules = rulesLock.withLock { rulesProvider?() ?? [] }
        return AgentName.canonical(agent, customRules: rules) ?? agent
    }
}
