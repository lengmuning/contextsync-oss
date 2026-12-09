import Foundation
import Testing
@testable import ContextSyncCore

@Suite("ContextSync OSS Core Tests")
struct ContextSyncCoreTests {

    private func makeTempStore(prefix: String = "contextsync-oss-test") throws -> (dir: URL, store: SQLiteStore, defaults: UserDefaults) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try SQLiteStore(path: dir.appendingPathComponent("test.sqlite").path)
        let suite = "ContextSyncOSSTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (dir, store, defaults)
    }

    @Test("Isolation constants keep port 8766, ContextSyncOSS paths, and dev.contextsync.oss identifiers")
    func isolationConstants() {
        #expect(AppConstants.defaultPort == 8766)
        #expect(AppConstants.resolvedPort(environment: [:]) == 8766)
        #expect(AppConstants.resolvedPort(environment: ["CONTEXTSYNC_PORT": "9123"]) == 9123)
        #expect(AppConstants.resolvedPort(environment: ["CONTEXTSYNC_PORT": "invalid"]) == 8766)
        #expect(AppConstants.resolvedPort(environment: ["CONTEXTSYNC_PORT": "0"]) == 8766)
        #expect(AppConstants.bundleIdentifier == "dev.contextsync.oss")
        #expect(AppConstants.keychainService == "dev.contextsync.oss.cloud")
        #expect(AppConstants.applicationSupportDirectory.lastPathComponent == "ContextSyncOSS")
    }

    @Test("Git remote normalization produces identical IDs across SSH and HTTPS")
    func remoteNormalization() {
        let variants = [
            "git@github.com:Owner/Repo.git",
            "https://github.com/Owner/Repo",
            "https://token@github.com/Owner/Repo.git/",
            "ssh://git@github.com:22/Owner/Repo.git"
        ]
        for variant in variants {
            #expect(ProjectIdentity.normalizeRemote(variant) == "github.com/owner/repo")
        }
    }

    @Test("CloudConfig normalizes Worker URL, validates input, and sanitizes display")
    func cloudConfigValidationAndSanitization() {
        #expect(CloudConfig.normalizeWSURL("wss://demo.workers.dev")?.absoluteString == "wss://demo.workers.dev/ws")
        #expect(CloudConfig.normalizeWSURL("wss://demo.workers.dev/")?.absoluteString == "wss://demo.workers.dev/ws")
        #expect(CloudConfig.validate(url: "wss://demo.workers.dev") == nil)
        #expect(CloudConfig.validate(url: "https://demo.workers.dev/ws") != nil)

        let cfg = CloudConfig.load(
            environment: [
                "CONTEXTSYNC_OSS_CLOUD_WS_URL": "wss://oss.example.workers.dev/ws?project_id=p1&token=secret",
                "CONTEXTSYNC_OSS_TOKEN": "tok-123"
            ],
            tokenLoader: { nil }
        )
        #expect(cfg.isEnabled)
        #expect(cfg.pinnedProjectID == "p1")
        #expect(cfg.sanitizedWorkerDisplay == "wss://oss.example.workers.dev/ws")
    }

    @Test("ContextEvent.forUpload strips local paths and relativizes changed files")
    func eventPrivacyRedaction() {
        let home = NSHomeDirectory()
        let event = ContextEvent(
            type: "context.event",
            eventID: "e1",
            projectID: "p1",
            projectPath: "/Users/alice/work/secret-repo",
            machineID: "mac-123",
            agentName: "Claude",
            sessionID: "s1",
            threadID: nil,
            parentSessionID: nil,
            isMainThread: true,
            repoRemote: "/Users/alice/work/bare-origin.git",
            branch: "main",
            commitSHA: "abc123",
            summary: "test",
            filesChanged: [
                "/Users/alice/work/secret-repo/Sources/App.swift",
                "\(home)/Desktop/notes.md",
                "README.md"
            ],
            nextSteps: "",
            createdAt: Date()
        )
        let uploaded = event.forUpload()
        #expect(uploaded.projectPath == nil)
        #expect(uploaded.repoRemote == nil)
        #expect(uploaded.filesChanged == ["Sources/App.swift", "~/Desktop/notes.md", "README.md"])
    }

    @Test("Built-in rules, custom rule precedence over built-in rules, and unknown_clients lifecycle")
    func recognitionAndUnknownClients() throws {
        let (dir, store, _) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Built-in boundaries.
        #expect(AgentName.canonical("amp-vscode") == "Amp")
        #expect(AgentName.canonical("example-client") == nil)
        #expect(AgentName.canonical("cline-vscode") == "GitHub Copilot")

        // Unknown client recorded and aggregated.
        #expect(try store.recordUnknownClient(clientName: "windsurf-mcp", reportedAgent: "windsurf"))
        #expect(try store.recordUnknownClient(clientName: "windsurf-mcp", reportedAgent: nil))
        let listed = try store.listUnknownClients()
        #expect(listed.count == 1)
        #expect(listed.first?.clientName == "windsurf-mcp")
        #expect(listed.first?.seenCount == 2)

        // Dismissed client stays suppressed on subsequent connections.
        try store.dismissUnknownClient("windsurf-mcp")
        #expect((try store.listUnknownClients(includeDismissed: false)).isEmpty)
        #expect((try store.recordUnknownClient(clientName: "windsurf-mcp", reportedAgent: nil)) == false)

        // Custom rule takes priority over built-in "vscode" rule and creates new Agent in allKnownAgents.
        _ = try store.addAgentRule(agentName: "Cline", matchKind: .substring, pattern: "cline")
        #expect(AgentName.canonical("cline-vscode", customRules: store.customRules()) == "Cline")
        #expect(AgentName.allKnownAgents(customRules: store.customRules()).contains("Cline"))

        // One-click classify adds rule and cleans unknown_clients.
        #expect(try store.recordUnknownClient(clientName: "zed-assistant", reportedAgent: nil))
        _ = try store.classifyUnknownClient("zed-assistant", as: "Cursor", matchKind: .exact)
        #expect(AgentName.canonical("zed-assistant", customRules: store.customRules()) == "Cursor")
        #expect((try store.listUnknownClients(includeDismissed: true)).contains(where: { $0.clientName == "zed-assistant" }) == false)
    }

    @Test("SQLiteStore watermark deletion, tombstone protection, and session cascade")
    func sqliteWatermarkAndSessions() throws {
        let (dir, store, _) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let tDelete = t0.addingTimeInterval(60)
        let tAfter = t0.addingTimeInterval(120)
        let tLateOld = t0.addingTimeInterval(30)

        try store.registerProject(id: "proj-1", path: "/tmp/proj-1", name: "Proj 1", remote: "github.com/a/b")
        try store.registerSession(id: "sess-old", projectID: "proj-1", agent: "Codex", threadID: nil, parent: nil, main: true, seenAt: t0)

        let oldEvent = ContextEvent(
            type: "context.event", eventID: "ev-old", projectID: "proj-1", projectPath: "/tmp/proj-1",
            machineID: "m1", agentName: "Codex", sessionID: "sess-old", threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "old", filesChanged: [], nextSteps: "", createdAt: t0
        )
        let newEvent = ContextEvent(
            type: "context.event", eventID: "ev-new", projectID: "proj-1", projectPath: "/tmp/proj-1",
            machineID: "m2", agentName: "Claude", sessionID: nil, threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "new", filesChanged: [], nextSteps: "", createdAt: tAfter
        )
        try store.insert(oldEvent, state: .uploaded)
        try store.softDelete(projectID: "proj-1", sessionID: nil, upTo: tDelete)
        #expect(try store.recent(projectID: "proj-1", limit: 10).isEmpty)
        #expect(try store.listProjects().isEmpty)
        #expect(try store.listSessions().isEmpty)

        let lateOldEvent = ContextEvent(
            type: "context.event", eventID: "ev-late-old", projectID: "proj-1", projectPath: nil,
            machineID: "m2", agentName: "Codex", sessionID: "sess-old", threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "late old", filesChanged: [], nextSteps: "", createdAt: tLateOld
        )
        #expect(store.isTombstoned(lateOldEvent))
        try store.insert(lateOldEvent, state: .uploaded)
        #expect(try store.recent(projectID: "proj-1", limit: 10).isEmpty)

        try store.registerProject(id: "proj-1", path: "/tmp/proj-1", name: "Proj 1", remote: "github.com/a/b")
        try store.insert(newEvent, state: .uploaded)
        try store.softDelete(projectID: "proj-1", sessionID: nil, upTo: tDelete)
        #expect(try store.recent(projectID: "proj-1", limit: 10).map(\.eventID) == ["ev-new"])
    }

    @Test("Audit log records write, upload payload with redacted paths, denial reasons, revocation, and deletion")
    func auditLogFullLifecycle() throws {
        let (dir, store, defaults) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let policyStore = SyncPolicyStore(defaults: defaults, customRulesProvider: { store.customRules() })
        let testConfig = CloudConfig.load(
            environment: [
                "CONTEXTSYNC_OSS_CLOUD_WS_URL": "wss://worker.example.workers.dev/ws",
                "CONTEXTSYNC_OSS_TOKEN": "test-token"
            ],
            defaults: defaults,
            tokenLoader: { nil }
        )
        let cloud = CloudSyncClient(store: store, policyStore: policyStore) { testConfig }

        // 1. Authorized upload: stages redacted payload and records .upload on ack.
        policyStore.set(AgentSyncPolicy(enabled: true, scope: .all), for: "Claude")
        let ev1 = ContextEvent(
            type: "context.event",
            eventID: "ev-upload-1",
            projectID: "proj-alpha",
            projectPath: "/Users/alice/private/proj-alpha",
            machineID: "mac-test",
            agentName: "Claude",
            sessionID: "sess-1",
            threadID: nil,
            parentSessionID: nil,
            isMainThread: true,
            repoRemote: "/Users/alice/private/origin.git",
            branch: "main",
            commitSHA: "deadbeef",
            summary: "Finish auth module",
            filesChanged: ["/Users/alice/private/proj-alpha/Sources/Auth.swift"],
            nextSteps: "Add tests",
            createdAt: Date()
        )
        try store.insert(ev1, state: .pending)
        let staged = cloud.stagePendingAndPayloadsForTesting(projectID: "proj-alpha")
        #expect(staged.count == 1)
        #expect(staged[0].eventID == "ev-upload-1")
        #expect(!staged[0].payload.contains("/Users/alice/private"))
        #expect(staged[0].payload.contains("Sources/Auth.swift"))

        let ackData = Data(#"{"event_id":"ev-upload-1","accepted":true}"#.utf8)
        cloud.handleIncomingForTesting(data: ackData, projectID: "proj-alpha")

        let uploadedAudits = try store.listAuditEntries(action: .upload, limit: 10)
        #expect(uploadedAudits.count == 1)
        #expect(uploadedAudits[0].targetWorker == "wss://worker.example.workers.dev/ws")
        #expect(uploadedAudits[0].payload == staged[0].payload)

        // 2. Policy revocation before upload moves event to localOnly and records .uploadDenied.
        let ev2 = ContextEvent(
            type: "context.event",
            eventID: "ev-revoked-2",
            projectID: "proj-alpha",
            projectPath: nil,
            machineID: "mac-test",
            agentName: "Claude",
            sessionID: "sess-1",
            threadID: nil,
            parentSessionID: nil,
            isMainThread: true,
            repoRemote: nil,
            branch: nil,
            commitSHA: nil,
            summary: "Pending event before revoke",
            filesChanged: [],
            nextSteps: "",
            createdAt: Date()
        )
        try store.insert(ev2, state: .pending)
        policyStore.set(AgentSyncPolicy(enabled: false, scope: .all), for: "Claude")
        cloud.sweepRevokedForTesting()
        #expect(try store.pending(projectID: "proj-alpha").isEmpty)
        let deniedAudits = try store.listAuditEntries(action: .uploadDenied, limit: 10)
        let revokedAudit = deniedAudits.first(where: { $0.eventID == "ev-revoked-2" })
        #expect(revokedAudit != nil)
        #expect(revokedAudit?.reason?.contains("未开启云同步") == true)

        // 3. Remote rejection records .uploadDenied with error and payload.
        policyStore.set(AgentSyncPolicy(enabled: true, scope: .all), for: "Codex")
        let ev3 = ContextEvent(
            type: "context.event",
            eventID: "ev-rejected-3",
            projectID: "proj-alpha",
            projectPath: nil,
            machineID: "mac-test",
            agentName: "Codex",
            sessionID: nil,
            threadID: nil,
            parentSessionID: nil,
            isMainThread: true,
            repoRemote: nil,
            branch: nil,
            commitSHA: nil,
            summary: "Bad payload",
            filesChanged: [],
            nextSteps: "",
            createdAt: Date()
        )
        try store.insert(ev3, state: .pending)
        _ = cloud.stagePendingAndPayloadsForTesting(projectID: "proj-alpha")
        let rejectData = Data(#"{"event_id":"ev-rejected-3","accepted":false,"retryable":false,"error":"summary invalid"}"#.utf8)
        cloud.handleIncomingForTesting(data: rejectData, projectID: "proj-alpha")
        let allDenied = try store.listAuditEntries(action: .uploadDenied, limit: 10)
        let rejectedAudit = allDenied.first(where: { $0.eventID == "ev-rejected-3" })
        #expect(rejectedAudit?.reason == "云端拒绝：summary invalid")
        #expect(rejectedAudit?.payload != nil)

        // 4. Remote deletion broadcast records .delete.
        let remoteDelete = Data(#"{"type":"context.delete","event_id":"del-1","project_id":"proj-alpha","scope":"project","created_at":"2026-12-09T08:00:00Z"}"#.utf8)
        cloud.handleIncomingForTesting(data: remoteDelete, projectID: "proj-alpha")
        let deleteAudits = try store.listAuditEntries(action: .delete, limit: 10)
        let remoteDeleteAudit = deleteAudits.first(where: { $0.eventID == "del-1" })
        #expect(remoteDeleteAudit?.reason == "收到云端同步删除")
    }

    @Test("LocalMCPServer handles unknown client capture, dynamic reclassification on active session, sync_status, and audit_log")
    func localMCPServerEndToEnd() async throws {
        let (dir, store, defaults) = try makeTempStore(prefix: "contextsync-oss-mcp")
        defer { try? FileManager.default.removeItem(at: dir) }

        let policyStore = SyncPolicyStore(defaults: defaults, customRulesProvider: { store.customRules() })
        let cloud = CloudSyncClient(store: store, policyStore: policyStore) {
            CloudConfig(wsURL: nil, httpURL: nil, token: nil, pinnedProjectID: nil, source: .none)
        }
        let port: UInt16 = UInt16.random(in: 29000...39000)
        let server = try LocalMCPServer(store: store, policyStore: policyStore, cloud: cloud, port: port, defaults: defaults)
        server.start()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 150_000_000)

        let url = URL(string: "http://127.0.0.1:\(port)/mcp")!

        // 1. Cross-origin request must be blocked with 403.
        var badOriginReq = URLRequest(url: url)
        badOriginReq.httpMethod = "POST"
        badOriginReq.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        badOriginReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        badOriginReq.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        let (_, badResp) = try await URLSession.shared.data(for: badOriginReq)
        #expect((badResp as? HTTPURLResponse)?.statusCode == 403)

        // 2. Initialize with unknown clientInfo.name -> recorded in unknown_clients.
        var initReq = URLRequest(url: url)
        initReq.httpMethod = "POST"
        initReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        initReq.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"mystery-ide"}}}"#.utf8)
        let (_, initResp) = try await URLSession.shared.data(for: initReq)
        let sessionHeader = (initResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Mcp-Session-Id")
        #expect(sessionHeader != nil)
        #expect((try store.listUnknownClients()).map(\.clientName) == ["mystery-ide"])

        // 3. Call sync_status while unrecognized -> clearly reports raw client name and unrecognized state.
        func callMCP(id: Int, name: String, arguments: [String: Any]) async throws -> String {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(sessionHeader, forHTTPHeaderField: "Mcp-Session-Id")
            let body: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id,
                "method": "tools/call",
                "params": ["name": name, "arguments": arguments]
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let result = root?["result"] as? [String: Any]
            let content = result?["content"] as? [[String: Any]]
            return content?.first?["text"] as? String ?? ""
        }

        let statusText1 = try await callMCP(id: 2, name: "sync_status", arguments: [:])
        let report1 = try JSONDecoder.contextSync.decode(SyncStatusReport.self, from: Data(statusText1.utf8))
        #expect(report1.relay.port == port)
        #expect(report1.client.rawClientName == "mystery-ide")
        #expect(report1.client.recognized == false)
        #expect(report1.cloudSync.workerConfigured == false)

        // 4. Relative path must fail with isError: true.
        var relReq = URLRequest(url: url)
        relReq.httpMethod = "POST"
        relReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        relReq.setValue(sessionHeader, forHTTPHeaderField: "Mcp-Session-Id")
        relReq.httpBody = Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"sync_pull","arguments":{"project_path":"."}}}"#.utf8)
        let (relData, _) = try await URLSession.shared.data(for: relReq)
        #expect(String(decoding: relData, as: UTF8.self).contains("\"isError\":true"))

        // 5. Reclassify mystery-ide -> Cursor, then reuse the SAME active Mcp-Session-Id!
        _ = try store.classifyUnknownClient("mystery-ide", as: "Cursor", matchKind: .exact)
        #expect((try store.listUnknownClients(includeDismissed: true)).isEmpty)

        let statusText2 = try await callMCP(id: 4, name: "sync_status", arguments: [:])
        let report2 = try JSONDecoder.contextSync.decode(SyncStatusReport.self, from: Data(statusText2.utf8))
        #expect(report2.client.rawClientName == "mystery-ide")
        #expect(report2.client.identifiedAgent == "Cursor")
        #expect(report2.client.recognized == true)
        #expect(report2.client.matchSource == AgentResolution.Source.customRuleOnClientInfo.rawValue)

        // 6. Push while Cursor cloud sync is disabled -> stored as Cursor + write & uploadDenied audits recorded.
        let repoDir = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repoDir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        _ = try await callMCP(id: 5, name: "sync_push", arguments: [
            "project_path": repoDir.path,
            "summary": "Verify audit and classification",
            "next_steps": "Proceed"
        ])

        let projectID = ProjectIdentity.resolve(projectPath: repoDir.path, requestedID: nil).id
        let events = try store.recent(projectID: projectID, limit: 5)
        #expect(events.count == 1)
        #expect(events[0].agentName == "Cursor")

        let writeAudits = try store.listAuditEntries(action: .write, limit: 10)
        let writeEntry = writeAudits.first(where: { $0.agentName == "Cursor" && $0.clientName == "mystery-ide" })
        #expect(writeEntry != nil)
        let deniedAudits = try store.listAuditEntries(action: .uploadDenied, limit: 10)
        let deniedEntry = deniedAudits.first(where: { $0.agentName == "Cursor" })
        #expect(deniedEntry?.reason?.contains("未开启云同步") == true)
    }
}
