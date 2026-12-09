import Foundation

public struct ContextEvent: Codable, Sendable, Equatable {
    public let type: String
    public let eventID: String
    public let projectID: String
    public let projectPath: String?
    public let machineID: String
    public let agentName: String
    public let sessionID: String?
    public let threadID: String?
    public let parentSessionID: String?
    public let isMainThread: Bool
    public let repoRemote: String?
    public let branch: String?
    public let commitSHA: String?
    public let summary: String
    public let filesChanged: [String]
    public let nextSteps: String
    public let createdAt: Date

    public enum CodingKeys: String, CodingKey {
        case type
        case eventID = "event_id"
        case projectID = "project_id"
        case projectPath = "project_path"
        case machineID = "machine_id"
        case agentName = "agent_name"
        case sessionID = "session_id"
        case threadID = "thread_id"
        case parentSessionID = "parent_session_id"
        case isMainThread = "is_main_thread"
        case repoRemote = "repo_remote"
        case branch
        case commitSHA = "commit_sha"
        case summary
        case filesChanged = "files_changed"
        case nextSteps = "next_steps"
        case createdAt = "created_at"
    }

    public init(
        type: String,
        eventID: String,
        projectID: String,
        projectPath: String?,
        machineID: String,
        agentName: String,
        sessionID: String?,
        threadID: String?,
        parentSessionID: String?,
        isMainThread: Bool,
        repoRemote: String?,
        branch: String?,
        commitSHA: String?,
        summary: String,
        filesChanged: [String],
        nextSteps: String,
        createdAt: Date
    ) {
        self.type = type
        self.eventID = eventID
        self.projectID = projectID
        self.projectPath = projectPath
        self.machineID = machineID
        self.agentName = agentName
        self.sessionID = sessionID
        self.threadID = threadID
        self.parentSessionID = parentSessionID
        self.isMainThread = isMainThread
        self.repoRemote = repoRemote
        self.branch = branch
        self.commitSHA = commitSHA
        self.summary = summary
        self.filesChanged = filesChanged
        self.nextSteps = nextSteps
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? "context.event"
        eventID = try container.decode(String.self, forKey: .eventID)
        projectID = try container.decode(String.self, forKey: .projectID)
        projectPath = try container.decodeIfPresent(String.self, forKey: .projectPath)
        machineID = try container.decodeIfPresent(String.self, forKey: .machineID) ?? ""
        agentName = try container.decodeIfPresent(String.self, forKey: .agentName) ?? "unknown"
        // 空字符串一律视为“没有”：避免远端的 "session_id": "" 在本机注册出一条幽灵会话。
        func optional(_ key: CodingKeys) throws -> String? {
            guard let value = try container.decodeIfPresent(String.self, forKey: key), !value.isEmpty else { return nil }
            return value
        }
        sessionID = try optional(.sessionID)
        threadID = try optional(.threadID)
        parentSessionID = try optional(.parentSessionID)
        if let boolVal = try? container.decodeIfPresent(Bool.self, forKey: .isMainThread) {
            isMainThread = boolVal
        } else if let intVal = try? container.decodeIfPresent(Int.self, forKey: .isMainThread) {
            isMainThread = intVal != 0
        } else {
            isMainThread = parentSessionID == nil
        }
        repoRemote = try container.decodeIfPresent(String.self, forKey: .repoRemote)
        branch = try container.decodeIfPresent(String.self, forKey: .branch)
        commitSHA = try container.decodeIfPresent(String.self, forKey: .commitSHA)
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        if let array = try? container.decodeIfPresent([String].self, forKey: .filesChanged) {
            filesChanged = array
        } else if let jsonString = try? container.decodeIfPresent(String.self, forKey: .filesChanged),
                  let data = jsonString.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode([String].self, from: data) {
            filesChanged = parsed
        } else {
            filesChanged = []
        }
        nextSteps = try container.decodeIfPresent(String.self, forKey: .nextSteps) ?? ""
        if let date = try? container.decode(Date.self, forKey: .createdAt) {
            createdAt = date
        } else if let text = try? container.decode(String.self, forKey: .createdAt) {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let standard = ISO8601DateFormatter()
            standard.formatOptions = [.withInternetDateTime]
            createdAt = fractional.date(from: text) ?? standard.date(from: text) ?? Date()
        } else {
            createdAt = Date()
        }
    }

