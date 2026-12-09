import Foundation

public struct AgentRule: Codable, Sendable, Equatable, Identifiable {
    public enum MatchKind: String, Codable, Sendable, CaseIterable {
        case exact
        case substring
        case word

        public var displayTitle: String {
            switch self {
            case .exact: return "精确匹配"
            case .substring: return "包含关键词"
            case .word: return "整词匹配"
            }
        }
    }

    public let id: String
    public let agentName: String
    public let matchKind: MatchKind
    public let pattern: String
    public let createdAt: Date

    public init(id: String = UUID().uuidString, agentName: String, matchKind: MatchKind, pattern: String, createdAt: Date = Date()) {
        self.id = id
        self.agentName = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.matchKind = matchKind
        self.pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.createdAt = createdAt
    }
}

public struct AgentResolution: Sendable, Equatable {
    public enum Source: String, Sendable, Codable {
        case customRuleOnClientInfo = "custom_rule(clientInfo.name)"
        case builtInRuleOnClientInfo = "builtin_rule(clientInfo.name)"
        case customRuleOnArgument = "custom_rule(agent_name)"
        case builtInRuleOnArgument = "builtin_rule(agent_name)"
        case fallbackArgument = "unrecognized(fallback:agent_name)"
        case fallbackClientInfo = "unrecognized(fallback:clientInfo.name)"
        case unknown = "unknown"
    }

    public let rawClientName: String?
    public let reportedAgentName: String?
    public let resolvedAgent: String
    public let isRecognized: Bool
    public let clientInfoRecognized: Bool
    public let source: Source
    public let matchedRule: String?

    public init(
        rawClientName: String?,
        reportedAgentName: String?,
        resolvedAgent: String,
        isRecognized: Bool,
        clientInfoRecognized: Bool,
        source: Source,
        matchedRule: String?
    ) {
        self.rawClientName = rawClientName
        self.reportedAgentName = reportedAgentName
        self.resolvedAgent = resolvedAgent
        self.isRecognized = isRecognized
        self.clientInfoRecognized = clientInfoRecognized
        self.source = source
        self.matchedRule = matchedRule
    }
}

/// Agent 名称的唯一归一化入口，策略存储、偏好设置和 MCP 服务都用它。
public enum AgentName {
    public static let builtInKnown = [
        "Codex", "Claude", "Antigravity", "Cursor", "Gemini CLI", "GitHub Copilot", "opencode", "Amp", "Pi"
    ]

    /// 兼容旧名。
    public static var known: [String] { builtInKnown }

    /// 内置识别规则，按顺序匹配，先到先得。
    /// - substrings：足够独特的名字，用包含匹配（"codex-mcp-client"、"gpt-5-codex" → Codex）。
    /// - words：很短、容易误中的名字，必须是独立的词（按非字母数字切分），
    ///   避免 "example" 被当成 Amp、"api" / "copilot" 被当成 Pi。
    private static let builtInRules: [(agent: String, substrings: [String], words: [String])] = [
        ("Codex", ["codex"], []),
        ("Claude", ["claude"], []),
        // Antigravity 必须排在 Gemini CLI 前面：它的客户端名里可能也带 gemini。
        ("Antigravity", ["antigravity"], []),
        ("Cursor", ["cursor"], []),
        ("Gemini CLI", ["gemini"], []),
        ("opencode", ["opencode"], []),
        ("Amp", ["ampcode"], ["amp"]),
        ("Pi", ["pi-coding-agent", "pi-agent"], ["pi"]),
        // VS Code 里的 Copilot Agent 以 "Visual Studio Code" 的身份连接 MCP；
        // 放在具体 Agent 后面兜底，避免 "amp-vscode" / "opencode-vscode" 等扩展被误判为 Copilot。
        ("GitHub Copilot", ["copilot", "visual studio code", "vscode"], [])
    ]

