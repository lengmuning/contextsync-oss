import Foundation
import Network

public struct SyncStatusReport: Codable, Sendable, Equatable {
    public struct RelayInfo: Codable, Sendable, Equatable {
        public let status: String
        public let endpoint: String
        public let port: UInt16
    }

    public struct ClientInfo: Codable, Sendable, Equatable {
        public let rawClientName: String?
        public let reportedAgentName: String?
        public let identifiedAgent: String
        public let recognized: Bool
        public let clientInfoRecognized: Bool
        public let matchSource: String
        public let matchedRule: String?

        public enum CodingKeys: String, CodingKey {
            case rawClientName = "raw_client_name"
            case reportedAgentName = "reported_agent_name"
            case identifiedAgent = "identified_agent"
            case recognized
            case clientInfoRecognized = "client_info_recognized"
            case matchSource = "match_source"
            case matchedRule = "matched_rule"
        }
    }

    public struct CloudSyncInfo: Codable, Sendable, Equatable {
        public let workerConfigured: Bool
        public let targetWorker: String?
        public let connectedProjects: Int
        public let pendingUploads: Int
        public let lastError: String?
        public let configurationProblem: String?
        public let agentPolicyEnabled: Bool
        public let agentPolicyScope: String
        public let projectID: String?
        public let effectiveSyncAllowed: Bool?
        public let reason: String

        public enum CodingKeys: String, CodingKey {
            case workerConfigured = "worker_configured"
            case targetWorker = "target_worker"
            case connectedProjects = "connected_projects"
            case pendingUploads = "pending_uploads"
            case lastError = "last_error"
            case configurationProblem = "configuration_problem"
            case agentPolicyEnabled = "agent_policy_enabled"
            case agentPolicyScope = "agent_policy_scope"
            case projectID = "project_id"
            case effectiveSyncAllowed = "effective_sync_allowed"
            case reason
        }
    }

    public let relay: RelayInfo
    public let client: ClientInfo
    public let cloudSync: CloudSyncInfo
    public let summary: String

    public enum CodingKeys: String, CodingKey {
        case relay
        case client
        case cloudSync = "cloud_sync"
        case summary
    }
}

/// 本机 MCP 服务（Streamable HTTP，仅 JSON 响应，不提供 SSE）。
public final class LocalMCPServer: @unchecked Sendable {
    private let store: SQLiteStore
    private let listener: NWListener
    private let ioQueue = DispatchQueue(label: "dev.contextsync.oss.mcp.io")
    private let handlerQueue = DispatchQueue(label: "dev.contextsync.oss.mcp.handler", attributes: .concurrent)
    private let policyStore: SyncPolicyStore
    private let cloud: CloudSyncClient?
    private let defaults: UserDefaults
    public let port: UInt16
    public var onDeletionRequest: (@Sendable (DeletionRequest) -> Void)?

    private let sessionLock = NSLock()
    private var sessions: [String: ClientSession] = [:]
    private static let maxSessions = 256
    private static let maxBodyBytes = 1 << 20
    private static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private struct ClientSession {
        let clientName: String?
        let createdAt: Date
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private struct HTTPResponse {
        var status: Int
        var headers: [String: String] = [:]
        var body: Data = Data()

        static func json(_ data: Data, status: Int = 200, headers: [String: String] = [:]) -> HTTPResponse {
            var all = headers; all["Content-Type"] = "application/json"
            return HTTPResponse(status: status, headers: all, body: data)
        }
        static func error(_ status: Int, _ message: String, headers: [String: String] = [:]) -> HTTPResponse {
            json(Data("{\"error\":\"\(message)\"}".utf8), status: status, headers: headers)
        }
    }

    private struct ToolError: Error { let message: String }

    public init(
        store: SQLiteStore,
        policyStore: SyncPolicyStore,
        cloud: CloudSyncClient? = nil,
        port: UInt16 = AppConstants.resolvedPort(),
        defaults: UserDefaults = .standard
    ) throws {
        self.store = store
        self.policyStore = policyStore
        self.cloud = cloud
        self.port = port
        self.defaults = defaults
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: parameters)
    }

    public var endpointURL: String { "http://127.0.0.1:\(port)/mcp" }

    private var listenerFailure: String?
    public var failureDescription: String? { sessionLock.withLock { listenerFailure } }