    /// 上传到云端 / 广播给其它机器的副本，去掉一切本机路径（会暴露用户名和目录结构，其它机器也用不上）：
    /// - project_path 置空；
    /// - 指向本机路径的 git 远程（如 git clone /Users/x/repo、file:///…）置空；
    /// - files_changed 中的绝对路径改为相对项目根目录；不在项目内的改为以 ~ 开头。
    public func forUpload() -> ContextEvent {
        ContextEvent(
            type: type,
            eventID: eventID,
            projectID: projectID,
            projectPath: nil,
            machineID: machineID,
            agentName: agentName,
            sessionID: sessionID,
            threadID: threadID,
            parentSessionID: parentSessionID,
            isMainThread: isMainThread,
            repoRemote: repoRemote.flatMap { Self.isLocalPath($0) ? nil : $0 },
            branch: branch,
            commitSHA: commitSHA,
            summary: summary,
            filesChanged: filesChanged.map { Self.redact($0, root: projectPath) },
            nextSteps: nextSteps,
            createdAt: createdAt
        )
    }

    public static func isLocalPath(_ value: String) -> Bool {
        value.hasPrefix("/") || value.hasPrefix("~") || value.lowercased().hasPrefix("file:")
    }

    public static func redact(_ path: String, root: String?) -> String {
        guard path.hasPrefix("/") || path.hasPrefix("~") else { return path }
        let expanded = (path as NSString).expandingTildeInPath
        if let root, !root.isEmpty {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if expanded.hasPrefix(prefix) { return String(expanded.dropFirst(prefix.count)) }
        }
        let home = NSHomeDirectory()
        if expanded == home || expanded.hasPrefix(home + "/") { return "~" + expanded.dropFirst(home.count) }
        return (expanded as NSString).lastPathComponent
    }
}

/// 本机的匿名标识：首次启动随机生成并持久化。
/// 取代 Host.current().localizedName —— 后者可能因 DNS 查询阻塞数秒，且会把电脑名（常含真实姓名）上传到云端。
public enum MachineIdentity {
    public static func id(defaults: UserDefaults = .standard) -> String {
        let key = AppConstants.machineIDDefaultsKey
        if let existing = defaults.string(forKey: key), !existing.isEmpty { return existing }
        let generated = "mac-" + UUID().uuidString.lowercased().prefix(12)
        defaults.set(generated, forKey: key)
        return generated
    }

    public static var current: String { id(defaults: .standard) }
}

public enum JSONValue: Codable, Sendable, Equatable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON") }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public func string(_ key: String) -> String? {
        guard case let .object(value) = self, case let .string(result)? = value[key] else { return nil }
        return result
    }

    public func number(_ key: String) -> Int? {
        guard case let .object(value) = self, case let .number(result)? = value[key] else { return nil }
        return Int(result)
    }

    public func object(_ key: String) -> [String: JSONValue]? {
        guard case let .object(value) = self, case let .object(result)? = value[key] else { return nil }
        return result
    }

    public func array(_ key: String) -> [JSONValue]? {
        guard case let .object(value) = self, case let .array(result)? = value[key] else { return nil }
        return result
    }

    /// JSON-RPC 的 id 只能是字符串或数字。
    public var isValidRequestID: Bool {
        switch self { case .string, .number: return true; default: return false }
    }
}

public struct DeletionEvent: Codable, Sendable, Equatable {
    public let type: String
    public let eventID: String
    public let projectID: String
    public let sessionID: String?
    public let scope: String
    public let createdAt: Date
    public var machineID: String

    public init(
        eventID: String,
        projectID: String,
        sessionID: String?,
        scope: String,
        createdAt: Date,
        machineID: String = MachineIdentity.current
    ) {
        self.type = "context.delete"
        self.eventID = eventID
        self.projectID = projectID
        self.sessionID = sessionID
        self.scope = scope
        self.createdAt = createdAt
        self.machineID = machineID
    }

    public enum CodingKeys: String, CodingKey {
        case type
        case eventID = "event_id"
        case projectID = "project_id"
        case sessionID = "session_id"
        case scope
        case createdAt = "created_at"
        case machineID = "machine_id"
    }
}

public struct DeletionRequest: Sendable, Equatable {
    public let requestID: String
    public let projectID: String
    public let sessionID: String?
    public let projectPath: String?
    public let scope: String

    public init(requestID: String, projectID: String, sessionID: String?, projectPath: String?, scope: String) {
        self.requestID = requestID
        self.projectID = projectID
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.scope = scope
    }
}

public extension JSONEncoder {
    static var contextSync: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    static var contextSyncPretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

public extension JSONDecoder {
    static var contextSync: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
