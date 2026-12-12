import Foundation

/// One row of GET /api/sessions.
struct SessionSummary: Identifiable, Equatable, Sendable {
    let id: String
    let title: String?
    let preview: String?
    let source: String
    let lastActive: Date?
    let messageCount: Int

    init?(_ row: JSONValue) {
        guard let id = row["id"]?.string else { return nil }
        self.id = id
        title = row["title"]?.string
        preview = row["preview"]?.string
        source = row["source"]?.string ?? "unknown"
        lastActive = (row["last_active"]?.double ?? row["started_at"]?.double).map(Date.init(timeIntervalSince1970:))
        messageCount = row["message_count"]?.int ?? 0
    }

    /// Chats this app started (session ids are "ios-<uuid>").
    var isFromApp: Bool { id.hasPrefix("ios-") }

    /// Only sessions that came in through the API server are continued from the phone;
    /// telegram, terminal and one-off sessions open read-only.
    var canContinue: Bool { source == "api_server" }

    var displayTitle: String {
        for candidate in [title, preview] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return "Untitled chat"
    }
}
