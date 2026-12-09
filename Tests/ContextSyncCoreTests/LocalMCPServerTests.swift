import Foundation
import Testing
@testable import ContextSyncCore

@Suite("LocalMCPServer End-to-End Tests")
struct LocalMCPServerTests {

    private func startTestServer() async throws -> (dir: URL, store: SQLiteStore, policyStore: SyncPolicyStore, server: LocalMCPServer, url: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("contextsync-oss-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try SQLiteStore(path: dir.appendingPathComponent("mcp.sqlite").path)
        let defaults = UserDefaults(suiteName: "ContextSyncOSSTests.MCP.\(UUID().uuidString)")!
        let policyStore = SyncPolicyStore(defaults: defaults, customRulesProvider: { store.customRules() })
        let cloud = CloudSyncClient(store: store, policyStore: policyStore) {
            CloudConfig(wsURL: nil, httpURL: nil, token: nil, pinnedProjectID: nil, source: .none)
        }
        let port = UInt16.random(in: 29000...39000)
        let server = try LocalMCPServer(store: store, policyStore: policyStore, cloud: cloud, port: port, defaults: defaults)
        server.start()
        try await Task.sleep(nanoseconds: 150_000_000)
        return (dir, store, policyStore, server, URL(string: "http://127.0.0.1:\(port)/mcp")!)
    }

    private func initializeSession(url: URL, clientName: String) async throws -> String {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": "2025-06-18", "clientInfo": ["name": clientName]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, resp) = try await URLSession.shared.data(for: req)
        return try #require((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Mcp-Session-Id"))
    }

    private func callTool(url: URL, sessionID: String, id: Int, name: String, arguments: [String: Any]) async throws -> (text: String, raw: String) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": ["name": name, "arguments": arguments]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        let raw = String(decoding: data, as: UTF8.self)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let result = root?["result"] as? [String: Any]
        let content = result?["content"] as? [[String: Any]]
        return (content?.first?["text"] as? String ?? "", raw)
    }

    @Test("Host/Origin security guard blocks cross-origin requests with 403 and rejects relative project_path")
    func securityAndPathGuards() async throws {
        let (dir, _, _, server, url) = try await startTestServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }

        var badOriginReq = URLRequest(url: url)
        badOriginReq.httpMethod = "POST"
        badOriginReq.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        badOriginReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        badOriginReq.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        let (_, badResp) = try await URLSession.shared.data(for: badOriginReq)
        #expect((badResp as? HTTPURLResponse)?.statusCode == 403)

        let sessionID = try await initializeSession(url: url, clientName: "Cursor")
        let (_, relRaw) = try await callTool(url: url, sessionID: sessionID, id: 2, name: "sync_pull", arguments: ["project_path": "."])
        #expect(relRaw.contains("\"isError\":true"))
    }

    @Test("Unrecognized client claiming Claude in agent_name stays localOnly until classified, then updates on same session")
    func spoofingBlockedAndDynamicReclassification() async throws {
        let (dir, store, policyStore, server, url) = try await startTestServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }

        // Enable cloud sync for Claude; unknown client must NOT inherit Claude's authorization!
        policyStore.set(AgentSyncPolicy(enabled: true, scope: .all), for: "Claude")

        let sessionID = try await initializeSession(url: url, clientName: "mystery-ide")
        #expect((try store.listUnknownClients()).map(\.clientName) == ["mystery-ide"])

        let repoDir = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repoDir.appendingPathComponent(".git"), withIntermediateDirectories: true)

        // Spoofed sync_status reports unrecognized & effectiveSyncAllowed == false.
        let (statusText1, _) = try await callTool(
            url: url,
            sessionID: sessionID,
            id: 2,
            name: "sync_status",
            arguments: ["project_path": repoDir.path, "agent_name": "Claude"]
        )
        let report1 = try JSONDecoder.contextSync.decode(SyncStatusReport.self, from: Data(statusText1.utf8))
        #expect(report1.client.rawClientName == "mystery-ide")
        #expect(report1.client.identifiedAgent == "mystery-ide")
        #expect(report1.client.recognized == false)
        #expect(report1.cloudSync.effectiveSyncAllowed == false)
        #expect(report1.cloudSync.reason.contains("mystery-ide"))

        // Spoofed sync_push with agent_name="Claude" must store locally only and NOT queue for upload.
        _ = try await callTool(
            url: url,
            sessionID: sessionID,
            id: 3,
            name: "sync_push",
            arguments: ["project_path": repoDir.path, "agent_name": "Claude", "summary": "Spoof attempt"]
        )
        let projectID = ProjectIdentity.resolve(projectPath: repoDir.path, requestedID: nil).id
        #expect(try store.pending(projectID: projectID).isEmpty)
        let deniedAudit = try store.listAuditEntries(action: .uploadDenied, limit: 10).first
        #expect(deniedAudit?.reason?.contains("尚未识别归类") == true)

        // Classify mystery-ide -> Claude, then reuse the SAME active Mcp-Session-Id.
        _ = try store.classifyUnknownClient("mystery-ide", as: "Claude", matchKind: .exact)
        #expect((try store.listUnknownClients(includeDismissed: true)).isEmpty)

        let (statusText2, _) = try await callTool(url: url, sessionID: sessionID, id: 4, name: "sync_status", arguments: ["project_path": repoDir.path])
        let report2 = try JSONDecoder.contextSync.decode(SyncStatusReport.self, from: Data(statusText2.utf8))
        #expect(report2.client.identifiedAgent == "Claude")
        #expect(report2.client.recognized == true)
        #expect(report2.client.matchSource == AgentResolution.Source.customRuleOnClientInfo.rawValue)

        _ = try await callTool(
            url: url,
            sessionID: sessionID,
            id: 5,
            name: "sync_push",
            arguments: ["project_path": repoDir.path, "summary": "After classification"]
        )
        #expect(try store.pending(projectID: projectID).count == 1)
    }
}
