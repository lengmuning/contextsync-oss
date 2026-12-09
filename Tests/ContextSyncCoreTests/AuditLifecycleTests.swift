import Foundation
import Testing
@testable import ContextSyncCore

@Suite("Two-Phase Audit & Remote Sync Audit Tests")
struct AuditLifecycleTests {

    private func makeEnv() throws -> (dir: URL, store: SQLiteStore, defaults: UserDefaults, policyStore: SyncPolicyStore, cloud: CloudSyncClient) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("contextsync-oss-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try SQLiteStore(path: dir.appendingPathComponent("test.sqlite").path)
        let defaults = UserDefaults(suiteName: "ContextSyncOSSTests.Audit.\(UUID().uuidString)")!
        let policyStore = SyncPolicyStore(defaults: defaults, customRulesProvider: { store.customRules() })
        let config = CloudConfig.load(
            environment: [
                "CONTEXTSYNC_OSS_CLOUD_WS_URL": "wss://worker.example.workers.dev/ws",
                "CONTEXTSYNC_OSS_TOKEN": "test-token"
            ],
            defaults: defaults,
            tokenLoader: { nil }
        )
        let cloud = CloudSyncClient(store: store, policyStore: policyStore) { config }
        return (dir, store, defaults, policyStore, cloud)
    }

