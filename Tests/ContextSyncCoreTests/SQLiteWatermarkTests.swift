import Foundation
import Testing
@testable import ContextSyncCore

@Suite("SQLiteStore Watermark & Deletion Tests")
struct SQLiteWatermarkTests {

    private func makeTempStore() throws -> (dir: URL, store: SQLiteStore) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("contextsync-oss-sqlite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try SQLiteStore(path: dir.appendingPathComponent("test.sqlite").path)
        return (dir, store)
    }

    @Test("Project softDelete hides old events and orphaned sessions while blocking tombstone resurrection")
    func projectWatermarkAndTombstone() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let tDelete = t0.addingTimeInterval(60)
        let tLateOld = t0.addingTimeInterval(30)
        let tAfter = t0.addingTimeInterval(120)

        try store.registerProject(id: "proj-1", path: "/tmp/proj-1", name: "Proj 1", remote: "github.com/a/b")
        try store.registerSession(id: "sess-old", projectID: "proj-1", agent: "Codex", threadID: nil, parent: nil, main: true, seenAt: t0)

        let oldEvent = ContextEvent(
            type: "context.event", eventID: "ev-old", projectID: "proj-1", projectPath: "/tmp/proj-1",
            machineID: "m1", agentName: "Codex", sessionID: "sess-old", threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "old", filesChanged: [], nextSteps: "", createdAt: t0
        )
        #expect(try store.insert(oldEvent, state: .uploaded) == true)
        #expect(try store.insert(oldEvent, state: .uploaded) == false)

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
        #expect(try store.insert(lateOldEvent, state: .uploaded) == false)
        #expect(try store.recent(projectID: "proj-1", limit: 10).isEmpty)

        let newEvent = ContextEvent(
            type: "context.event", eventID: "ev-new", projectID: "proj-1", projectPath: "/tmp/proj-1",
            machineID: "m2", agentName: "Claude", sessionID: nil, threadID: nil, parentSessionID: nil,
            isMainThread: true, repoRemote: nil, branch: nil, commitSHA: nil, summary: "new", filesChanged: [], nextSteps: "", createdAt: tAfter
        )
        try store.registerProject(id: "proj-1", path: "/tmp/proj-1", name: "Proj 1", remote: "github.com/a/b")
        #expect(try store.insert(newEvent, state: .uploaded) == true)
        try store.softDelete(projectID: "proj-1", sessionID: nil, upTo: tDelete)
        #expect(try store.recent(projectID: "proj-1", limit: 10).map(\.eventID) == ["ev-new"])
    }

    @Test("Session placeholder created by deletion mark promotes cleanly on session_register")
    func sessionPlaceholderPromotion() throws {
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tDelete = Date(timeIntervalSince1970: 1_700_000_060)
        try store.registerProject(id: "proj-1", path: "/tmp/proj-1", name: "Proj 1", remote: nil)
        try store.softDelete(projectID: "proj-1", sessionID: "sess-backfilled", upTo: tDelete)
        try store.registerSession(id: "sess-backfilled", projectID: "proj-1", agent: "Claude", threadID: "th-1", parent: nil, main: true)

        let sessions = try store.listSessions()
        let promoted = sessions.first(where: { $0.id == "sess-backfilled" })
        #expect(promoted != nil)
        #expect(promoted?.isMainThread == true)
        #expect(promoted?.agent == "Claude")
    }
}
