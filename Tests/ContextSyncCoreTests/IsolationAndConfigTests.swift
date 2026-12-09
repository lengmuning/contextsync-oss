import Foundation
import Testing
@testable import ContextSyncCore

@Suite("Isolation & Config Tests")
struct IsolationAndConfigTests {

    @Test("Default port is 8766 and CONTEXTSYNC_PORT overrides with invalid fallback")
    func resolvedPortBehavior() {
        #expect(AppConstants.defaultPort == 8766)
        #expect(AppConstants.resolvedPort(environment: [:]) == 8766)
        #expect(AppConstants.resolvedPort(environment: ["CONTEXTSYNC_PORT": "9123"]) == 9123)
        #expect(AppConstants.resolvedPort(environment: ["CONTEXTSYNC_PORT": "invalid"]) == 8766)
        #expect(AppConstants.resolvedPort(environment: ["CONTEXTSYNC_PORT": "0"]) == 8766)
        #expect(AppConstants.resolvedPort(environment: ["CONTEXTSYNC_PORT": "70000"]) == 8766)
    }

    @Test("App identifiers and storage paths are completely isolated from v1")
    func v1IsolationIdentifiers() {
        #expect(AppConstants.bundleIdentifier == "dev.contextsync.oss")
        #expect(AppConstants.keychainService == "dev.contextsync.oss.cloud")
        #expect(AppConstants.applicationSupportDirectory.lastPathComponent == "ContextSyncOSS")
        #expect(AppConstants.cloudURLDefaultsKey == "oss.cloud.wsURL.v1")
        #expect(AppConstants.syncPoliciesDefaultsKey == "oss.syncPolicies.v1")
        #expect(AppConstants.machineIDDefaultsKey == "oss.machineID.v1")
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
        #expect(CloudConfig.normalizeWSURL("wss://demo.workers.dev/custom/ws")?.absoluteString == "wss://demo.workers.dev/custom/ws")
        #expect(CloudConfig.validate(url: "wss://demo.workers.dev") == nil)
        #expect(CloudConfig.validate(url: "https://demo.workers.dev/ws") != nil)
        #expect(CloudConfig.validate(url: "wss://demo.workers.dev/mcp") != nil)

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
}
