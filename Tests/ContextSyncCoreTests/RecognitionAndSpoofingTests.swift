import Foundation
import Testing
@testable import ContextSyncCore

@Suite("Recognition & Spoofing Protection Tests")
struct RecognitionAndSpoofingTests {

    private func makeTempStore() throws -> (dir: URL, store: SQLiteStore, defaults: UserDefaults) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("contextsync-oss-recog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try SQLiteStore(path: dir.appendingPathComponent("test.sqlite").path)
        let defaults = UserDefaults(suiteName: "ContextSyncOSSTests.Recog.\(UUID().uuidString)")!
        return (dir, store, defaults)
    }

    @Test("Built-in rules enforce word boundaries and Antigravity/VS Code priority")
    func builtInRuleMatching() {
        #expect(AgentName.canonical("codex-mcp-client") == "Codex")
        #expect(AgentName.canonical("Claude Code") == "Claude")
        #expect(AgentName.canonical("antigravity-gemini") == "Antigravity")
        #expect(AgentName.canonical("gemini-cli") == "Gemini CLI")
        #expect(AgentName.canonical("amp-vscode") == "Amp")
        #expect(AgentName.canonical("opencode-vscode") == "opencode")
        #expect(AgentName.canonical("pi-vscode") == "Pi")
        #expect(AgentName.canonical("Visual Studio Code") == "GitHub Copilot")
        #expect(AgentName.canonical("example-client") == nil)
        #expect(AgentName.canonical("api-client") == nil)
    }

    @Test("Unrecognized clientInfo.name cannot spoof an authorized agent via agent_name")
    func unrecognizedClientCannotSpoofPolicy() {
        let suite = "ContextSyncOSSTests.Spoof.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let policyStore = SyncPolicyStore(defaults: defaults)
        policyStore.set(AgentSyncPolicy(enabled: true, scope: .all), for: "Claude")

        let resolution = AgentName.resolve(clientName: "windsurf-mcp", reportedAgent: "Claude")
        #expect(resolution.isRecognized == false)
        #expect(resolution.clientInfoRecognized == false)
        #expect(resolution.resolvedAgent == "windsurf-mcp")
        #expect(resolution.reportedAgentName == "Claude")
        #expect(resolution.source == .fallbackClientInfo)

        let decision = policyStore.evaluate(resolution: resolution, projectID: "proj-1", sessionID: nil)
        #expect(decision == .deniedUnrecognizedClient(clientName: "windsurf-mcp", reportedAgent: "Claude"))
        #expect(decision.isAllowed == false)
        #expect(decision.denialReason?.contains("windsurf-mcp") == true)
        #expect(decision.denialReason?.contains("Claude") == true)
    }

    @Test("Stateless client without clientInfo.name still resolves via reported agent_name (e.g., Pi curl)")
    func statelessClientFallsBackToAgentName() {
        let resolution = AgentName.resolve(clientName: nil, reportedAgent: "pi")
        #expect(resolution.isRecognized == true)
        #expect(resolution.clientInfoRecognized == false)
        #expect(resolution.resolvedAgent == "Pi")
        #expect(resolution.source == .builtInRuleOnArgument)
    }

    @Test("Custom rules take precedence over built-in rules and surface new agents")
    func customRulePrecedence() throws {
        let (dir, store, _) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(AgentName.canonical("cline-vscode") == "GitHub Copilot")
        _ = try store.addAgentRule(agentName: "Cline", matchKind: .substring, pattern: "cline")
        #expect(AgentName.canonical("cline-vscode", customRules: store.customRules()) == "Cline")
        #expect(AgentName.allKnownAgents(customRules: store.customRules()).contains("Cline"))
    }

    @Test("Unknown clients aggregate seen count, respect dismissal, and reattribute history on classification")
    func unknownClientLifecycleAndReattribution() throws {
        let (dir, store, _) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(try store.recordUnknownClient(clientName: "windsurf-mcp", reportedAgent: "Claude"))
        #expect(try store.recordUnknownClient(clientName: "windsurf-mcp", reportedAgent: nil))
        let list1 = try store.listUnknownClients()
        #expect(list1.count == 1)
        #expect(list1[0].seenCount == 2)
        #expect(list1[0].lastReportedAgent == "Claude")

        // Historical local-only event, session, and audit recorded under raw client name.
        try store.registerProject(id: "p1", path: "/tmp/p1", name: "P1", remote: nil)
        try store.registerSession(id: "s1", projectID: "p1", agent: "windsurf-mcp", threadID: nil, parent: nil, main: true)
        let ev = ContextEvent(
            type: "context.event", eventID: "ev-hist-1", projectID: "p1", projectPath: "/tmp/p1",
            machineID: "m1", agentName: "windsurf-mcp", sessionID: "s1", threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "Old local note",
            filesChanged: [], nextSteps: "", createdAt: Date()
        )
        try store.insert(ev, state: .localOnly)
        _ = try store.appendAudit(AuditEntry(
            action: .write, eventID: "ev-hist-1", projectID: "p1", sessionID: "s1",
            agentName: "windsurf-mcp", clientName: "windsurf-mcp", summary: "Old local note"
        ))

        // Classify windsurf-mcp -> Windsurf
        _ = try store.classifyUnknownClient("windsurf-mcp", as: "Windsurf", matchKind: .exact)
        #expect((try store.listUnknownClients(includeDismissed: true)).isEmpty)

        // Reattributed records now carry "Windsurf", while localOnly event stays localOnly (not promoted to pending).
        let sessions = try store.listSessions()
        #expect(sessions.first(where: { $0.id == "s1" })?.agent == "Windsurf")
        let events = try store.recent(projectID: "p1", limit: 10)
        #expect(events.first?.agentName == "Windsurf")
        #expect(try store.pending(projectID: "p1").isEmpty)
        let audits = try store.listAuditEntries(action: .write, limit: 10)
        #expect(audits.first?.agentName == "Windsurf")

        // Dismissed unknown client remains hidden on repeat connects.
        #expect(try store.recordUnknownClient(clientName: "other-ide", reportedAgent: nil))
        try store.dismissUnknownClient("other-ide")
        #expect((try store.listUnknownClients(includeDismissed: false)).isEmpty)
        #expect((try store.recordUnknownClient(clientName: "other-ide", reportedAgent: nil)) == false)
    }
}