    @Test("Authorized upload writes upload_sent on send with redacted payload and upload on ack")
    func twoPhaseUploadAudit() throws {
        let (dir, store, _, policyStore, cloud) = try makeEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        policyStore.set(AgentSyncPolicy(enabled: true, scope: .all), for: "Claude")
        let ev = ContextEvent(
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
        try store.insert(ev, state: .pending)

        let staged = cloud.stagePendingAndPayloadsForTesting(projectID: "proj-alpha")
        #expect(staged.count == 1)
        #expect(!staged[0].payload.contains("/Users/alice/private"))
        #expect(staged[0].payload.contains("Sources/Auth.swift"))
        #expect(store.wasEverSent(eventID: "ev-upload-1") == true)

        let sentAudits = try store.listAuditEntries(action: .uploadSent, limit: 10)
        #expect(sentAudits.count == 1)
        #expect(sentAudits[0].targetWorker == "wss://worker.example.workers.dev/ws")
        #expect(sentAudits[0].payload == staged[0].payload)

        cloud.handleIncomingForTesting(data: Data(#"{"event_id":"ev-upload-1","accepted":true}"#.utf8), projectID: "proj-alpha")
        let uploadedAudits = try store.listAuditEntries(action: .upload, limit: 10)
        #expect(uploadedAudits.count == 1)
        #expect(uploadedAudits[0].targetWorker == "wss://worker.example.workers.dev/ws")
        #expect(uploadedAudits[0].payload == staged[0].payload)
    }

    @Test("Disconnect before ack followed by policy revocation preserves upload_sent and accurately notes prior send")
    func disconnectThenRevokeAuditTruthfulness() throws {
        let (dir, store, _, policyStore, cloud) = try makeEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        policyStore.set(AgentSyncPolicy(enabled: true, scope: .all), for: "Claude")
        let ev = ContextEvent(
            type: "context.event", eventID: "ev-inflight-1", projectID: "proj-alpha", projectPath: nil,
            machineID: "mac-test", agentName: "Claude", sessionID: "sess-1", threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "Sent before disconnect",
            filesChanged: [], nextSteps: "", createdAt: Date()
        )
        try store.insert(ev, state: .pending)
        _ = cloud.stagePendingAndPayloadsForTesting(projectID: "proj-alpha")

        // Connection drops before ack arrives, then user revokes sync for Claude.
        cloud.simulateDisconnectForTesting(projectID: "proj-alpha")
        policyStore.set(AgentSyncPolicy(enabled: false, scope: .all), for: "Claude")
        cloud.sweepRevokedForTesting()

        let sentAudits = try store.listAuditEntries(action: .uploadSent, limit: 10)
        #expect(sentAudits.contains(where: { $0.eventID == "ev-inflight-1" }))

        let deniedAudits = try store.listAuditEntries(action: .uploadDenied, limit: 10)
        let revoked = deniedAudits.first(where: { $0.eventID == "ev-inflight-1" })
        #expect(revoked != nil)
        #expect(revoked?.reason?.contains("此前已向云端发送过该记录但未收到确认") == true)
    }

    @Test("Revoking policy before any send records unsent denial without false prior-send warning")
    func revokeBeforeSendAudit() throws {
        let (dir, store, _, policyStore, cloud) = try makeEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        policyStore.set(AgentSyncPolicy(enabled: true, scope: .all), for: "Claude")
        let ev = ContextEvent(
            type: "context.event", eventID: "ev-unsent-1", projectID: "proj-alpha", projectPath: nil,
            machineID: "mac-test", agentName: "Claude", sessionID: nil, threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "Never left Mac",
            filesChanged: [], nextSteps: "", createdAt: Date()
        )
        try store.insert(ev, state: .pending)
        policyStore.set(AgentSyncPolicy(enabled: false, scope: .all), for: "Claude")
        cloud.sweepRevokedForTesting()

        let denied = try store.listAuditEntries(action: .uploadDenied, limit: 10).first(where: { $0.eventID == "ev-unsent-1" })
        #expect(denied?.reason?.contains("数据未离开本机") == true)
    }

    @Test("Remote rejection, remote deletion broadcast, and deduplicated remote_received events are audited")
    func remoteRejectionDeletionAndReceive() throws {
        let (dir, store, _, policyStore, cloud) = try makeEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        policyStore.set(AgentSyncPolicy(enabled: true, scope: .all), for: "Codex")
        let ev = ContextEvent(
            type: "context.event", eventID: "ev-rejected-1", projectID: "proj-alpha", projectPath: nil,
            machineID: "mac-test", agentName: "Codex", sessionID: nil, threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "Bad payload",
            filesChanged: [], nextSteps: "", createdAt: Date()
        )
        try store.insert(ev, state: .pending)
        _ = cloud.stagePendingAndPayloadsForTesting(projectID: "proj-alpha")
        cloud.handleIncomingForTesting(
            data: Data(#"{"event_id":"ev-rejected-1","accepted":false,"retryable":false,"error":"summary invalid"}"#.utf8),
            projectID: "proj-alpha"
        )
        let denied = try store.listAuditEntries(action: .uploadDenied, limit: 10).first(where: { $0.eventID == "ev-rejected-1" })
        #expect(denied?.reason == "云端拒绝：summary invalid")
        #expect(denied?.payload != nil)

        // Incoming remote event creates remote_received once; duplicate delivery does not duplicate audit.
        let remoteEventJSON = Data(#"{"type":"context.event","event_id":"ev-remote-9","project_id":"proj-alpha","machine_id":"mac-other","agent_name":"Codex","summary":"From other Mac","files_changed":["README.md"],"next_steps":"Review","created_at":"2026-12-09T08:05:00Z"}"#.utf8)
        cloud.handleIncomingForTesting(data: remoteEventJSON, projectID: "proj-alpha")
        cloud.handleIncomingForTesting(data: remoteEventJSON, projectID: "proj-alpha")
        let remoteAudits = try store.listAuditEntries(action: .remoteReceived, limit: 10)
        #expect(remoteAudits.count == 1)
        #expect(remoteAudits[0].eventID == "ev-remote-9")
        #expect(remoteAudits[0].reason?.contains("mac-other") == true)

        // Incoming remote deletion creates .delete audit.
        let remoteDelete = Data(#"{"type":"context.delete","event_id":"del-1","project_id":"proj-alpha","scope":"project","created_at":"2026-12-09T08:10:00Z"}"#.utf8)
        cloud.handleIncomingForTesting(data: remoteDelete, projectID: "proj-alpha")
        let deleteAudits = try store.listAuditEntries(action: .delete, limit: 10)
        #expect(deleteAudits.contains(where: { $0.eventID == "del-1" && $0.reason == "收到云端同步删除" }))
    }
}
