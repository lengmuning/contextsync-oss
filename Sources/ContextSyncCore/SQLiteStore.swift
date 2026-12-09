import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// events.uploaded 的取值。
public enum UploadState: Int32, Sendable {
    /// 等待上传到 Cloudflare
    case pending = 0
    /// 已上传，或本身就来自云端
    case uploaded = 1
    /// 只存在本机：产生时该 Agent/项目/会话未启用同步，或在上传前被撤销
    case localOnly = 2
}

public final class SQLiteStore: @unchecked Sendable {
    private var database: OpaquePointer?
    private let queue = DispatchQueue(label: "dev.contextsync.oss.sqlite")
    private let rulesLock = NSLock()
    private var cachedRules: [AgentRule] = []

    public init(path customPath: String? = nil) throws {
        let path: String
        if let customPath {
            path = customPath
        } else {
            let directory = AppConstants.applicationSupportDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            path = directory.appendingPathComponent(AppConstants.sqliteFileName).path
        }
        guard sqlite3_open(path, &database) == SQLITE_OK else { throw StoreError.open }
        sqlite3_busy_timeout(database, 5000)
        try? execute("PRAGMA journal_mode=WAL;")
        try execute("""
        CREATE TABLE IF NOT EXISTS events (
          event_id TEXT PRIMARY KEY,
          project_id TEXT NOT NULL,
          session_id TEXT,
          payload BLOB NOT NULL,
          uploaded INTEGER NOT NULL DEFAULT 0,
          created_at REAL NOT NULL,
          deleted_at REAL,
          last_sent_at REAL
        );
        CREATE TABLE IF NOT EXISTS projects (
          project_id TEXT PRIMARY KEY,
          project_path TEXT,
          display_name TEXT,
          repo_remote TEXT,
          created_at REAL NOT NULL,
          deleted_at REAL,
          deleted_up_to REAL
        );
        CREATE TABLE IF NOT EXISTS sessions (
          session_id TEXT PRIMARY KEY,
          project_id TEXT NOT NULL,
          agent_name TEXT NOT NULL,
          thread_id TEXT,
          parent_session_id TEXT,
          is_main_thread INTEGER NOT NULL DEFAULT 0,
          last_seen REAL NOT NULL,
          deleted_at REAL,
          deleted_up_to REAL
        );
        CREATE TABLE IF NOT EXISTS deletion_outbox (
          event_id TEXT PRIMARY KEY,
          project_id TEXT NOT NULL,
          session_id TEXT,
          scope TEXT NOT NULL,
          created_at REAL NOT NULL,
          uploaded INTEGER NOT NULL DEFAULT 0,
          last_sent_at REAL
        );
        CREATE TABLE IF NOT EXISTS audit_log (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          action TEXT NOT NULL,
          event_id TEXT,
          project_id TEXT NOT NULL,
          session_id TEXT,
          agent_name TEXT,
          client_name TEXT,
          summary TEXT NOT NULL,
          target_worker TEXT,
          reason TEXT,
          payload TEXT,
          created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS agent_rules (
          rule_id TEXT PRIMARY KEY,
          agent_name TEXT NOT NULL,
          match_kind TEXT NOT NULL,
          pattern TEXT NOT NULL,
          created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS unknown_clients (
          client_name TEXT PRIMARY KEY,
          first_seen REAL NOT NULL,
          last_seen REAL NOT NULL,
          seen_count INTEGER NOT NULL DEFAULT 1,
          last_reported_agent TEXT,
          dismissed INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_events_project_time ON events(project_id, created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_events_pending ON events(project_id, uploaded, created_at);
        CREATE INDEX IF NOT EXISTS idx_audit_created_at ON audit_log(created_at DESC, id DESC);
        CREATE INDEX IF NOT EXISTS idx_audit_action ON audit_log(action, created_at DESC);
        """)
        try? execute("ALTER TABLE events ADD COLUMN session_id TEXT;")
        try? execute("ALTER TABLE events ADD COLUMN deleted_at REAL;")
        try? execute("ALTER TABLE events ADD COLUMN last_sent_at REAL;")
        try? execute("ALTER TABLE deletion_outbox ADD COLUMN last_sent_at REAL;")
        try? execute("ALTER TABLE projects ADD COLUMN deleted_up_to REAL;")
        try? execute("ALTER TABLE sessions ADD COLUMN deleted_up_to REAL;")
        try? execute("UPDATE events SET session_id = NULL WHERE session_id = '';")
        try? execute("UPDATE sessions SET thread_id = NULL WHERE thread_id = ''; UPDATE sessions SET parent_session_id = NULL WHERE parent_session_id = '';")

        let initialRules = try queue.sync { try loadRulesLocked() }
        rulesLock.withLock { cachedRules = initialRules }
    }