    public func start() {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case let .failed(error):
                NSLog("ContextSync OSS MCP listener failed: %@", error.localizedDescription)
                let message: String
                if case let .posix(code) = error, code == .EADDRINUSE {
                    message = "端口 \(self.port) 已被占用"
                } else {
                    message = error.localizedDescription
                }
                self.sessionLock.withLock { self.listenerFailure = message }
            case .ready:
                self.sessionLock.withLock { self.listenerFailure = nil }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: ioQueue)
    }

    public func stop() {
        listener.cancel()
    }

    // MARK: - HTTP

    private func accept(_ connection: NWConnection) {
        connection.start(queue: ioQueue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer; if let data { buffer.append(data) }
            if buffer.count > Self.maxBodyBytes + 16 * 1024 { self.send(.error(413, "request too large"), on: connection); return }
            if let separator = buffer.range(of: Data("\r\n\r\n".utf8)) {
                guard let head = String(data: buffer[..<separator.lowerBound], encoding: .utf8) else { self.send(.error(400, "bad request"), on: connection); return }
                let lines = head.components(separatedBy: "\r\n")
                let requestLine = lines[0].split(separator: " ")
                guard requestLine.count >= 2 else { self.send(.error(400, "bad request"), on: connection); return }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                let method = String(requestLine[0]).uppercased()
                let path = String(requestLine[1].split(separator: "?", maxSplits: 1).first ?? "")
                let body = buffer[separator.upperBound...]
                let length: Int
                if let raw = headers["content-length"] {
                    guard let parsed = Int(raw), parsed >= 0 else { self.send(.error(400, "bad content-length"), on: connection); return }
                    length = parsed
                } else if method == "POST" {
                    self.send(.error(411, "content-length required"), on: connection); return
                } else {
                    length = 0
                }
                if length > Self.maxBodyBytes { self.send(.error(413, "request too large"), on: connection); return }
                if body.count >= length {
                    let request = HTTPRequest(method: method, path: path, headers: headers, body: Data(body.prefix(length)))
                    self.handlerQueue.async { self.send(self.route(request), on: connection) }
                    return
                }
            }
            if isComplete || error != nil { connection.cancel(); return }
            self.receive(connection, buffer: buffer)
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        let reasons = [200: "OK", 202: "Accepted", 204: "No Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 411: "Length Required", 413: "Payload Too Large"]
        var head = "HTTP/1.1 \(response.status) \(reasons[response.status] ?? "Status")\r\n"
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        connection.send(
            content: Data(head.utf8) + response.body,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { _ in connection.cancel() }
        )
    }

    private func route(_ request: HTTPRequest) -> HTTPResponse {
        if let reason = rejectionReason(headers: request.headers) { return .error(403, reason) }
        guard request.path == "/mcp" || request.path == "/mcp/" else { return .error(404, "not found") }
        switch request.method {
        case "POST": return handlePost(request)
        case "DELETE":
            if let id = request.headers["mcp-session-id"] { sessionLock.withLock { _ = sessions.removeValue(forKey: id) } }
            return HTTPResponse(status: 204)
        default:
            return .error(405, "method not allowed", headers: ["Allow": "POST, DELETE"])
        }
    }

    private func rejectionReason(headers: [String: String]) -> String? {
        guard let host = headers["host"], Self.isLoopbackHost(host) else { return "invalid host" }
        if let origin = headers["origin"] {
            guard origin != "null", let host = URLComponents(string: origin)?.host, Self.isLoopbackHost(host) else { return "invalid origin" }
        }
        return nil
    }

    private static func isLoopbackHost(_ value: String) -> Bool {
        var host = value.lowercased()
        if host.hasPrefix("[") { host = String(host.dropFirst().prefix(while: { $0 != "]" })) }
        else if let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    // MARK: - JSON-RPC

    private func handlePost(_ request: HTTPRequest) -> HTTPResponse {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: request.body) else {
            return .json(encode(rpcError(id: .null, code: -32700, message: "Parse error")), status: 400)
        }
        let sessionKey = request.headers["mcp-session-id"]
        switch json {
        case let .object(object):
            let (response, headers) = handleMessage(object, sessionKey: sessionKey, inBatch: false)
            guard let response else { return HTTPResponse(status: 202) }
            return .json(encode(response), headers: headers)
        case let .array(items):
            guard !items.isEmpty else { return .json(encode(rpcError(id: .null, code: -32600, message: "Invalid request: empty batch")), status: 400) }
            let responses = items.compactMap { item -> JSONValue? in
                guard case let .object(object) = item else { return rpcError(id: .null, code: -32600, message: "Invalid request") }
                return handleMessage(object, sessionKey: sessionKey, inBatch: true).response
            }
            return responses.isEmpty ? HTTPResponse(status: 202) : .json(encode(.array(responses)))
        default:
            return .json(encode(rpcError(id: .null, code: -32600, message: "Invalid request")), status: 400)
        }
    }

    private func handleMessage(_ object: [String: JSONValue], sessionKey: String?, inBatch: Bool) -> (response: JSONValue?, headers: [String: String]) {
        guard case let .string(method)? = object["method"] else {
            if object["result"] != nil || object["error"] != nil { return (nil, [:]) }
            return (rpcError(id: object["id"] ?? .null, code: -32600, message: "Invalid request"), [:])
        }
        guard let id = object["id"] else { return (nil, [:]) }
        guard id.isValidRequestID else { return (rpcError(id: .null, code: -32600, message: "Invalid request: id must be a string or number"), [:]) }
        let params = object["params"]
        let client = sessionKey.flatMap { key in sessionLock.withLock { sessions[key] } }

        switch method {
        case "initialize":
            if inBatch { return (rpcError(id: id, code: -32600, message: "initialize must not be part of a batch"), [:]) }
            let sessionID = UUID().uuidString
            let rawClientName = params?.object("clientInfo")?["name"].flatMap {
                if case let .string(v) = $0 {
                    let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
                return nil
            }
            sessionLock.withLock {
                if sessions.count >= Self.maxSessions, let oldest = sessions.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                    sessions.removeValue(forKey: oldest)
                }
                sessions[sessionID] = ClientSession(clientName: rawClientName, createdAt: Date())
            }
            if let rawClientName, AgentName.match(rawClientName, customRules: store.customRules()) == nil {
                if (try? store.recordUnknownClient(clientName: rawClientName, reportedAgent: nil)) == true {
                    notifyUnknownClientsChanged()
                }
            }
            let requested = params?.string("protocolVersion") ?? ""
            let version = Self.supportedProtocolVersions.contains(requested) ? requested : Self.supportedProtocolVersions[0]
            let result: JSONValue = .object([
                "protocolVersion": .string(version),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string(AppConstants.appDisplayName), "version": .string(AppConstants.appVersion)]),
                "instructions": .string(Self.instructions)
            ])
            return (rpcResult(id: id, result), ["Mcp-Session-Id": sessionID])
        case "ping":
            return (rpcResult(id: id, .object([:])), [:])
        case "tools/list":
            return (rpcResult(id: id, .object(["tools": .array(toolDefinitions())])), [:])
        case "tools/call":
            guard let name = params?.string("name") else { return (rpcError(id: id, code: -32602, message: "Missing tool name"), [:]) }
            let arguments = params?.object("arguments") ?? [:]
            do {
                guard let result = try callTool(name: name, arguments: arguments, clientName: client?.clientName) else {
                    return (rpcError(id: id, code: -32602, message: "Unknown tool: \(name)"), [:])
                }
                return (rpcResult(id: id, textResult(result)), [:])
            } catch let error as ToolError {
                return (rpcResult(id: id, textResult(error.message, isError: true)), [:])
            } catch {
                return (rpcResult(id: id, textResult("internal error: \(error)", isError: true)), [:])
            }
        default:
            return (rpcError(id: id, code: -32601, message: "Method not found"), [:])
        }
    }

    private static let instructions = """
    ContextSync OSS shares project context across coding agents (Codex, Claude, Cursor, Gemini CLI, GitHub Copilot, opencode, Amp, Antigravity and others). \
    Before editing code or answering project-specific questions, call sync_pull with project_path set to the absolute path of the repository or working directory \
    to read recent cross-agent decisions, changed files, and next steps. After meaningful edits or decisions, call sync_push with project_path, summary, \
    files_changed (paths relative to the project root), and next_steps. agent_name is optional; the server identifies the client automatically. \
    If your client has a stable conversation or session id, pass it as session_id on sync_push / sync_pull (and session_register for sub-agents with parent_session_id); \
    the user may choose to sync only selected sessions.
    """

    private func toolDefinitions() -> [JSONValue] {
        [
            tool("project_register", "Bind a project folder", properties: ["project_path": "string", "project_id": "string", "display_name": "string"]),
            tool("session_register", "Register a root or child session", properties: ["project_path": "string", "project_id": "string", "session_id": "string", "agent_name": "string", "thread_id": "string", "parent_session_id": "string", "is_main_thread": "boolean"]),
            tool("sync_push", "Store a context event (decision, change summary, next steps) for other agents", properties: ["project_path": "string", "project_id": "string", "agent_name": "string", "summary": "string", "files_changed": "array", "next_steps": "string", "session_id": "string", "thread_id": "string", "parent_session_id": "string", "is_main_thread": "boolean", "branch": "string", "commit_sha": "string", "event_id": "string"], required: ["summary"]),
            tool("sync_pull", "Read recent cross-agent context events for a project. Pass project_path or project_id.", properties: ["project_path": "string", "project_id": "string", "agent_name": "string", "session_id": "string", "limit": "number"]),
            tool("project_delete_request", "Ask the user to delete a project's context", properties: ["project_path": "string", "project_id": "string"]),
            tool("session_delete_request", "Ask the user to delete a session's context", properties: ["project_path": "string", "project_id": "string", "session_id": "string"], required: ["session_id"]),
            tool("sync_status", "Show local relay status, client identification details, and cloud sync status", properties: ["project_path": "string", "project_id": "string", "session_id": "string", "agent_name": "string"])
        ]
    }

    private func tool(_ name: String, _ description: String, properties: [String: String] = [:], required: [String] = []) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("object")]
        var propMap: [String: JSONValue] = [:]
        for (key, typeName) in properties {
            propMap[key] = typeName == "array"
                ? .object(["type": .string("array"), "items": .object(["type": .string("string")])])
                : .object(["type": .string(typeName)])
        }
        schema["properties"] = .object(propMap)
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        return .object(["name": .string(name), "description": .string(description), "inputSchema": .object(schema)])
    }

    // MARK: - Tools

    private func requireProject(_ arguments: [String: JSONValue]) throws -> (id: String, path: String?, remote: String?) {
        let requestedID = string(arguments["project_id"])
        var projectPath = string(arguments["project_path"])
        guard requestedID != nil || projectPath != nil else { throw ToolError(message: "project_path or project_id is required") }
        if let raw = projectPath {
            let expanded = (raw as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else {
                throw ToolError(message: "project_path must be an absolute path (got \"\(raw)\"). Pass the full path of the repository, e.g. /Users/you/code/project.")
            }
            projectPath = expanded
        }
        return ProjectIdentity.resolve(projectPath: projectPath, requestedID: requestedID)
    }

    private func callTool(name: String, arguments: [String: JSONValue], clientName: String?) throws -> String? {
        let resolution = AgentName.resolve(
            clientName: clientName,
            reportedAgent: string(arguments["agent_name"]),
            customRules: store.customRules()
        )
        if let rawClient = resolution.rawClientName, !resolution.clientInfoRecognized {
            if (try? store.recordUnknownClient(clientName: rawClient, reportedAgent: resolution.reportedAgentName)) == true {
                notifyUnknownClientsChanged()
            }
        }
        let agent = resolution.resolvedAgent

        switch name {
        case "project_register":
            let identity = try requireProject(arguments)
            try store.registerProject(id: identity.id, path: identity.path, name: string(arguments["display_name"]), remote: identity.remote)
            notifyDataChanged()
            return "bound project \(identity.id)"

        case "session_register":
            let identity = try requireProject(arguments)
            let sessionID = string(arguments["session_id"]) ?? UUID().uuidString
            let parent = string(arguments["parent_session_id"])
            try store.registerSession(id: sessionID, projectID: identity.id, agent: agent, threadID: string(arguments["thread_id"]), parent: parent, main: bool(arguments["is_main_thread"]) ?? (parent == nil))
            notifyDataChanged()
            return "registered session \(sessionID) for \(agent)"

        case "project_delete_request", "session_delete_request":
            let identity = try requireProject(arguments)
            let isSession = name == "session_delete_request"
            let sessionID = string(arguments["session_id"])
            if isSession && sessionID == nil { throw ToolError(message: "session_id is required") }
            let request = DeletionRequest(requestID: UUID().uuidString, projectID: identity.id, sessionID: isSession ? sessionID : nil, projectPath: identity.path, scope: isSession ? "session" : "project")
            onDeletionRequest?(request)
            return "deletion confirmation requested from the user: \(request.requestID)"

        case "sync_status":
            return try buildSyncStatusReport(arguments: arguments, resolution: resolution)

        case "sync_pull":
            let identity = try requireProject(arguments)
            if identity.path != nil {
                try store.registerProject(id: identity.id, path: identity.path, name: nil, remote: identity.remote)
                notifyDataChanged()
            }
            let limit = arguments["limit"].flatMap({ if case let .number(v) = $0 { return Int(v) }; return nil }) ?? 10
            if policyStore.allows(resolution: resolution, projectID: identity.id, sessionID: string(arguments["session_id"])) {
                cloud?.touch(projectID: identity.id)
                cloud?.backfill(projectID: identity.id, limit: limit, waitFirstTime: true)
            }
            let events = try store.recent(projectID: identity.id, limit: limit)
            return String(data: try JSONEncoder.contextSync.encode(events), encoding: .utf8) ?? "[]"

        case "sync_push":
            let event = try makeEvent(arguments, agent: agent)
            let decision = policyStore.evaluate(resolution: resolution, projectID: event.projectID, sessionID: event.sessionID)
            let allowed = decision.isAllowed
            try store.registerProject(id: event.projectID, path: event.projectPath, name: nil, remote: event.repoRemote)
            if let sessionID = event.sessionID {
                try store.registerSession(id: sessionID, projectID: event.projectID, agent: event.agentName, threadID: event.threadID, parent: event.parentSessionID, main: event.isMainThread, seenAt: event.createdAt)
            }
            try store.insert(event, state: allowed ? .pending : .localOnly)

            let writeReason: String
            if !allowed {
                writeReason = "仅存本机"
            } else if cloud?.isEnabled == true {
                writeReason = "已加入待上传队列"
            } else {
                writeReason = "已授权上云（当前未配置云端 Worker）"
            }
            _ = try? store.appendAudit(AuditEntry(
                action: .write,
                eventID: event.eventID,
                projectID: event.projectID,
                sessionID: event.sessionID,
                agentName: event.agentName,
                clientName: resolution.rawClientName,
                summary: event.summary,
                targetWorker: nil,
                reason: writeReason,
                payload: nil
            ))
            if !allowed {
                _ = try? store.appendAudit(AuditEntry(
                    action: .uploadDenied,
                    eventID: event.eventID,
                    projectID: event.projectID,
                    sessionID: event.sessionID,
                    agentName: event.agentName,
                    clientName: resolution.rawClientName,
                    summary: event.summary,
                    targetWorker: nil,
                    reason: decision.denialReason,
                    payload: nil
                ))
            }

            notifyDataChanged()
            notifyAuditChanged()
            if allowed { cloud?.touch(projectID: event.projectID) }
            let destination = allowed && cloud?.isEnabled == true ? "queued for cloud sync" : "stored locally only"
            return "stored \(event.eventID) for project \(event.projectID) (\(destination))"

        default:
            return nil
        }
    }

    private func buildSyncStatusReport(arguments: [String: JSONValue], resolution: AgentResolution) throws -> String {
        let agent = resolution.resolvedAgent
        let policy = policyStore.policy(for: agent)
        let cloudStatus = cloud?.status()
        let workerConfigured = cloudStatus?.configured ?? false
        let targetWorker = cloudStatus?.targetWorker
        let pendingUploads = cloudStatus?.pendingItems ?? ((try? store.pendingCount()) ?? 0)

        var resolvedProjectID: String?
        if string(arguments["project_id"]) != nil || string(arguments["project_path"]) != nil {
            resolvedProjectID = try requireProject(arguments).id
        }
        let sessionID = string(arguments["session_id"])

        let effectiveAllowed: Bool?
        let syncReason: String
        if !resolution.isRecognized {
            effectiveAllowed = false
            syncReason = SyncPolicyDecision.deniedUnrecognizedClient(
                clientName: resolution.rawClientName ?? resolution.resolvedAgent,
                reportedAgent: resolution.reportedAgentName
            ).denialReason ?? "客户端尚未识别归类，仅存本机"
        } else if let problem = cloudStatus?.configurationProblem {
            effectiveAllowed = false
            syncReason = "云端配置异常：\(problem)"
        } else if !workerConfigured {
            effectiveAllowed = false
            syncReason = "云端 Worker 未配置，所有上下文仅保存本机"
        } else if let error = cloudStatus?.lastError {
            effectiveAllowed = policy.enabled
            syncReason = "云同步连接异常：\(error)"
        } else if let projectID = resolvedProjectID {
            let decision = policyStore.evaluate(agent: agent, projectID: projectID, sessionID: sessionID)
            effectiveAllowed = decision.isAllowed
            syncReason = decision.denialReason ?? "允许上传到云端（\(targetWorker ?? "已配置 Worker")）"
        } else if !policy.enabled {
            effectiveAllowed = false
            syncReason = "Agent「\(agent)」未开启云同步（仅存本机）"
        } else if policy.scope == .all {
            effectiveAllowed = true
            syncReason = "Agent「\(agent)」已开启全量云同步（\(targetWorker ?? "已配置 Worker")）"
        } else {
            effectiveAllowed = nil
            syncReason = "Agent「\(agent)」仅同步\(policy.scope.displayTitle)；传入 project_path/project_id（及 session_id）可检查具体项目的有效同步权限"
        }

        let rawLabel = resolution.rawClientName ?? "未提供"
        let recogLabel = resolution.isRecognized ? "已识别为「\(agent)」(\(resolution.source.rawValue))" : "未识别，暂记为「\(agent)」"
        let summary = "客户端原始名: \(rawLabel) -> \(recogLabel)；云同步: \(syncReason)"

        let report = SyncStatusReport(
            relay: .init(status: "ready", endpoint: endpointURL, port: port),
            client: .init(
                rawClientName: resolution.rawClientName,
                reportedAgentName: resolution.reportedAgentName,
                identifiedAgent: agent,
                recognized: resolution.isRecognized,
                clientInfoRecognized: resolution.clientInfoRecognized,
                matchSource: resolution.source.rawValue,
                matchedRule: resolution.matchedRule
            ),
            cloudSync: .init(
                workerConfigured: workerConfigured,
                targetWorker: targetWorker,
                connectedProjects: cloudStatus?.connectedProjects ?? 0,
                pendingUploads: pendingUploads,
                lastError: cloudStatus?.lastError,
                configurationProblem: cloudStatus?.configurationProblem,
                agentPolicyEnabled: policy.enabled,
                agentPolicyScope: policy.scope.rawValue,
                projectID: resolvedProjectID,
                effectiveSyncAllowed: effectiveAllowed,
                reason: syncReason
            ),
            summary: summary
        )
        let data = try JSONEncoder.contextSyncPretty.encode(report)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func notifyDataChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: ContextSyncNotifications.localDataDidChange, object: nil) }
    }

    private func notifyUnknownClientsChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: ContextSyncNotifications.unknownClientsDidChange, object: nil) }
    }

    private func notifyAuditChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: ContextSyncNotifications.auditLogDidChange, object: nil) }
    }

    private func string(_ value: JSONValue?) -> String? { guard case let .string(value)? = value, !value.isEmpty else { return nil }; return value }
    private func bool(_ value: JSONValue?) -> Bool? { guard case let .bool(value)? = value else { return nil }; return value }

    private func textResult(_ text: String, isError: Bool = false) -> JSONValue {
        var result: [String: JSONValue] = ["content": .array([.object(["type": .string("text"), "text": .string(text)])])]
        if isError { result["isError"] = .bool(true) }
        return .object(result)
    }

    private func makeEvent(_ args: [String: JSONValue], agent: String) throws -> ContextEvent {
        guard let summary = string(args["summary"]) else { throw ToolError(message: "summary is required") }
        let files: [String] = {
            guard case let .array(items)? = args["files_changed"] else { return [] }
            return items.compactMap { if case let .string(v) = $0 { return v }; return nil }
        }()
        let identity = try requireProject(args)
        let parent = string(args["parent_session_id"])
        return ContextEvent(
            type: "context.event",
            eventID: string(args["event_id"]) ?? UUID().uuidString,
            projectID: identity.id,
            projectPath: identity.path,
            machineID: MachineIdentity.id(defaults: defaults),
            agentName: agent,
            sessionID: string(args["session_id"]),
            threadID: string(args["thread_id"]),
            parentSessionID: parent,
            isMainThread: bool(args["is_main_thread"]) ?? (parent == nil),
            repoRemote: identity.remote ?? string(args["repo_remote"]),
            branch: string(args["branch"]),
            commitSHA: string(args["commit_sha"]),
            summary: summary,
            filesChanged: Array(files.prefix(100)),
            nextSteps: string(args["next_steps"]) ?? "",
            createdAt: Date()
        )
    }

    private func rpcResult(id: JSONValue, _ result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    private func rpcError(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(Double(code)), "message": .string(message)])])
    }

    private func encode(_ value: JSONValue) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }
}
