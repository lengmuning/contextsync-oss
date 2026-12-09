import Foundation

public enum AuditAction: String, Codable, Sendable, CaseIterable {
    case write = "write"
    case uploadSent = "upload_sent"
    case upload = "upload"
    case remoteReceived = "remote_received"
    case uploadDenied = "upload_denied"
    case delete = "delete"

    public var displayTitle: String {
        switch self {
        case .write: return "本机写入"
        case .uploadSent: return "已发送（待确认）"
        case .upload: return "已上传"
        case .remoteReceived: return "云端接收"
        case .uploadDenied: return "拒绝上传"
        case .delete: return "删除"
        }
    }
}

public struct AuditEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: Int64
    public let action: AuditAction
    public let eventID: String?
    public let projectID: String
    public let sessionID: String?
    public let agentName: String?
    public let clientName: String?
    public let summary: String
    public let targetWorker: String?
    public let reason: String?
    public let payload: String?
    public let createdAt: Date

    public init(
        id: Int64 = 0,
        action: AuditAction,
        eventID: String? = nil,
        projectID: String,
        sessionID: String? = nil,
        agentName: String? = nil,
        clientName: String? = nil,
        summary: String,
        targetWorker: String? = nil,
        reason: String? = nil,
        payload: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.action = action
        self.eventID = eventID
        self.projectID = projectID
        self.sessionID = sessionID
        self.agentName = agentName
        self.clientName = clientName
        self.summary = summary
        self.targetWorker = targetWorker
        self.reason = reason
        self.payload = payload
        self.createdAt = createdAt
    }
}
