import Foundation

public struct UnknownClientRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { clientName }
    public let clientName: String
    public let firstSeen: Date
    public let lastSeen: Date
    public let seenCount: Int
    public let lastReportedAgent: String?
    public let dismissed: Bool

    public init(
        clientName: String,
        firstSeen: Date,
        lastSeen: Date,
        seenCount: Int,
        lastReportedAgent: String?,
        dismissed: Bool
    ) {
        self.clientName = clientName
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.seenCount = seenCount
        self.lastReportedAgent = lastReportedAgent
        self.dismissed = dismissed
    }
}