    deinit { sqlite3_close(database) }

    // MARK: - 内部基础方法

    private func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
            if let error { sqlite3_free(error) }
            throw StoreError.query
        }
    }

    private func inTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private func bindOptional(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value, !value.isEmpty {
            sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func optionalText(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        guard let text = sqlite3_column_text(statement, index) else { return nil }
        let value = String(cString: text)
        return value.isEmpty ? nil : value
    }

    private func withStatement<T>(_ sql: String, _ body: (OpaquePointer?) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw StoreError.query }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func watermark(projectID: String, sessionID: String?) throws -> Double? {
        try withStatement("SELECT MAX(x) FROM (SELECT deleted_up_to AS x FROM projects WHERE project_id = ? UNION ALL SELECT deleted_up_to FROM sessions WHERE session_id = ?)") { statement in
            sqlite3_bind_text(statement, 1, projectID, -1, SQLITE_TRANSIENT)
            bindOptional(statement, 2, sessionID)
            guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
            return sqlite3_column_double(statement, 0)
        }
    }

    private func decodeEvents(_ statement: OpaquePointer?) -> [ContextEvent] {
        var result: [ContextEvent] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(statement, 0) else { continue }
            let size = Int(sqlite3_column_bytes(statement, 0))
            if let event = try? JSONDecoder.contextSync.decode(ContextEvent.self, from: Data(bytes: bytes, count: size)) {
                result.append(event)
            }
        }
        return result
    }

    // MARK: - 上下文事件、项目、会话与删除水位线

    public func isTombstoned(_ event: ContextEvent) -> Bool {
        queue.sync {
            guard let mark = try? watermark(projectID: event.projectID, sessionID: event.sessionID) else { return false }
            return event.createdAt.timeIntervalSince1970 <= mark
        }
    }

    /// 写入事件；返回是否为首次有效插入（未重复且未早于删除水位线）。
    @discardableResult
    public func insert(_ event: ContextEvent, state: UploadState = .pending) throws -> Bool {
        let data = try JSONEncoder.contextSync.encode(event)
        return try queue.sync {
            let createdAt = event.createdAt.timeIntervalSince1970
            let deletedAt = try watermark(projectID: event.projectID, sessionID: event.sessionID).flatMap { createdAt <= $0 ? $0 : nil }
            try withStatement("INSERT OR IGNORE INTO events(event_id, project_id, session_id, payload, uploaded, created_at, deleted_at) VALUES(?, ?, ?, ?, ?, ?, ?)") { statement in
                sqlite3_bind_text(statement, 1, event.eventID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 2, event.projectID, -1, SQLITE_TRANSIENT)
                bindOptional(statement, 3, event.sessionID)
                _ = data.withUnsafeBytes { raw in sqlite3_bind_blob(statement, 4, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT) }
                sqlite3_bind_int(statement, 5, state.rawValue)
                sqlite3_bind_double(statement, 6, createdAt)
                if let deletedAt { sqlite3_bind_double(statement, 7, deletedAt) } else { sqlite3_bind_null(statement, 7) }
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
            return sqlite3_changes(database) > 0 && deletedAt == nil
        }
    }

    public func markSent(eventID: String, at date: Date = Date()) throws {
        let ts = date.timeIntervalSince1970
        try queue.sync {
            try inTransaction {
                try withStatement("UPDATE events SET last_sent_at = ? WHERE event_id = ?") { statement in
                    sqlite3_bind_double(statement, 1, ts)
                    sqlite3_bind_text(statement, 2, eventID, -1, SQLITE_TRANSIENT)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                }
                try withStatement("UPDATE deletion_outbox SET last_sent_at = ? WHERE event_id = ?") { statement in
                    sqlite3_bind_double(statement, 1, ts)
                    sqlite3_bind_text(statement, 2, eventID, -1, SQLITE_TRANSIENT)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                }
            }
        }
    }

    public func wasEverSent(eventID: String) -> Bool {
        queue.sync {
            (try? withStatement("SELECT 1 FROM events WHERE event_id = ? AND last_sent_at IS NOT NULL UNION ALL SELECT 1 FROM deletion_outbox WHERE event_id = ? AND last_sent_at IS NOT NULL LIMIT 1") { statement in
                sqlite3_bind_text(statement, 1, eventID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 2, eventID, -1, SQLITE_TRANSIENT)
                return sqlite3_step(statement) == SQLITE_ROW
            }) ?? false
        }
    }

    public func pending(projectID: String, limit: Int = 25) throws -> [ContextEvent] {
        try queue.sync {
            try withStatement("SELECT payload FROM events WHERE uploaded = 0 AND deleted_at IS NULL AND project_id = ? ORDER BY created_at LIMIT ?") { statement in
                sqlite3_bind_text(statement, 1, projectID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(statement, 2, Int32(limit))
                return decodeEvents(statement)
            }
        }
    }

    public func allPending(limit: Int = 50_000) throws -> [ContextEvent] {
        try queue.sync {
            try withStatement("SELECT payload FROM events WHERE uploaded = 0 AND deleted_at IS NULL ORDER BY created_at LIMIT ?") { statement in
                sqlite3_bind_int(statement, 1, Int32(limit))
                return decodeEvents(statement)
            }
        }
    }

    public func pendingProjects() throws -> Set<String> {
        try queue.sync {
            try withStatement("SELECT DISTINCT project_id FROM events WHERE uploaded = 0 AND deleted_at IS NULL UNION SELECT project_id FROM deletion_outbox WHERE uploaded = 0") { statement in
                var result = Set<String>()
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let text = sqlite3_column_text(statement, 0) { result.insert(String(cString: text)) }
                }
                return result
            }
        }
    }

    public func setState(_ state: UploadState, eventIDs: [String]) throws {
        guard !eventIDs.isEmpty else { return }
        try queue.sync {
            try inTransaction {
                for eventID in eventIDs {
                    try withStatement("UPDATE events SET uploaded = ? WHERE event_id = ?") { statement in
                        sqlite3_bind_int(statement, 1, state.rawValue)
                        sqlite3_bind_text(statement, 2, eventID, -1, SQLITE_TRANSIENT)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                    if state == .uploaded {
                        try withStatement("UPDATE deletion_outbox SET uploaded = 1 WHERE event_id = ?") { statement in
                            sqlite3_bind_text(statement, 1, eventID, -1, SQLITE_TRANSIENT)
                            guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                        }
                    }
                }
            }
        }
    }

    public func markUploaded(_ eventIDs: [String]) throws {
        try setState(.uploaded, eventIDs: eventIDs)
    }

    public func recent(projectID: String, limit: Int) throws -> [ContextEvent] {
        try queue.sync {
            try withStatement("SELECT payload FROM events WHERE project_id = ? AND deleted_at IS NULL ORDER BY created_at DESC LIMIT ?") { statement in
                sqlite3_bind_text(statement, 1, projectID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(statement, 2, Int32(min(max(limit, 1), 100)))
                return decodeEvents(statement)
            }
        }
    }

    public func registerProject(id: String, path: String?, name: String?, remote: String?) throws {
        try queue.sync {
            let sql = """
            INSERT INTO projects(project_id, project_path, display_name, repo_remote, created_at)
            VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(project_id) DO UPDATE SET
              project_path = CASE WHEN excluded.project_path != '' THEN excluded.project_path ELSE projects.project_path END,
              display_name = CASE WHEN excluded.display_name != '' THEN excluded.display_name ELSE projects.display_name END,
              repo_remote = CASE WHEN excluded.repo_remote != '' THEN excluded.repo_remote ELSE projects.repo_remote END,
              deleted_at = NULL
            """
            try withStatement(sql) { statement in
                sqlite3_bind_text(statement, 1, id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 2, path ?? "", -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 3, name ?? "", -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 4, remote ?? "", -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(statement, 5, Date().timeIntervalSince1970)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
        }
    }

    public func registerSession(id: String, projectID: String, agent: String, threadID: String?, parent: String?, main: Bool, seenAt: Date = Date()) throws {
        try queue.sync {
            let sql = """
            INSERT INTO sessions(session_id, project_id, agent_name, thread_id, parent_session_id, is_main_thread, last_seen) VALUES(?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(session_id) DO UPDATE SET
              last_seen = MAX(sessions.last_seen, excluded.last_seen),
              agent_name = CASE WHEN excluded.agent_name NOT IN ('', 'unknown') THEN excluded.agent_name ELSE sessions.agent_name END,
              thread_id = COALESCE(excluded.thread_id, sessions.thread_id),
              parent_session_id = COALESCE(excluded.parent_session_id, sessions.parent_session_id),
              is_main_thread = CASE
                WHEN excluded.parent_session_id IS NOT NULL OR sessions.parent_session_id IS NOT NULL THEN 0
                WHEN sessions.agent_name = '' THEN excluded.is_main_thread
                ELSE sessions.is_main_thread
              END,
              deleted_at = NULL
            """
            try withStatement(sql) { statement in
                sqlite3_bind_text(statement, 1, id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 2, projectID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 3, agent, -1, SQLITE_TRANSIENT)
                bindOptional(statement, 4, threadID)
                bindOptional(statement, 5, parent)
                sqlite3_bind_int(statement, 6, main ? 1 : 0)
                sqlite3_bind_double(statement, 7, seenAt.timeIntervalSince1970)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
        }
    }

    public func softDelete(projectID: String, sessionID: String?, upTo: Date = Date()) throws {
        try queue.sync {
            try inTransaction {
                let now = Date().timeIntervalSince1970
                let mark = upTo.timeIntervalSince1970
                if let sessionID {
                    try withStatement("INSERT OR IGNORE INTO sessions(session_id, project_id, agent_name, last_seen) VALUES(?, ?, '', ?)") { statement in
                        sqlite3_bind_text(statement, 1, sessionID, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(statement, 2, projectID, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_double(statement, 3, mark)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                    try withStatement("UPDATE sessions SET deleted_up_to = MAX(COALESCE(deleted_up_to, 0), ?) WHERE session_id = ?") { statement in
                        sqlite3_bind_double(statement, 1, mark)
                        sqlite3_bind_text(statement, 2, sessionID, -1, SQLITE_TRANSIENT)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                } else {
                    try withStatement("INSERT OR IGNORE INTO projects(project_id, created_at) VALUES(?, ?)") { statement in
                        sqlite3_bind_text(statement, 1, projectID, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_double(statement, 2, mark)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                    try withStatement("UPDATE projects SET deleted_up_to = MAX(COALESCE(deleted_up_to, 0), ?) WHERE project_id = ?") { statement in
                        sqlite3_bind_double(statement, 1, mark)
                        sqlite3_bind_text(statement, 2, projectID, -1, SQLITE_TRANSIENT)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                }
                let eventSQL = sessionID == nil
                    ? "UPDATE events SET deleted_at = ? WHERE project_id = ? AND deleted_at IS NULL AND created_at <= ?"
                    : "UPDATE events SET deleted_at = ? WHERE project_id = ? AND deleted_at IS NULL AND created_at <= ? AND session_id = ?"
                try withStatement(eventSQL) { statement in
                    sqlite3_bind_double(statement, 1, now)
                    sqlite3_bind_text(statement, 2, projectID, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_double(statement, 3, mark)
                    if let sessionID { sqlite3_bind_text(statement, 4, sessionID, -1, SQLITE_TRANSIENT) }
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                }
                if let sessionID {
                    let hideSessionSQL = "UPDATE sessions SET deleted_at = ? WHERE session_id = ? AND deleted_at IS NULL AND last_seen <= ? AND NOT EXISTS (SELECT 1 FROM events WHERE project_id = ? AND session_id = ? AND deleted_at IS NULL)"
                    try withStatement(hideSessionSQL) { statement in
                        sqlite3_bind_double(statement, 1, now)
                        sqlite3_bind_text(statement, 2, sessionID, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_double(statement, 3, mark)
                        sqlite3_bind_text(statement, 4, projectID, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(statement, 5, sessionID, -1, SQLITE_TRANSIENT)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                } else {
                    let hideProjectSQL = "UPDATE projects SET deleted_at = ? WHERE project_id = ? AND deleted_at IS NULL AND NOT EXISTS (SELECT 1 FROM events WHERE project_id = ? AND deleted_at IS NULL)"
                    try withStatement(hideProjectSQL) { statement in
                        sqlite3_bind_double(statement, 1, now)
                        sqlite3_bind_text(statement, 2, projectID, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(statement, 3, projectID, -1, SQLITE_TRANSIENT)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                    let hideProjectSessionsSQL = """
                    UPDATE sessions SET deleted_at = ?, deleted_up_to = MAX(COALESCE(deleted_up_to, 0), ?)
                    WHERE project_id = ? AND deleted_at IS NULL AND last_seen <= ?
                      AND NOT EXISTS (SELECT 1 FROM events WHERE events.project_id = ? AND events.session_id = sessions.session_id AND events.deleted_at IS NULL)
                    """
                    try withStatement(hideProjectSessionsSQL) { statement in
                        sqlite3_bind_double(statement, 1, now)
                        sqlite3_bind_double(statement, 2, mark)
                        sqlite3_bind_text(statement, 3, projectID, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_double(statement, 4, mark)
                        sqlite3_bind_text(statement, 5, projectID, -1, SQLITE_TRANSIENT)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                }
            }
        }
    }

    public func enqueueDeletion(_ event: DeletionEvent) throws {
        try queue.sync {
            try withStatement("INSERT OR IGNORE INTO deletion_outbox(event_id, project_id, session_id, scope, created_at) VALUES(?, ?, ?, ?, ?)") { statement in
                sqlite3_bind_text(statement, 1, event.eventID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 2, event.projectID, -1, SQLITE_TRANSIENT)
                bindOptional(statement, 3, event.sessionID)
                sqlite3_bind_text(statement, 4, event.scope, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(statement, 5, event.createdAt.timeIntervalSince1970)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
        }
    }

    public func pendingDeletions(projectID: String) throws -> [DeletionEvent] {
        try queue.sync {
            try withStatement("SELECT event_id, session_id, scope, created_at FROM deletion_outbox WHERE uploaded = 0 AND project_id = ? ORDER BY created_at") { statement in
                sqlite3_bind_text(statement, 1, projectID, -1, SQLITE_TRANSIENT)
                var result: [DeletionEvent] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let id = optionalText(statement, 0), let scope = optionalText(statement, 2) else { continue }
                    result.append(DeletionEvent(
                        eventID: id,
                        projectID: projectID,
                        sessionID: optionalText(statement, 1),
                        scope: scope,
                        createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))
                    ))
                }
                return result
            }
        }
    }

    // MARK: - 自定义识别规则（排在内置规则前）

    public func customRules() -> [AgentRule] {
        rulesLock.withLock { cachedRules }
    }

    public func listAgentRules() -> [AgentRule] {
        customRules()
    }

    @discardableResult
    public func addAgentRule(agentName: String, matchKind: AgentRule.MatchKind, pattern: String) throws -> AgentRule {
        let cleanAgent = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanAgent.isEmpty, !cleanPattern.isEmpty else { throw StoreError.invalidArgument }

        let resultRule: AgentRule = try queue.sync {
            try inTransaction {
                if let existing = try findRuleLocked(agentName: cleanAgent, matchKind: matchKind, pattern: cleanPattern) {
                    return existing
                }
                let rule = AgentRule(agentName: cleanAgent, matchKind: matchKind, pattern: cleanPattern)
                try withStatement("INSERT INTO agent_rules(rule_id, agent_name, match_kind, pattern, created_at) VALUES(?, ?, ?, ?, ?)") { statement in
                    sqlite3_bind_text(statement, 1, rule.id, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(statement, 2, rule.agentName, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(statement, 3, rule.matchKind.rawValue, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(statement, 4, rule.pattern, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_double(statement, 5, rule.createdAt.timeIntervalSince1970)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                }
                let updatedRules = try loadRulesLocked()
                try pruneMatchedUnknownClientsLocked(customRules: updatedRules)
                rulesLock.withLock { cachedRules = updatedRules }
                return rule
            }
        }
        return resultRule
    }

    public func removeAgentRule(id: String) throws {
        try queue.sync {
            try inTransaction {
                try withStatement("DELETE FROM agent_rules WHERE rule_id = ?") { statement in
                    sqlite3_bind_text(statement, 1, id, -1, SQLITE_TRANSIENT)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                }
                let updatedRules = try loadRulesLocked()
                rulesLock.withLock { cachedRules = updatedRules }
            }
        }
    }

    private func loadRulesLocked() throws -> [AgentRule] {
        try withStatement("SELECT rule_id, agent_name, match_kind, pattern, created_at FROM agent_rules ORDER BY created_at ASC, rowid ASC") { statement in
            var result: [AgentRule] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = optionalText(statement, 0),
                      let agent = optionalText(statement, 1),
                      let kindRaw = optionalText(statement, 2),
                      let kind = AgentRule.MatchKind(rawValue: kindRaw),
                      let pattern = optionalText(statement, 3) else { continue }
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
                result.append(AgentRule(id: id, agentName: agent, matchKind: kind, pattern: pattern, createdAt: createdAt))
            }
            return result
        }
    }

    private func findRuleLocked(agentName: String, matchKind: AgentRule.MatchKind, pattern: String) throws -> AgentRule? {
        try withStatement("SELECT rule_id, agent_name, match_kind, pattern, created_at FROM agent_rules WHERE agent_name = ? AND match_kind = ? AND pattern = ? LIMIT 1") { statement in
            sqlite3_bind_text(statement, 1, agentName, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, matchKind.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 3, pattern, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let id = optionalText(statement, 0),
                  let agent = optionalText(statement, 1),
                  let kindRaw = optionalText(statement, 2),
                  let kind = AgentRule.MatchKind(rawValue: kindRaw),
                  let pat = optionalText(statement, 3) else { return nil }
            return AgentRule(id: id, agentName: agent, matchKind: kind, pattern: pat, createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)))
        }
    }

    private func pruneMatchedUnknownClientsLocked(customRules: [AgentRule]) throws {
        let names: [String] = try withStatement("SELECT client_name FROM unknown_clients") { statement in
            var list: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let name = optionalText(statement, 0) { list.append(name) }
            }
            return list
        }
        for name in names {
            guard let hit = AgentName.match(name, customRules: customRules) else { continue }
            try reattributeClientRecordsLocked(from: name, to: hit.agent)
            try withStatement("DELETE FROM unknown_clients WHERE client_name = ?") { statement in
                sqlite3_bind_text(statement, 1, name, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
        }
    }

    private func reattributeClientRecordsLocked(from oldName: String, to newAgent: String) throws {
        let oldTrimmed = oldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTrimmed = newAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldTrimmed.isEmpty, !newTrimmed.isEmpty, oldTrimmed != newTrimmed else { return }

        try withStatement("UPDATE sessions SET agent_name = ? WHERE agent_name = ?") { statement in
            sqlite3_bind_text(statement, 1, newTrimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, oldTrimmed, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
        }
        try withStatement("UPDATE audit_log SET agent_name = ? WHERE client_name = ? OR agent_name = ?") { statement in
            sqlite3_bind_text(statement, 1, newTrimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, oldTrimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 3, oldTrimmed, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
        }

        let candidates: [(eventID: String, event: ContextEvent)] = try withStatement("SELECT event_id, payload FROM events WHERE instr(CAST(payload AS TEXT), ?) > 0") { statement in
            sqlite3_bind_text(statement, 1, oldTrimmed, -1, SQLITE_TRANSIENT)
            var list: [(String, ContextEvent)] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = optionalText(statement, 0),
                      let bytes = sqlite3_column_blob(statement, 1) else { continue }
                let size = Int(sqlite3_column_bytes(statement, 1))
                if let ev = try? JSONDecoder.contextSync.decode(ContextEvent.self, from: Data(bytes: bytes, count: size)),
                   ev.agentName == oldTrimmed {
                    list.append((id, ev))
                }
            }
            return list
        }

        for (eventID, oldEvent) in candidates {
            let updatedEvent = ContextEvent(
                type: oldEvent.type,
                eventID: oldEvent.eventID,
                projectID: oldEvent.projectID,
                projectPath: oldEvent.projectPath,
                machineID: oldEvent.machineID,
                agentName: newTrimmed,
                sessionID: oldEvent.sessionID,
                threadID: oldEvent.threadID,
                parentSessionID: oldEvent.parentSessionID,
                isMainThread: oldEvent.isMainThread,
                repoRemote: oldEvent.repoRemote,
                branch: oldEvent.branch,
                commitSHA: oldEvent.commitSHA,
                summary: oldEvent.summary,
                filesChanged: oldEvent.filesChanged,
                nextSteps: oldEvent.nextSteps,
                createdAt: oldEvent.createdAt
            )
            let data = try JSONEncoder.contextSync.encode(updatedEvent)
            try withStatement("UPDATE events SET payload = ? WHERE event_id = ?") { statement in
                _ = data.withUnsafeBytes { raw in sqlite3_bind_blob(statement, 1, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT) }
                sqlite3_bind_text(statement, 2, eventID, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
        }
    }

    // MARK: - 未知客户端记录与一键归类

    /// 记录未命中规则的 clientInfo.name；若该客户端未忽略则返 true。
    @discardableResult
    public func recordUnknownClient(clientName: String, reportedAgent: String?) throws -> Bool {
        let trimmed = clientName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, AgentName.match(trimmed, customRules: customRules()) == nil else {
            return false
        }
        let cleanReported = reportedAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date().timeIntervalSince1970
        return try queue.sync {
            let sql = """
            INSERT INTO unknown_clients(client_name, first_seen, last_seen, seen_count, last_reported_agent, dismissed)
            VALUES(?, ?, ?, 1, ?, 0)
            ON CONFLICT(client_name) DO UPDATE SET
              last_seen = excluded.last_seen,
              seen_count = unknown_clients.seen_count + 1,
              last_reported_agent = COALESCE(excluded.last_reported_agent, unknown_clients.last_reported_agent)
            """
            try withStatement(sql) { statement in
                sqlite3_bind_text(statement, 1, trimmed, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(statement, 2, now)
                sqlite3_bind_double(statement, 3, now)
                bindOptional(statement, 4, cleanReported)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
            return try withStatement("SELECT dismissed FROM unknown_clients WHERE client_name = ?") { statement in
                sqlite3_bind_text(statement, 1, trimmed, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(statement) == SQLITE_ROW else { return false }
                return sqlite3_column_int(statement, 0) == 0
            }
        }
    }

    public func listUnknownClients(includeDismissed: Bool = false) throws -> [UnknownClientRecord] {
        try queue.sync {
            let sql = includeDismissed
                ? "SELECT client_name, first_seen, last_seen, seen_count, last_reported_agent, dismissed FROM unknown_clients ORDER BY last_seen DESC"
                : "SELECT client_name, first_seen, last_seen, seen_count, last_reported_agent, dismissed FROM unknown_clients WHERE dismissed = 0 ORDER BY last_seen DESC"
            return try withStatement(sql) { statement in
                var result: [UnknownClientRecord] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let name = optionalText(statement, 0) else { continue }
                    result.append(UnknownClientRecord(
                        clientName: name,
                        firstSeen: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                        lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                        seenCount: Int(sqlite3_column_int(statement, 3)),
                        lastReportedAgent: optionalText(statement, 4),
                        dismissed: sqlite3_column_int(statement, 5) != 0
                    ))
                }
                return result
            }
        }
    }

    public func dismissUnknownClient(_ clientName: String) throws {
        try queue.sync {
            try withStatement("UPDATE unknown_clients SET dismissed = 1 WHERE client_name = ?") { statement in
                sqlite3_bind_text(statement, 1, clientName, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
        }
    }

    public func deleteUnknownClient(_ clientName: String) throws {
        try queue.sync {
            try withStatement("DELETE FROM unknown_clients WHERE client_name = ?") { statement in
                sqlite3_bind_text(statement, 1, clientName, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
            }
        }
    }

    /// 一键归类未知客户端：创建自定义规则、归并历史本机记录，并清理对应未知客户端提示。
    @discardableResult
    public func classifyUnknownClient(
        _ clientName: String,
        as agentName: String,
        matchKind: AgentRule.MatchKind = .exact,
        pattern: String? = nil
    ) throws -> AgentRule {
        let effectivePattern = (pattern ?? clientName).trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = try addAgentRule(agentName: agentName, matchKind: matchKind, pattern: effectivePattern)
        let trimmed = clientName.trimmingCharacters(in: .whitespacesAndNewlines)
        try queue.sync {
            try inTransaction {
                try reattributeClientRecordsLocked(from: trimmed, to: rule.agentName)
            }
        }
        try deleteUnknownClient(clientName)
        if trimmed != clientName { try deleteUnknownClient(trimmed) }
        return rule
    }

    // MARK: - 活动 / 审计日志（audit_log）

    @discardableResult
    public func appendAudit(_ entry: AuditEntry) throws -> Int64 {
        try queue.sync {
            try inTransaction {
                let sql = """
                INSERT INTO audit_log(action, event_id, project_id, session_id, agent_name, client_name, summary, target_worker, reason, payload, created_at)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """
                try withStatement(sql) { statement in
                    sqlite3_bind_text(statement, 1, entry.action.rawValue, -1, SQLITE_TRANSIENT)
                    bindOptional(statement, 2, entry.eventID)
                    sqlite3_bind_text(statement, 3, entry.projectID, -1, SQLITE_TRANSIENT)
                    bindOptional(statement, 4, entry.sessionID)
                    bindOptional(statement, 5, entry.agentName)
                    bindOptional(statement, 6, entry.clientName)
                    sqlite3_bind_text(statement, 7, entry.summary, -1, SQLITE_TRANSIENT)
                    bindOptional(statement, 8, entry.targetWorker)
                    bindOptional(statement, 9, entry.reason)
                    bindOptional(statement, 10, entry.payload)
                    sqlite3_bind_double(statement, 11, entry.createdAt.timeIntervalSince1970)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                }
                let rowID = sqlite3_last_insert_rowid(database)
                if rowID > 5000 {
                    try withStatement("DELETE FROM audit_log WHERE id <= ?") { statement in
                        sqlite3_bind_int64(statement, 1, rowID - 5000)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                    }
                }
                return rowID
            }
        }
    }

    public func listAuditEntries(action: AuditAction? = nil, limit: Int = 200) throws -> [AuditEntry] {
        try listAuditEntries(actions: action.map { [$0] }, limit: limit)
    }

    public func listAuditEntries(actions: [AuditAction]?, limit: Int = 200) throws -> [AuditEntry] {
        let bounded = Int32(min(max(limit, 1), 1000))
        let filter = actions ?? []
        return try queue.sync {
            let sql: String
            if filter.isEmpty {
                sql = "SELECT id, action, event_id, project_id, session_id, agent_name, client_name, summary, target_worker, reason, payload, created_at FROM audit_log ORDER BY created_at DESC, id DESC LIMIT ?"
            } else {
                let placeholders = Array(repeating: "?", count: filter.count).joined(separator: ", ")
                sql = "SELECT id, action, event_id, project_id, session_id, agent_name, client_name, summary, target_worker, reason, payload, created_at FROM audit_log WHERE action IN (\(placeholders)) ORDER BY created_at DESC, id DESC LIMIT ?"
            }
            return try withStatement(sql) { statement in
                for (index, item) in filter.enumerated() {
                    sqlite3_bind_text(statement, Int32(index + 1), item.rawValue, -1, SQLITE_TRANSIENT)
                }
                sqlite3_bind_int(statement, Int32(filter.count + 1), bounded)
                var result: [AuditEntry] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let actionRaw = optionalText(statement, 1),
                          let parsedAction = AuditAction(rawValue: actionRaw),
                          let projectID = optionalText(statement, 3) else { continue }
                    result.append(AuditEntry(
                        id: sqlite3_column_int64(statement, 0),
                        action: parsedAction,
                        eventID: optionalText(statement, 2),
                        projectID: projectID,
                        sessionID: optionalText(statement, 4),
                        agentName: optionalText(statement, 5),
                        clientName: optionalText(statement, 6),
                        summary: optionalText(statement, 7) ?? "",
                        targetWorker: optionalText(statement, 8),
                        reason: optionalText(statement, 9),
                        payload: optionalText(statement, 10),
                        createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 11))
                    ))
                }
                return result
            }
        }
    }

    public func clearAuditEntries() throws {
        try queue.sync {
            try execute("DELETE FROM audit_log;")
        }
    }

    // MARK: - 供设置界面展示

    public struct ProjectSummary: Sendable, Equatable {
        public let id: String
        public let path: String?
        public let displayName: String?
        public let remote: String?
        public let lastActivity: Date?

        public init(id: String, path: String?, displayName: String?, remote: String?, lastActivity: Date?) {
            self.id = id
            self.path = path
            self.displayName = displayName
            self.remote = remote
            self.lastActivity = lastActivity
        }

        /// 人类可读名称：显示名 > 目录名 > 远程仓库名 > ID。
        public var title: String {
            if let displayName, !displayName.isEmpty { return displayName }
            if let path, !path.isEmpty { return URL(fileURLWithPath: path).lastPathComponent }
            if let remote, !remote.isEmpty { return remote.split(separator: "/").suffix(2).joined(separator: "/") }
            return id
        }
    }

    public struct SessionSummary: Sendable, Equatable {
        public let id: String
        public let projectID: String
        public let agent: String
        public let threadID: String?
        public let isMainThread: Bool
        public let lastSeen: Date

        public init(id: String, projectID: String, agent: String, threadID: String?, isMainThread: Bool, lastSeen: Date) {
            self.id = id
            self.projectID = projectID
            self.agent = agent
            self.threadID = threadID
            self.isMainThread = isMainThread
            self.lastSeen = lastSeen
        }
    }

    public func listProjects(limit: Int = 200) throws -> [ProjectSummary] {
        try queue.sync {
            let sql = """
            SELECT p.project_id, p.project_path, p.display_name, p.repo_remote, MAX(e.created_at)
            FROM projects p LEFT JOIN events e ON e.project_id = p.project_id AND e.deleted_at IS NULL
            WHERE p.deleted_at IS NULL
            GROUP BY p.project_id
            ORDER BY MAX(e.created_at) IS NULL, MAX(e.created_at) DESC, p.created_at DESC
            LIMIT ?
            """
            return try withStatement(sql) { statement in
                sqlite3_bind_int(statement, 1, Int32(limit))
                var result: [ProjectSummary] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let id = optionalText(statement, 0) else { continue }
                    let last = sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
                    result.append(ProjectSummary(
                        id: id,
                        path: optionalText(statement, 1),
                        displayName: optionalText(statement, 2),
                        remote: optionalText(statement, 3),
                        lastActivity: last
                    ))
                }
                return result
            }
        }
    }

    public func listSessions(limit: Int = 300) throws -> [SessionSummary] {
        try queue.sync {
            try withStatement("SELECT session_id, project_id, agent_name, thread_id, is_main_thread, last_seen FROM sessions WHERE deleted_at IS NULL ORDER BY last_seen DESC LIMIT ?") { statement in
                sqlite3_bind_int(statement, 1, Int32(limit))
                var result: [SessionSummary] = []
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let id = optionalText(statement, 0), let project = optionalText(statement, 1) else { continue }
                    result.append(SessionSummary(
                        id: id,
                        projectID: project,
                        agent: optionalText(statement, 2) ?? "unknown",
                        threadID: optionalText(statement, 3),
                        isMainThread: sqlite3_column_int(statement, 4) != 0,
                        lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5))
                    ))
                }
                return result
            }
        }
    }

    public func pendingCount() throws -> Int {
        try queue.sync {
            try withStatement("SELECT (SELECT COUNT(*) FROM events WHERE uploaded = 0 AND deleted_at IS NULL) + (SELECT COUNT(*) FROM deletion_outbox WHERE uploaded = 0)") { statement in
                sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int(statement, 0)) : 0
            }
        }
    }

    public enum StoreError: Error { case open, query, invalidArgument }
}
