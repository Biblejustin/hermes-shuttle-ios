import Foundation
import SwiftUI

/// Turns stored session messages into chat rows.
enum Transcript {
    static func items(from rows: [JSONValue]) -> [ChatItem] {
        var items: [ChatItem] = []
        var arguments: [String: String] = [:]  // tool_call_id -> arguments, from the assistant turn
        for row in rows {
            switch row["role"]?.string ?? "" {
            case "user":
                let (text, attachments) = userContent(row["content"])
                guard !text.isEmpty || !attachments.isEmpty else { continue }
                items.append(ChatItem(role: .user, text: text, attachments: attachments))
            case "assistant":
                for call in row["tool_calls"]?.array ?? [] {
                    if let id = call["id"]?.string ?? call["call_id"]?.string {
                        let args = call["function"]?["arguments"]?.string
                        arguments[id] = args == "{}" ? nil : args
                    }
                }
                let text = plainText(row["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { items.append(ChatItem(role: .assistant, text: text)) }
            case "tool":
                let result = plainText(row["content"])
                items.append(ChatItem(role: .tool, text: row["tool_name"]?.string ?? "tool",
                                      detail: row["tool_call_id"]?.string.flatMap { arguments[$0] },
                                      result: String(result.prefix(2_000)),
                                      toolState: looksFailed(result) ? .failed : .ok))
            default:
                continue  // session_meta, system
            }
        }
        return items
    }

    /// Text parts of a message, whether stored as a string or as content parts.
    static func plainText(_ content: JSONValue?) -> String {
        if let text = content?.string { return text }
        return (content?.array ?? []).compactMap { $0["type"]?.string == "text" ? $0["text"]?.string : nil }
            .joined(separator: "\n\n")
    }

    private static let imageMarker = #/\[Image attached at: [^\]\n]*\]/#
    private static let fileBlock = #/Attached file: (?<label>[^\n]+)\n-----\n[\s\S]*?\n----- end of [^\n]*/#

    /// The words of a user message, with photos and attached files shown as chips the way
    /// they looked when sent. Hermes stores a photo as an "[Image attached at: …]" line and
    /// the app sends files as "Attached file:" blocks.
    static func userContent(_ content: JSONValue?) -> (String, [AttachmentPreview]) {
        var text = plainText(content)
        var photos = (content?.array ?? []).filter { $0["type"]?.string == "image_url" }.count
        photos += text.matches(of: imageMarker).count
        let files = text.matches(of: fileBlock).map { String($0.output.label) }
        text = text.replacing(imageMarker, with: "").replacing(fileBlock, with: "")
        text = text.replacing(#/\n{3,}/#, with: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)

        var previews: [AttachmentPreview] = []
        if photos > 0 {
            previews.append(AttachmentPreview(id: UUID(), name: photos == 1 ? "Photo" : "\(photos) photos",
                                              thumbnail: nil, isImage: true))
        }
        previews += files.map { AttachmentPreview(id: UUID(), name: $0, thumbnail: nil, isImage: false) }
        return (text, previews)
    }

    private static func looksFailed(_ result: String) -> Bool {
        if result.hasPrefix("Error") || result.hasPrefix("BLOCKED") { return true }
        guard result.hasPrefix("{"), let value = try? JSONDecoder().decode(JSONValue.self, from: Data(result.utf8))
        else { return false }
        if value["ok"]?.bool == false || value["success"]?.bool == false { return true }
        if let error = value["error"], error != .null, error.string?.isEmpty != true { return true }
        return false
    }
}

// MARK: - Views

enum ChatsTab: Hashable { case app, all, updates }

/// Past chats, from the server, and the Updates tab (scheduled-job output, from the push relay).
struct ChatsView: View {
    let chat: ChatModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: ChatsTab
    @State private var path: [UpdateItem] = []
    private let updates = UpdatesStore.shared
    @State private var sessions: [SessionSummary] = []
    @State private var loading = false
    @State private var error: String?
    @State private var opening: String?
    @State private var pendingDelete: SessionSummary?

    init(chat: ChatModel, tab: ChatsTab = .app) {
        self.chat = chat
        _tab = State(initialValue: UpdatesStore.shared.openID != nil ? .updates : tab)
    }

    private var showAll: Bool { tab == .all }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Picker("Show", selection: $tab) {
                        Text("This app").tag(ChatsTab.app)
                        Text("All").tag(ChatsTab.all)
                        Text(updates.unread > 0 ? "Updates (\(updates.unread))" : "Updates").tag(ChatsTab.updates)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                } footer: {
                    if tab == .updates {
                        Text("Output of the scheduled jobs on the Mac, kept 30 days.")
                    } else if showAll {
                        Text("Chats started in Telegram, the terminal or elsewhere open read-only.")
                    } else if chat.isRunning {
                        Text("Wait for the current answer to finish to switch chats.")
                    }
                }
                if tab != .updates, let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.red)
                }
                if tab == .updates {
                    updateRows
                } else {
                ForEach(sessions) { session in
                    Button {
                        Task { await open(session) }
                    } label: {
                        SessionRow(session: session, current: session.id == chat.sessionID,
                                   showSource: showAll, opening: opening == session.id)
                    }
                    .buttonStyle(.plain)  // keep row text black, not tinted like a button
                    .disabled(chat.isRunning || opening != nil)
                    .swipeActions {
                        if session.canContinue {
                            Button { pendingDelete = session } label: { Label("Delete", systemImage: "trash") }
                                .tint(.red)
                        }
                    }
                }
                }
            }
            .overlay {
                if tab == .updates {
                    if updates.items.isEmpty && updates.error == nil {
                        if updates.loading {
                            ProgressView()
                        } else {
                            ContentUnavailableView("No updates", systemImage: "tray",
                                                   description: Text(Push.configured
                                                       ? "When a scheduled job on the Mac has something to say, it shows up here."
                                                       : "Scan a new setup code from the Mac to get updates."))
                        }
                    }
                } else if sessions.isEmpty && error == nil {
                    if loading {
                        ProgressView()
                    } else {
                        ContentUnavailableView("No chats yet", systemImage: "bubble.left.and.bubble.right",
                                               description: Text("Chats you have with Hermes show up here."))
                    }
                }
            }
            .refreshable { await load() }
            .task(id: tab) { await load() }
            .onChange(of: scenePhase) { _, phase in
                // Back from the share sheet or another app: the list may have grown meanwhile.
                if phase == .active { Task { await load() } }
            }
            .navigationDestination(for: UpdateItem.self) { UpdateDetail(item: $0) }
            .onChange(of: updates.openRequest) { Task { await openRequested() } }
            .onChange(of: updates.items) { showRequested() }
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    if tab == .updates {
                        Button("Read All") { updates.markAllRead() }.disabled(updates.unread == 0)
                    } else {
                        Button { chat.newChat(); dismiss() } label: { Image(systemName: "square.and.pencil") }
                            .accessibilityLabel("New chat")
                    }
                }
            }
            .confirmationDialog("Delete this chat?", isPresented: Binding(
                get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
            ), titleVisibility: .visible, presenting: pendingDelete) { session in
                Button("Delete", role: .destructive) { Task { await delete(session) } }
            } message: { session in
                Text("“\(session.displayTitle)” is deleted from Hermes on the Mac too. This can't be undone.")
            }
        }
    }

    @ViewBuilder private var updateRows: some View {
        if let message = updates.error {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(.red)
        }
        ForEach(updates.items) { item in
            NavigationLink(value: item) { UpdateRow(item: item, unread: !updates.isRead(item)) }
                .swipeActions(edge: .leading) {
                    if !updates.isRead(item) {
                        Button { updates.markRead(item) } label: { Label("Read", systemImage: "envelope.open") }
                            .tint(.blue)
                    }
                }
        }
    }

    /// A tapped update notification, while this sheet is open or as it opens.
    private func openRequested() async {
        guard updates.openID != nil else { return }
        if tab != .updates { tab = .updates }  // .task(id: tab) loads the feed
        else { await updates.load() }
        showRequested(afterLoad: true)
    }

    /// Opens the item a notification named. After a fresh load, a missing item (dropped by the
    /// relay) is forgotten instead of opening later.
    private func showRequested(afterLoad: Bool = false) {
        guard let id = updates.openID else { return }
        guard let item = updates.items.first(where: { $0.id == id }) else {
            if afterLoad { updates.openID = nil }
            return
        }
        updates.openID = nil
        path = [item]
    }

    private func load() async {
        if updates.openID != nil, tab != .updates {
            tab = .updates  // a tapped update notification; .task(id: tab) loads it
            return
        }
        if tab == .updates {
            await updates.load()
            showRequested(afterLoad: true)
            return
        }
        loading = true
        defer { loading = false }
        // A sleeping Mac makes the list wait out the whole timeout. After a few seconds, ask the
        // relay, and if it saw the Mac go away, say so while still waiting.
        let hint = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            let status = await MacStatus.check()
            guard !Task.isCancelled, loading, status.macIsDown, let line = status.message else { return }
            error = line
        }
        defer { hint.cancel() }
        do {
            let client = try chat.settings.client()
            if showAll {
                sessions = try await client.sessions(limit: 200)
            } else {
                sessions = try await client.sessions(source: "api_server", limit: 200).filter(\.isFromApp)
            }
            error = nil
        } catch {
            self.error = await MacStatus.explain(error)
        }
    }

    private func open(_ session: SessionSummary) async {
        opening = session.id
        defer { opening = nil }
        if await chat.open(session) { dismiss() }
    }

    private func delete(_ session: SessionSummary) async {
        do {
            try await chat.delete(session)
            sessions.removeAll { $0.id == session.id }
        } catch {
            self.error = "Couldn't delete. \(await MacStatus.explain(error))"
        }
    }
}

struct SessionRow: View {
    let session: SessionSummary
    let current: Bool
    let showSource: Bool
    let opening: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(session.displayTitle).font(.body.weight(.medium)).lineLimit(1)
                if let preview = session.preview, !preview.isEmpty, preview != session.displayTitle {
                    Text(preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let date = session.lastActive {
                        Text(date, format: .relative(presentation: .named))
                    }
                    if showSource && !session.isFromApp {
                        // tertiarySystemFill shows on the row in light and dark mode;
                        // .background.secondary matched the dark row and disappeared.
                        Text(session.source).padding(.horizontal, 7).padding(.vertical, 1)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if opening {
                ProgressView()
            } else if current {
                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Current chat")
            }
        }
        .foregroundStyle(.primary)
        .contentShape(Rectangle())
    }
}