    /// 自定义规则排在内置规则前执行。
    public static func match(_ raw: String?, customRules: [AgentRule] = []) -> (agent: String, isCustom: Bool, ruleSummary: String)? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let value = trimmed.lowercased()
        let words = Set(value.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))

        for rule in customRules {
            let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !pattern.isEmpty, !rule.agentName.isEmpty else { continue }
            switch rule.matchKind {
            case .exact:
                if value == pattern { return (rule.agentName, true, "exact:\(pattern)") }
            case .substring:
                if value.contains(pattern) { return (rule.agentName, true, "substring:\(pattern)") }
            case .word:
                if words.contains(pattern) { return (rule.agentName, true, "word:\(pattern)") }
            }
        }

        for rule in builtInRules {
            if let hit = rule.substrings.first(where: { value.contains($0) }) {
                return (rule.agent, false, "substring:\(hit)")
            }
            if let hit = rule.words.first(where: { words.contains($0) }) {
                return (rule.agent, false, "word:\(hit)")
            }
        }
        return nil
    }

    /// 把 MCP clientInfo.name 或模型自报的 agent_name 归一化为策略里的名字。无法识别时返回 nil。
    public static func canonical(_ raw: String?, customRules: [AgentRule] = []) -> String? {
        match(raw, customRules: customRules)?.agent
    }

    /// 完整解析：只要客户端上报了非空的 `clientInfo.name` 但未命中任何规则，
    /// 绝不回退匹配模型自报的 `agent_name`（防止未知客户端冒用已授权 Agent 的云同步权限）。
    /// 仅当没有 `clientInfo.name`（如 Pi 的无状态 curl 调用）时才按 `agent_name` 识别。
    public static func resolve(clientName: String?, reportedAgent: String?, customRules: [AgentRule] = []) -> AgentResolution {
        let rawClient = clientName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let rawAgent = reportedAgent?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        if let rawClient {
            if let hit = match(rawClient, customRules: customRules) {
                return AgentResolution(
                    rawClientName: rawClient,
                    reportedAgentName: rawAgent,
                    resolvedAgent: hit.agent,
                    isRecognized: true,
                    clientInfoRecognized: true,
                    source: hit.isCustom ? .customRuleOnClientInfo : .builtInRuleOnClientInfo,
                    matchedRule: hit.ruleSummary
                )
            }
            return AgentResolution(
                rawClientName: rawClient,
                reportedAgentName: rawAgent,
                resolvedAgent: rawClient,
                isRecognized: false,
                clientInfoRecognized: false,
                source: .fallbackClientInfo,
                matchedRule: nil
            )
        }
        if let hit = match(rawAgent, customRules: customRules) {
            return AgentResolution(
                rawClientName: nil,
                reportedAgentName: rawAgent,
                resolvedAgent: hit.agent,
                isRecognized: true,
                clientInfoRecognized: false,
                source: hit.isCustom ? .customRuleOnArgument : .builtInRuleOnArgument,
                matchedRule: hit.ruleSummary
            )
        }
        if let rawAgent {
            return AgentResolution(
                rawClientName: nil,
                reportedAgentName: rawAgent,
                resolvedAgent: rawAgent,
                isRecognized: false,
                clientInfoRecognized: false,
                source: .fallbackArgument,
                matchedRule: nil
            )
        }
        return AgentResolution(
            rawClientName: nil,
            reportedAgentName: nil,
            resolvedAgent: "unknown",
            isRecognized: false,
            clientInfoRecognized: false,
            source: .unknown,
            matchedRule: nil
        )
    }

    /// 返回所有已知 Agent（内置列表 + 自定义规则中出现的新 Agent，去重保序）。
    public static func allKnownAgents(customRules: [AgentRule]) -> [String] {
        var result = builtInKnown
        var seen = Set(builtInKnown)
        for rule in customRules where !rule.agentName.isEmpty && !seen.contains(rule.agentName) {
            seen.insert(rule.agentName)
            result.append(rule.agentName)
        }
        return result
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
