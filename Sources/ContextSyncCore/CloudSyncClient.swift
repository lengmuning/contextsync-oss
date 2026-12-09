import Foundation

/// 与 Cloudflare 的同步客户端。
public final class CloudSyncClient: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    public static let dataDidChange = ContextSyncNotifications.localDataDidChange

    private let store: SQLiteStore
    private let policyStore: SyncPolicyStore
    private let configLoader: @Sendable () -> CloudConfig

    private let configLock = NSLock()
    private var _config: CloudConfig
    public var config: CloudConfig { configLock.withLock { _config } }
    public var isEnabled: Bool { config.isEnabled }

    private let queue = DispatchQueue(label: "dev.contextsync.oss.cloud")
    private var session: URLSession!
    private var rooms: [String: Room] = [:]
    private var timer: DispatchSourceTimer?
    private var lastError: String?
    private var generation = 0

    private var backfillDepth: [String: Int] = [:]
    private var lastBackfillSuccess: [String: Date] = [:]
    private var backfillInFlight: Set<String> = []

    private static let idleTimeout: TimeInterval = 600
    private static let resendAfter: TimeInterval = 30
    private static let backfillInterval: TimeInterval = 60

    private struct InFlightRecord: Sendable {
        let sentAt: Date
        let isDeletion: Bool
        let projectID: String
        let sessionID: String?
        let agentName: String?
        let summary: String
        let targetWorker: String
        let payload: String
    }

    private final class Room: @unchecked Sendable {
        let projectID: String
        var task: URLSessionWebSocketTask?
        var isOpen = false
        var retrySeconds = 2.0
        var reconnectScheduled = false
        var lastActivity = Date()
        var inFlight: [String: InFlightRecord] = [:]
        init(projectID: String) { self.projectID = projectID }
    }

    public init(
        store: SQLiteStore,
        policyStore: SyncPolicyStore,
        configLoader: @escaping @Sendable () -> CloudConfig = { CloudConfig.load() }
    ) {
        self.store = store
        self.policyStore = policyStore
        self.configLoader = configLoader
        self._config = configLoader()
        super.init()
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: delegateQueue)
        NotificationCenter.default.addObserver(forName: SyncPolicyStore.didChange, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.sweepRevoked() }
        }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            self.sweepRevoked()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: .seconds(3))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    // MARK: - 对外接口（任意线程调用）

    public func reconfigure() {
        let fresh = configLoader()
        configLock.withLock { _config = fresh }
        queue.async { [weak self] in
            guard let self else { return }
            self.generation += 1
            for room in self.rooms.values { room.task?.cancel(with: .goingAway, reason: nil); room.task = nil }
            self.rooms.removeAll()
            self.backfillDepth.removeAll()
            self.lastBackfillSuccess.removeAll()
            self.backfillInFlight.removeAll()
            self.lastError = nil
            self.sweepRevoked()
        }
    }

    public func touch(projectID: String) {
        guard isEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let room = self.ensureRoom(projectID)
            room.lastActivity = Date()
            self.flush(room)
        }
    }

    public func enqueueDeletion(_ request: DeletionRequest, at time: Date = Date()) {
        let event = DeletionEvent(eventID: request.requestID, projectID: request.projectID, sessionID: request.sessionID, scope: request.scope, createdAt: time)
        try? store.enqueueDeletion(event)
        touch(projectID: request.projectID)
    }

    public func backfill(projectID: String, limit: Int = 20, waitFirstTime: Bool = false) {
        guard isEnabled else { return }
        let (started, firstTime) = queue.sync { () -> (DispatchSemaphore?, Bool) in
            let first = (backfillDepth[projectID] ?? 0) == 0
            return (startBackfill(projectID: projectID, limit: limit), first)
        }
        if let started, waitFirstTime, firstTime { _ = started.wait(timeout: .now() + 2) }
    }

    public struct Status: Sendable, Equatable {
        public let configured: Bool
        public let source: CloudConfig.Source
        public let connectedProjects: Int
        public let pendingItems: Int
        public let lastError: String?
        public let configurationProblem: String?
        public let targetWorker: String?
    }

    public func status() -> Status {
        let cfg = config
        let (connected, error) = queue.sync { (rooms.values.filter(\.isOpen).count, lastError) }
        return Status(
            configured: cfg.isEnabled,
            source: cfg.source,
            connectedProjects: cfg.isEnabled ? connected : 0,
            pendingItems: cfg.isEnabled ? ((try? store.pendingCount()) ?? 0) : 0,
            lastError: cfg.isEnabled ? error : nil,
            configurationProblem: cfg.configurationProblem,
            targetWorker: cfg.sanitizedWorkerDisplay
        )
    }

    // MARK: - 测试辅助（仅 internal，供 ContextSyncCoreTests 验证完整上传/拒绝/审计链路）

    func sweepRevokedForTesting() {
        queue.sync { self.sweepRevoked() }
    }

    func stagePendingAndPayloadsForTesting(projectID: String) -> [(eventID: String, payload: String)] {
        queue.sync {
            let room = self.rooms[projectID] ?? Room(projectID: projectID)
            self.rooms[projectID] = room
            var sentList: [(String, String)] = []
            self.preparePendingItems(for: room) { id, text in
                sentList.append((id, text))
            }
            return sentList
        }
    }

    func handleIncomingForTesting(data: Data, projectID: String) {
        queue.sync {
            let room = self.rooms[projectID] ?? Room(projectID: projectID)
            self.rooms[projectID] = room
            self.handleIncoming(data, room: room)
        }
    }

    func simulateDisconnectForTesting(projectID: String) {
        queue.sync {
            self.rooms[projectID]?.isOpen = false
            self.rooms[projectID]?.inFlight.removeAll()
        }
    }

    // MARK: - 以下全部在 queue 上执行

    private func tick() {
        let cfg = config
        guard cfg.isEnabled else { return }
        let pendingProjects = (try? store.pendingProjects()) ?? []
        var wanted = pendingProjects
        if let pinned = cfg.pinnedProjectID { wanted.insert(pinned) }
        for projectID in wanted { ensureRoom(projectID) }
        for room in rooms.values { flush(room) }
        let now = Date()
        for (projectID, room) in rooms where projectID != cfg.pinnedProjectID
            && !pendingProjects.contains(projectID)
            && now.timeIntervalSince(room.lastActivity) > Self.idleTimeout {
            room.task?.cancel(with: .goingAway, reason: nil)
            room.task = nil
            rooms[projectID] = nil
        }
    }

    private func sweepRevoked() {
        let worker = config.sanitizedWorkerDisplay
        var revokedIDs: [String] = []
        var auditAdded = false
        for event in (try? store.allPending()) ?? [] {
            let decision = policyStore.evaluate(agent: event.agentName, projectID: event.projectID, sessionID: event.sessionID)
            guard !decision.isAllowed else { continue }
            revokedIDs.append(event.eventID)
            let wasSent = store.wasEverSent(eventID: event.eventID)
            let prefix = wasSent
                ? "同步授权已撤销，停止重发（注：此前已向云端发送过该记录但未收到确认）"
                : "上传前同步授权已撤销（数据未离开本机）"
            let reason = "\(prefix)：\(decision.denialReason ?? "未授权")"
            _ = try? store.appendAudit(AuditEntry(
                action: .uploadDenied,
                eventID: event.eventID,
                projectID: event.projectID,
                sessionID: event.sessionID,
                agentName: event.agentName,
                clientName: nil,
                summary: event.summary,
                targetWorker: worker,
                reason: reason,
                payload: nil
            ))
            auditAdded = true
        }
        try? store.setState(.localOnly, eventIDs: revokedIDs)
        if auditAdded { notifyAuditChanged() }
    }

    @discardableResult
    private func ensureRoom(_ projectID: String) -> Room {
        if let room = rooms[projectID] { return room }
        let room = Room(projectID: projectID)
        rooms[projectID] = room
        connect(room)
        return room
    }

    private func connect(_ room: Room) {
        let cfg = config
        guard let baseURL = cfg.wsURL, let token = cfg.token, var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return }
        var items = (components.queryItems ?? []).filter { $0.name != "project_id" }
        items.append(URLQueryItem(name: "project_id", value: room.projectID))
        components.queryItems = items
        guard let url = components.url else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        room.task = task
        room.isOpen = false
        room.inFlight.removeAll()
        task.resume()
        receive(room, task)
    }

    private func receive(_ room: Room, _ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self, room.task === task else { return }
            switch result {
            case let .success(.string(text)):
                if let data = text.data(using: .utf8) { self.handleIncoming(data, room: room) }
                self.receive(room, task)
            case let .success(.data(data)):
                self.handleIncoming(data, room: room)
                self.receive(room, task)
            case .success:
                self.receive(room, task)
            case .failure:
                self.connectionLost(room, task)
            }
        }
    }

    private func connectionLost(_ room: Room, _ task: URLSessionWebSocketTask) {
        guard room.task === task else { return }
        task.cancel()
        room.task = nil
        room.isOpen = false
        room.inFlight.removeAll()
        guard rooms[room.projectID] === room, !room.reconnectScheduled else { return }
        room.reconnectScheduled = true
        let delay = room.retrySeconds
        room.retrySeconds = min(room.retrySeconds * 2, 60)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.rooms[room.projectID] === room else { return }
            room.reconnectScheduled = false
            self.connect(room)
        }
    }

    private func preparePendingItems(for room: Room, deliver: (String, String) -> Void) {
        let now = Date()
        let encoder = JSONEncoder.contextSync
        let worker = config.sanitizedWorkerDisplay ?? config.wsURL?.absoluteString ?? "unknown-worker"
        var auditAdded = false
        func needsSend(_ id: String) -> Bool {
            room.inFlight[id].map { now.timeIntervalSince($0.sentAt) > Self.resendAfter } ?? true
        }

        for deletion in (try? store.pendingDeletions(projectID: room.projectID)) ?? [] where needsSend(deletion.eventID) {
            if let data = try? encoder.encode(deletion), let text = String(data: data, encoding: .utf8) {
                let summary = deletion.scope == "project" ? "删除项目云端上下文" : "删除会话云端上下文"
                let isRetry = store.wasEverSent(eventID: deletion.eventID)
                try? store.markSent(eventID: deletion.eventID, at: now)
                room.inFlight[deletion.eventID] = InFlightRecord(
                    sentAt: now,
                    isDeletion: true,
                    projectID: deletion.projectID,
                    sessionID: deletion.sessionID,
                    agentName: nil,
                    summary: summary,
                    targetWorker: worker,
                    payload: text
                )
                _ = try? store.appendAudit(AuditEntry(
                    action: .uploadSent,
                    eventID: deletion.eventID,
                    projectID: deletion.projectID,
                    sessionID: deletion.sessionID,
                    agentName: nil,
                    clientName: nil,
                    summary: summary,
                    targetWorker: worker,
                    reason: isRetry ? "超时未收到确认，重新发往云端（待确认）" : "已发往云端 Worker，等待确认",
                    payload: text
                ))
                auditAdded = true
                deliver(deletion.eventID, text)
            }
        }

        var revoked: [String] = []
        for event in (try? store.pending(projectID: room.projectID)) ?? [] where needsSend(event.eventID) {
            let decision = policyStore.evaluate(agent: event.agentName, projectID: event.projectID, sessionID: event.sessionID)
            guard decision.isAllowed else {
                revoked.append(event.eventID)
                let wasSent = store.wasEverSent(eventID: event.eventID)
                let prefix = wasSent
                    ? "同步授权已撤销，停止重发（注：此前已向云端发送过该记录但未收到确认）"
                    : "上传前同步授权已撤销（数据未离开本机）"
                let reason = "\(prefix)：\(decision.denialReason ?? "未授权")"
                _ = try? store.appendAudit(AuditEntry(
                    action: .uploadDenied,
                    eventID: event.eventID,
                    projectID: event.projectID,
                    sessionID: event.sessionID,
                    agentName: event.agentName,
                    clientName: nil,
                    summary: event.summary,
                    targetWorker: worker,
                    reason: reason,
                    payload: nil
                ))
                auditAdded = true
                continue
            }
            if let data = try? encoder.encode(event.forUpload()), let text = String(data: data, encoding: .utf8) {
                let isRetry = store.wasEverSent(eventID: event.eventID)
                try? store.markSent(eventID: event.eventID, at: now)
                room.inFlight[event.eventID] = InFlightRecord(
                    sentAt: now,
                    isDeletion: false,
                    projectID: event.projectID,
                    sessionID: event.sessionID,
                    agentName: event.agentName,
                    summary: event.summary,
                    targetWorker: worker,
                    payload: text
                )
                _ = try? store.appendAudit(AuditEntry(
                    action: .uploadSent,
                    eventID: event.eventID,
                    projectID: event.projectID,
                    sessionID: event.sessionID,
                    agentName: event.agentName,
                    clientName: nil,
                    summary: event.summary,
                    targetWorker: worker,
                    reason: isRetry ? "超时未收到确认，重新发往云端（待确认）" : "已发往云端 Worker，等待确认",
                    payload: text
                ))
                auditAdded = true
                deliver(event.eventID, text)
            }
        }
        try? store.setState(.localOnly, eventIDs: revoked)
        if auditAdded { notifyAuditChanged() }
    }

    private func flush(_ room: Room) {
        guard room.isOpen, let task = room.task, task.state == .running else { return }
        preparePendingItems(for: room) { _, text in
            task.send(.string(text)) { [weak self] error in
                if error != nil { self?.connectionLost(room, task) }
            }
        }
    }

    private func startBackfill(projectID: String, limit: Int, force: Bool = false) -> DispatchSemaphore? {
        let cfg = config
        guard let httpURL = cfg.httpURL, let token = cfg.token, !token.isEmpty else { return nil }
        let wanted = min(max(limit, 1), 100)
        let depth = backfillDepth[projectID] ?? 0
        let sinceLast = lastBackfillSuccess[projectID].map { Date().timeIntervalSince($0) } ?? .infinity
        if backfillInFlight.contains(projectID) { return nil }
        if force {
            if wanted <= depth && sinceLast < 5 { return nil }
        } else if wanted <= depth && (rooms[projectID]?.isOpen == true || sinceLast < Self.backfillInterval) {
            return nil
        }
        backfillInFlight.insert(projectID)
        let currentGeneration = generation

        let done = DispatchSemaphore(value: 0)
        let store = self.store
        let targetWorker = cfg.sanitizedWorkerDisplay ?? httpURL.absoluteString
        Task.detached { [weak self] in
            let outcome = await Self.fetchBackfill(projectID: projectID, limit: wanted, httpURL: httpURL, token: token, targetWorker: targetWorker, store: store)
            if let client = self {
                client.queue.async { client.finishBackfill(projectID: projectID, generation: currentGeneration, depth: depth, wanted: wanted, outcome: outcome) }
            }
            done.signal()
            await MainActor.run {
                NotificationCenter.default.post(name: Self.dataDidChange, object: nil)
                NotificationCenter.default.post(name: ContextSyncNotifications.auditLogDidChange, object: nil)
            }
        }
        return done
    }

    private func finishBackfill(projectID: String, generation: Int, depth: Int, wanted: Int, outcome: BackfillOutcome) {
        guard generation == self.generation else { return }
        backfillInFlight.remove(projectID)
        switch outcome {
        case .success:
            backfillDepth[projectID] = max(depth, wanted)
            lastBackfillSuccess[projectID] = Date()
            if rooms[projectID]?.isOpen != false { lastError = nil }
        case let .failure(message):
            lastError = message
        }
    }

    private enum BackfillOutcome: Sendable { case success, failure(String) }

    private static func fetchBackfill(projectID: String, limit: Int, httpURL: URL, token: String, targetWorker: String?, store: SQLiteStore) async -> BackfillOutcome {
        func call(_ tool: String, _ arguments: [String: Any]) async throws -> String {
            var request = URLRequest(url: httpURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]])
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw BackfillError.http(status) }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = root["result"] as? [String: Any],
                  let content = result["content"] as? [[String: Any]],
                  let text = content.first?["text"] as? String else { throw BackfillError.malformed }
            return text
        }
        do {
            if let marksText = try? await call("deletion_marks", ["project_id": projectID]),
               let marks = try? JSONSerialization.jsonObject(with: Data(marksText.utf8)) as? [[String: Any]] {
                for mark in marks {
                    guard let upTo = (mark["deleted_up_to"] as? String).flatMap(parseISODate) else { continue }
                    let session = (mark["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    try? store.softDelete(projectID: projectID, sessionID: session, upTo: upTo)
                }
            }
            let rowsText = try await call("sync_pull", ["project_id": projectID, "limit": limit])
            let events = try JSONDecoder.contextSync.decode([ContextEvent].self, from: Data(rowsText.utf8))
            for event in events { _ = storeRemote(event, in: store, targetWorker: targetWorker) }
            return .success
        } catch let error as BackfillError {
            return .failure(error.message)
        } catch {
            return .failure("回填失败：\(error.localizedDescription)")
        }
    }

    private enum BackfillError: Error {
        case http(Int), malformed
        var message: String {
            switch self {
            case let .http(code): return CloudSyncClient.describe(httpStatus: code)
            case .malformed: return "云端返回的数据格式不正确，请检查 Worker 版本"
            }
        }
    }

    public static func describe(httpStatus code: Int) -> String {
        switch code {
        case 401, 403: return "Token 无效（\(code)），请检查云同步设置"
        case 404: return "地址不正确（404），请检查 Worker 地址"
        case 426: return "地址不是 WebSocket 端点（426），应以 /ws 结尾"
        case 429: return "该项目的连接数已达上限（429）"
        case 0: return "无法连接到云端"
        default: return "云端返回错误（HTTP \(code)）"
        }
    }

    private static func parseISODate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    @discardableResult
    private static func storeRemote(_ event: ContextEvent, in store: SQLiteStore, targetWorker: String?) -> Bool {
        if !store.isTombstoned(event) {
            try? store.registerProject(id: event.projectID, path: nil, name: nil, remote: event.repoRemote)
            if let sessionID = event.sessionID {
                try? store.registerSession(id: sessionID, projectID: event.projectID, agent: event.agentName, threadID: event.threadID, parent: event.parentSessionID, main: event.isMainThread, seenAt: event.createdAt)
            }
        }
        let inserted = (try? store.insert(event, state: .uploaded)) ?? false
        if inserted {
            let payloadText = try? String(data: JSONEncoder.contextSync.encode(event), encoding: .utf8)
            _ = try? store.appendAudit(AuditEntry(
                action: .remoteReceived,
                eventID: event.eventID,
                projectID: event.projectID,
                sessionID: event.sessionID,
                agentName: event.agentName,
                clientName: nil,
                summary: event.summary,
                targetWorker: targetWorker,
                reason: event.machineID.isEmpty ? "从云端同步接收" : "从云端同步接收（来源机器：\(event.machineID)）",
                payload: payloadText
            ))
        }
        return inserted
    }

    private func handleIncoming(_ data: Data, room: Room) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let eventID = object["event_id"] as? String, let accepted = object["accepted"] as? Bool {
            if accepted {
                let sent = room.inFlight.removeValue(forKey: eventID)
                try? store.markUploaded([eventID])
                lastError = nil
                if let sent {
                    let action: AuditAction = sent.isDeletion ? .delete : .upload
                    let reason = sent.isDeletion ? "云端已确认执行删除" : "云端已确认写入"
                    _ = try? store.appendAudit(AuditEntry(
                        action: action,
                        eventID: eventID,
                        projectID: sent.projectID,
                        sessionID: sent.sessionID,
                        agentName: sent.agentName,
                        clientName: nil,
                        summary: sent.summary,
                        targetWorker: sent.targetWorker,
                        reason: reason,
                        payload: sent.payload
                    ))
                    notifyAuditChanged()
                }
            } else if object["retryable"] as? Bool == true {
                lastError = "云端暂时无法写入，稍后自动重试"
            } else {
                let sent = room.inFlight.removeValue(forKey: eventID)
                try? store.markUploaded([eventID])
                try? store.setState(.localOnly, eventIDs: [eventID])
                let errMsg = object["error"] as? String ?? "格式无效"
                lastError = "云端拒绝了一条记录：\(errMsg)"
                _ = try? store.appendAudit(AuditEntry(
                    action: .uploadDenied,
                    eventID: eventID,
                    projectID: sent?.projectID ?? room.projectID,
                    sessionID: sent?.sessionID,
                    agentName: sent?.agentName,
                    clientName: nil,
                    summary: sent?.summary ?? "云端拒绝记录 \(eventID)",
                    targetWorker: sent?.targetWorker ?? config.sanitizedWorkerDisplay,
                    reason: "云端拒绝：\(errMsg)",
                    payload: sent?.payload
                ))
                notifyAuditChanged()
            }
            return
        }
        if object["type"] as? String == "context.delete", let projectID = object["project_id"] as? String {
            let sessionID = object["scope"] as? String == "session" ? (object["session_id"] as? String) : nil
            let upTo = (object["created_at"] as? String).flatMap(Self.parseISODate) ?? Date()
            try? store.softDelete(projectID: projectID, sessionID: sessionID, upTo: upTo)
            _ = try? store.appendAudit(AuditEntry(
                action: .delete,
                eventID: object["event_id"] as? String,
                projectID: projectID,
                sessionID: sessionID,
                agentName: nil,
                clientName: nil,
                summary: sessionID == nil ? "同步云端项目删除" : "同步云端会话删除",
                targetWorker: config.sanitizedWorkerDisplay,
                reason: "收到云端同步删除",
                payload: String(data: data, encoding: .utf8)
            ))
            notifyDataAndAuditChanged()
            return
        }
        if let event = try? JSONDecoder.contextSync.decode(ContextEvent.self, from: data) {
            if Self.storeRemote(event, in: store, targetWorker: config.sanitizedWorkerDisplay) {
                notifyDataAndAuditChanged()
            } else {
                DispatchQueue.main.async { NotificationCenter.default.post(name: Self.dataDidChange, object: nil) }
            }
        }
    }

    private func notifyAuditChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: ContextSyncNotifications.auditLogDidChange, object: nil)
        }
    }

    private func notifyDataAndAuditChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.dataDidChange, object: nil)
            NotificationCenter.default.post(name: ContextSyncNotifications.auditLogDidChange, object: nil)
        }
    }

    // MARK: - URLSession 回调（在 queue 上）

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard let room = rooms.values.first(where: { $0.task === webSocketTask }) else { return }
        room.isOpen = true
        room.retrySeconds = 2
        lastError = nil
        _ = startBackfill(projectID: room.projectID, limit: max(50, backfillDepth[room.projectID] ?? 0), force: true)
        flush(room)
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard let room = rooms.values.first(where: { $0.task === webSocketTask }) else { return }
        connectionLost(room, webSocketTask)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let webSocketTask = task as? URLSessionWebSocketTask,
              let room = rooms.values.first(where: { $0.task === webSocketTask }) else { return }
        if !room.isOpen {
            if let status = (task.response as? HTTPURLResponse)?.statusCode {
                lastError = Self.describe(httpStatus: status)
            } else if (error as NSError).code != NSURLErrorCancelled {
                lastError = "无法连接到云端：\(error.localizedDescription)"
            }
        }
        connectionLost(room, webSocketTask)
    }
}
