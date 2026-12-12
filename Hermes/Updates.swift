import Foundation
import SwiftUI

/// Output of a scheduled job on the Mac (the SOI morning digest, the nightly mine), posted to the
/// push relay by relay/cronfeed/cronfeed.py and kept there 30 days.
struct UpdateItem: Identifiable, Hashable, Sendable {
    let id: String
    let job: String
    let title: String
    let body: String
    let ranAt: Date

    init?(_ row: JSONValue) {
        guard let id = row["id"]?.string, let body = row["body"]?.string else { return nil }
        self.id = id
        job = row["job"]?.string ?? ""
        title = row["title"]?.string ?? "Scheduled job"
        self.body = body
        ranAt = Date(timeIntervalSince1970: row["ran_at"]?.double ?? row["posted"]?.double ?? 0)
    }

    var failed: Bool { title.hasSuffix("(failed)") }

    /// The first line that says something, for the list row.
    var preview: String {
        body.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
    }
}

/// The Updates tab: the relay's feed for this profile, and which items the phone has opened.
@MainActor @Observable
final class UpdatesStore {
    static let shared = UpdatesStore()

    private(set) var items: [UpdateItem] = []
    private(set) var loading = false
    private(set) var error: String?
    private var readIDs: Set<String>
    /// Set by a notification tap: the item to open once the Updates tab is on screen.
    var openID: String?
    /// Bumped by a notification tap so the chat screen opens the Chats sheet on Updates.
    private(set) var openRequest = 0

    private static let readKey = "updatesRead"

    private init() {
        readIDs = Set(UserDefaults.standard.stringArray(forKey: Self.readKey) ?? [])
    }

    var unread: Int { items.filter { !readIDs.contains($0.id) }.count }
    func isRead(_ item: UpdateItem) -> Bool { readIDs.contains(item.id) }

    func load() async {
        guard Push.configured else { items = []; error = nil; return }
        loading = true
        defer { loading = false }
        do {
            let fresh = try await Push.feed().compactMap(UpdateItem.init)
            if UserDefaults.standard.object(forKey: Self.readKey) == nil {
                // First load on this phone: only the last day counts as new.
                let cutoff = Date().addingTimeInterval(-86_400)
                readIDs = Set(fresh.filter { $0.ranAt < cutoff }.map(\.id))
            }
            items = fresh
            readIDs.formIntersection(fresh.map(\.id))  // forget items the relay has dropped
            saveRead()
            error = nil
        } catch {
            self.error = "Couldn't load updates: \(error.localizedDescription)"
        }
    }

    func markRead(_ item: UpdateItem) {
        guard !readIDs.contains(item.id) else { return }
        readIDs.insert(item.id)
        saveRead()
    }

    func markAllRead() {
        readIDs.formUnion(items.map(\.id))
        saveRead()
    }

    /// A tapped update notification.
    func open(_ id: String) {
        openID = id
        openRequest += 1
    }

    private func saveRead() {
        UserDefaults.standard.set(Array(readIDs), forKey: Self.readKey)
    }
}

// MARK: - Views

struct UpdateRow: View {
    let item: UpdateItem
    let unread: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(unread ? Color.accentColor : .clear).frame(width: 8, height: 8).padding(.top, 7)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.body.weight(unread ? .semibold : .medium)).lineLimit(1)
                    .foregroundStyle(item.failed ? Color.red : .primary)
                if !item.preview.isEmpty {
                    Text(item.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                Text(item.ranAt, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(unread ? "Unread" : "")
    }
}

struct UpdateDetail: View {
    let item: UpdateItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(item.ranAt, format: .dateTime.weekday(.wide).month(.wide).day().hour().minute())
                    .font(.footnote).foregroundStyle(.secondary)
                Text(Self.linked(item.body))
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding()
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: item.body) { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
            }
        }
        .onAppear { UpdatesStore.shared.markRead(item) }
    }

    /// Plain text with its web addresses made tappable. Not parsed as Markdown: the digests are
    /// plain text, and their "outlet*" marks would turn into italics.
    static func linked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return result
        }
        let ns = text as NSString
        for match in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let url = match.url, let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[lower..<upper].link = url
        }
        return result
    }
}
