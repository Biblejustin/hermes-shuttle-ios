import Foundation
import Network
import Observation
import PhotosUI
import SwiftUI

struct ChatItem: Identifiable, Equatable {
    enum Role: Equatable { case user, assistant, tool, notice, error }
    enum ToolState: Equatable { case running, ok, failed }

    var id = UUID()
    var role: Role
    var text: String
    var detail: String? = nil      // tool: argument preview
    var result: String? = nil      // tool: result preview
    var toolState: ToolState? = nil
    var duration: Double? = nil
    var attachments: [AttachmentPreview] = []  // user: what was sent with the message
    var waiting = false            // user: in the outbox until the Mac is reachable
}

@MainActor @Observable
final class ChatModel {
    var items: [ChatItem] = []
    var isRunning = false
    var pendingApproval: ApprovalRequest?
    var pendingQuestion: QuestionRequest?
    var draftAttachments: [Attachment] = []
    var preparingAttachments = 0
    private(set) var sessionID: String
    private var runID: String?
    private var runTask: Task<Void, Never>?
    let settings: SettingsStore

    private let pathMonitor = NWPathMonitor()

    init(settings: SettingsStore) {
        self.settings = settings
        sessionID = UserDefaults.standard.string(forKey: "hermesSessionID") ?? ChatModel.freshSessionID()
        UserDefaults.standard.set(sessionID, forKey: "hermesSessionID")
        // Back on Wi-Fi or cell: try what is waiting.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in await self?.flush() }
        }
        pathMonitor.start(queue: DispatchQueue(label: "hermes.path"))
    }

    private static func freshSessionID() -> String {
        "ios-" + UUID().uuidString.lowercased()
    }

    func newChat() {
        stop()
        items = []
        readOnlySource = nil
        sessionID = Self.freshSessionID()
        UserDefaults.standard.set(sessionID, forKey: "hermesSessionID")
    }

    // MARK: History

    /// Set while showing a session that started outside the app (telegram, terminal):
    /// it can be read here but not continued.
    var readOnlySource: String?
    private var restored = false

    /// At launch: the chat that was open last time, then anything waiting to be sent.
    func restore() async {
        guard !restored else { return }
        restored = true
        Outbox.shared.absorbShareInbox()
        if items.isEmpty { items = waitingItems(for: sessionID) }
        await refreshFromServer()
        await resumeAwaiting()
        await flush()
    }

    /// Reloads the open chat from Hermes, so answers that finished while the app was away
    /// show up. A fresh session id that never got a message is a 404 and changes nothing.
    func refreshFromServer() async {
        guard !isRunning, !settings.apiKey.isEmpty, let client = try? settings.client() else { return }
        let id = sessionID
        do {
            let rows = try await client.messages(of: id)
            guard sessionID == id, !isRunning else { return }
            items = Transcript.items(from: rows) + waitingItems(for: id)
            needsRefresh = false
        } catch {
            if HermesClient.isUnreachable(error) { needsRefresh = true }
        }
    }

    // MARK: Outbox

    /// Set when the open chat may be missing an answer that finished out of sight.
    private var needsRefresh = false
    private var flushing = false
    private var retryTask: Task<Void, Never>?

    private func waitingItems(for session: String) -> [ChatItem] {
        Outbox.shared.pending.filter { $0.sessionID == session }.map {
            ChatItem(id: $0.id, role: .user, text: $0.text, attachments: $0.previews, waiting: true)
        }
    }

    /// Why the Mac isn't answering, from the push relay; shown under messages waiting for it.
    private(set) var macNote: String?

    private func updateMacNote() async {
        let note = await MacStatus.check().message
        if !Outbox.shared.pending.isEmpty { macNote = note }
    }

    private func enqueue(_ message: PendingMessage) {
        Outbox.shared.add(message)
        if let i = items.firstIndex(where: { $0.id == message.id }) { items[i].waiting = true }
        Notifier.requestPermission()
        BackgroundOutbox.schedule()
        startRetrying()
        Task { await updateMacNote() }
    }

    func cancelPending(_ id: UUID) {
        Outbox.shared.remove(id)
        items.removeAll { $0.id == id }
    }

    /// Sends what is waiting, oldest first, once a quick probe finds the Mac.
    func flush() async {
        let outbox = Outbox.shared
        guard !flushing, !isRunning, !outbox.pending.isEmpty || needsRefresh,
              let client = try? settings.client() else { return }
        flushing = true
        defer { flushing = false }
        guard (try? await client.capabilities(timeout: 8)) != nil else {
            if !outbox.pending.isEmpty { await updateMacNote() }
            return
        }
        macNote = nil
        if needsRefresh { await refreshFromServer() }
        while let next = outbox.pending.first {
            if next.sessionID == sessionID && readOnlySource == nil {
                isRunning = true
                await run(next)  // streams into the open chat
                if outbox.pending.first?.id == next.id { return }  // the Mac went away again
            } else {
                // A chat that is not open: start it and wait it out, so the next message for
                // the same chat doesn't land while this one runs. Its answer shows on opening.
                guard let runID = try? await client.startRun(input: next.input, sessionID: next.sessionID,
                                                             idempotencyKey: next.idempotencyKey) else { return }
                outbox.remove(next.id)
                outbox.noteRun(AwaitingRun(runID: runID, sessionID: next.sessionID, started: .now))
                for _ in 0..<200 {
                    guard let status = try? await client.runStatus(runID) else { break }
                    if ["completed", "failed", "cancelled", "interrupted"].contains(status["status"]?.string ?? "") { break }
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    /// While something waits, try every 20 seconds (only while the app is open; iOS pauses
    /// this in the background).
    private func startRetrying() {
        guard retryTask == nil else { return }
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self else { return }
                if Outbox.shared.pending.isEmpty && !self.needsRefresh { break }
                await self.flush()
            }
            self?.retryTask = nil
        }
    }

    func becameActive() async {
        guard restored else { return }
        Outbox.shared.absorbShareInbox()  // something shared to Hermes while the app was away
        await refreshFromServer()
        await resumeAwaiting()
        await flush()
        if !Outbox.shared.pending.isEmpty || needsRefresh { startRetrying() }
    }

    /// Runs that were still going when the app went to the background. One waiting for
    /// approval gets its sheet back; one still working is watched until it ends, then the chat
    /// reloads. Finished ones are dropped: the chat itself shows how they ended.
    func resumeAwaiting() async {
        guard let client = try? settings.client() else { return }
        for run in Outbox.shared.awaiting {
            let status: JSONValue
            do {
                status = try await client.runStatus(run.runID)
            } catch {
                if HermesClient.isGone(error) {  // ended over an hour ago; its answer is in the chat
                    Outbox.shared.removeAwaiting(run.runID)
                    if run.sessionID == sessionID { await refreshFromServer() }
                }
                continue  // otherwise the Mac is unreachable: keep it for the next look
            }
            let state = status["status"]?.string ?? ""
            if ["completed", "failed", "cancelled", "interrupted"].contains(state) {
                Outbox.shared.removeAwaiting(run.runID)
            } else if run.sessionID == sessionID {
                showPromptIfWaiting(status, runID: run.runID)
                watch(run.runID)
            }
        }
    }

    private var watching: Set<String> = []

    /// Approvals and questions already answered (here or from a notification), so a poll that
    /// lands before Hermes records the answer doesn't show the same request again.
    private var answeredPrompts: Set<String> = []

    /// A request answered from a notification: drop its sheet if this screen shows it.
    func answeredElsewhere(_ key: String) {
        answeredPrompts.insert(key)
        if pendingApproval?.key == key { pendingApproval = nil }
        if pendingQuestion?.key == key { pendingQuestion = nil }
    }

    private func showPromptIfWaiting(_ status: JSONValue, runID: String) {
        guard pendingApproval == nil, pendingQuestion == nil else { return }
        if let request = PendingPrompts.approval(in: status, runID: runID), !answeredPrompts.contains(request.key) {
            pendingApproval = request
        } else if let question = PendingPrompts.question(in: status, runID: runID),
                  !answeredPrompts.contains(question.key) {
            pendingQuestion = question
        }
    }

    /// Polls a run this screen is no longer streaming, until it ends.
    private func watch(_ runID: String) {
        guard !isRunning, watching.insert(runID).inserted, let client = try? settings.client() else { return }
        let session = sessionID
        Task { [weak self] in
            defer { self?.watching.remove(runID) }
            for _ in 0..<600 {
                guard let self, self.sessionID == session else { return }
                var ended = false
                do {
                    let status = try await client.runStatus(runID)
                    let state = status["status"]?.string ?? ""
                    ended = ["completed", "failed", "cancelled", "interrupted"].contains(state)
                    if !ended { self.showPromptIfWaiting(status, runID: runID) }
                } catch {
                    ended = HermesClient.isGone(error)  // forgotten by Hermes: long finished
                }
                if ended {
                    Outbox.shared.removeAwaiting(runID)
                    if self.pendingApproval?.runID == runID { self.pendingApproval = nil }
                    if self.pendingQuestion?.runID == runID { self.pendingQuestion = nil }
                    await self.refreshFromServer()
                    return
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// A tapped notification: show that chat (if it isn't already) and pick up where it is.
    func openFromNotification(_ session: String) async {
        if session != sessionID {
            guard !isRunning,
                  let summary = SessionSummary(.object(["id": .string(session), "source": .string("api_server")]))
            else { return }
            guard await open(summary) else { return }
        }
        await resumeAwaiting()
        // A run this phone started that nobody was watching (a share, a reply from a
        // notification, a queued message): bring back what it is waiting on.
        guard pendingApproval == nil, pendingQuestion == nil, !isRunning, let client = try? settings.client() else { return }
        for runID in Outbox.shared.runIDs(for: session).prefix(3) {
            guard let status = try? await client.runStatus(runID) else { continue }
            let state = status["status"]?.string ?? ""
            if ["completed", "failed", "cancelled", "interrupted"].contains(state) { continue }
            showPromptIfWaiting(status, runID: runID)
            watch(runID)
            break
        }
    }

    func enteredBackground() {
        if isRunning, let runID {
            // The stream stops while suspended; the background check reports the answer.
            Outbox.shared.addAwaiting(AwaitingRun(runID: runID, sessionID: sessionID, started: .now))
            needsRefresh = true
            Notifier.requestPermission()
        }
        if !Outbox.shared.pending.isEmpty || !Outbox.shared.awaiting.isEmpty { BackgroundOutbox.schedule() }
    }

    /// Replaces the chat with a stored session. Returns false (and shows why) on failure.
    func open(_ session: SessionSummary) async -> Bool {
        guard !isRunning else { return false }
        do {
            let rows = try await settings.client().messages(of: session.id)
            restored = true
            draftAttachments = []
            items = Transcript.items(from: rows) + waitingItems(for: session.id)
            sessionID = session.id
            readOnlySource = session.canContinue ? nil : session.source
            if session.canContinue { UserDefaults.standard.set(sessionID, forKey: "hermesSessionID") }
            return true
        } catch {
            items.append(ChatItem(role: .error, text: "Couldn't open that chat. \(await MacStatus.explain(error))"))
            return false
        }
    }

    func delete(_ session: SessionSummary) async throws {
        try await settings.client().deleteSession(session.id)
        if session.id == sessionID { newChat() }
    }

    static let maxAttachments = RunInput.maxAttachments

    /// Sends the message with the draft attachments. Returns false when nothing went out,
    /// so the caller keeps the draft text.
    @discardableResult
    func send(_ text: String) -> Bool {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = draftAttachments
        guard !isRunning, readOnlySource == nil, preparingAttachments == 0,
              !message.isEmpty || !attachments.isEmpty else { return false }
        let size = RunInput.size(text: message, attachments: attachments)
        guard size <= RunInput.maxRequestBytes else {
            items.append(ChatItem(role: .error, text: RunInput.tooLargeMessage(size)))
            return false
        }
        draftAttachments = []
        Notifier.requestPermission()  // asked once; with it the phone can get answers while locked
        let item = ChatItem(role: .user, text: message, attachments: attachments.map(\.preview))
        items.append(item)
        let pending = PendingMessage(id: item.id, sessionID: sessionID, text: message, previews: item.attachments,
                                     input: RunInput.make(text: message, attachments: attachments),
                                     idempotencyKey: UUID().uuidString, created: .now)
        if !Outbox.shared.pending.isEmpty {
            // Something is already waiting for the Mac; keep the order.
            enqueue(pending)
            Task { await flush() }
            return true
        }
        isRunning = true
        runTask = Task { await run(pending) }
        return true
    }

    // MARK: Attachments

    func removeAttachment(_ id: UUID) {
        draftAttachments.removeAll { $0.id == id }
    }

    func attachPhotos(_ picks: [PhotosPickerItem]) {
        prepare {
            var made: [Attachment] = [], failed: [String] = []
            for (index, pick) in picks.enumerated() {
                do {
                    guard let data = try await pick.loadTransferable(type: Data.self) else {
                        throw AttachmentError.unreadable("Photo \(index + 1)")
                    }
                    made.append(try await Task.detached { try AttachmentMaker.image(data: data, name: "Photo") }.value)
                } catch {
                    failed.append(error.localizedDescription)
                }
            }
            return (made, failed)
        }
    }

    func attachCamera(_ image: UIImage) {
        prepare {
            if let made = await Task.detached(operation: { AttachmentMaker.image(image, name: "Camera photo") }).value {
                return ([made], [])
            }
            return ([], [AttachmentError.unreadable("The photo").localizedDescription])
        }
    }

    func attachFiles(_ urls: [URL]) {
        prepare {
            var made: [Attachment] = [], failed: [String] = []
            for url in urls {
                do { made += try await Task.detached { try AttachmentMaker.file(at: url) }.value }
                catch { failed.append(error.localizedDescription) }
            }
            return (made, failed)
        }
    }

    func noteAttachmentError(_ message: String) {
        items.append(ChatItem(role: .error, text: message))
    }

    /// Runs one picker's conversion, adds what fits under the limit, and reports the rest.
    private func prepare(_ work: @escaping @MainActor () async -> (made: [Attachment], failed: [String])) {
        preparingAttachments += 1
        Task { @MainActor in
            defer { preparingAttachments -= 1 }
            let (made, failed) = await work()
            let room = max(0, Self.maxAttachments - draftAttachments.count)
            draftAttachments += made.prefix(room)
            if made.count > room {
                items.append(ChatItem(role: .notice,
                                      text: "Up to \(Self.maxAttachments) attachments per message; \(made.count - room) left out."))
            }
            for message in failed { items.append(ChatItem(role: .error, text: message)) }
        }
    }

    func stop() {
        guard let runID, isRunning, let client = try? settings.client() else { return }
        Task {
            do { try await client.stop(runID) }
            catch { items.append(ChatItem(role: .error, text: "Stop failed: \(error.localizedDescription)")) }
        }
    }

    func respond(_ choice: String) {
        guard let request = pendingApproval, let client = try? settings.client() else { return }
        answeredPrompts.insert(request.key)
        pendingApproval = nil
        Task {
            do {
                let resolved = try await client.respondToApproval(request.runID, choice: choice,
                                                                  requestID: request.requestID,
                                                                  generation: request.generation)
                let said = ["once": "Allowed once", "session": "Allowed for this chat", "always": "Always allowed",
                            "deny": "Denied"][choice] ?? "Approval: \(choice)"
                items.append(ChatItem(role: .notice, text: resolved ? said : Self.settledElsewhere))
            } catch let error as HermesError where error.isNoLongerWaiting {
                items.append(ChatItem(role: .notice, text: Self.settledElsewhere))
            } catch {
                items.append(ChatItem(role: .error, text: "Approval failed: \(error.localizedDescription)"))
            }
        }
    }

    static let settledElsewhere = "That request was already settled: answered somewhere else, or it timed out."

    /// Sends the answer to the question on screen. An empty answer skips it, as Hermes allows.
    func answer(_ answer: String) {
        guard let request = pendingQuestion, let client = try? settings.client() else { return }
        answeredPrompts.insert(request.key)
        pendingQuestion = nil
        let shown: String
        if answer.isEmpty {
            shown = "Skipped the question."
        } else if request.multiSelect, let data = answer.data(using: .utf8),
                  let picks = try? JSONDecoder().decode([String].self, from: data) {
            shown = "Answered: " + picks.joined(separator: ", ")
        } else {
            shown = "Answered: \(answer)"
        }
        Task {
            do {
                let resolved = try await client.answerQuestion(request.runID, promptID: request.promptID,
                                                               generation: request.generation, answer: answer)
                items.append(ChatItem(role: .notice, text: resolved ? shown : Self.settledElsewhere))
            } catch let error as HermesError where error.isNoLongerWaiting {
                items.append(ChatItem(role: .notice, text: Self.settledElsewhere))
            } catch {
                items.append(ChatItem(role: .error, text: "Couldn't send the answer: \(error.localizedDescription)"))
                answeredPrompts.remove(request.key)
                if pendingQuestion == nil, isRunning || watching.contains(request.runID) { pendingQuestion = request }
            }
        }
    }

    private func run(_ message: PendingMessage) async {
        defer { isRunning = false; runID = nil; pendingApproval = nil; pendingQuestion = nil }
        let client: HermesClient
        do { client = try settings.client() } catch {
            items.append(ChatItem(role: .error, text: error.localizedDescription))
            return
        }

        let id: String
        do {
            id = try await client.startRun(input: message.input, sessionID: message.sessionID,
                                           idempotencyKey: message.idempotencyKey)
        } catch let error where HermesClient.isUnreachable(error) {
            enqueue(message)  // shown as "Waiting for the Mac"; sent when it answers
            return
        } catch {
            items.append(ChatItem(role: .error, text: error.localizedDescription))
            return
        }
        Outbox.shared.remove(message.id)
        Outbox.shared.noteRun(AwaitingRun(runID: id, sessionID: message.sessionID, started: .now))
        if let i = items.firstIndex(where: { $0.id == message.id }) { items[i].waiting = false }

        var assistant: Int?
        var sawTerminal = false
        do {
            runID = id
            for try await event in client.events(id) {
                sawTerminal = handle(event, runID: id, assistant: &assistant) || sawTerminal
            }
            if !sawTerminal {
                // Stream ended early; ask for the run's state instead of guessing.
                let status = try await client.runStatus(id)
                if let output = status["output"]?.string, !output.isEmpty {
                    setAssistant(output, at: &assistant)
                } else {
                    items.append(ChatItem(role: .notice,
                                          text: "Stream closed; run is \(status["status"]?.string ?? "unknown")."))
                }
            }
        } catch is CancellationError {
        } catch let error where HermesClient.isUnreachable(error) {
            // The run keeps going on the Mac; its answer loads once the Mac is back.
            needsRefresh = true
            if Outbox.shared.awaiting.contains(where: { $0.runID == id }) {
                // The stream died because iOS suspended the app, not because the Mac left.
                // Pick the run back up once this one has cleaned up (approval sheet included).
                Task { [weak self] in await self?.resumeAwaiting() }
            } else {
                items.append(ChatItem(role: .notice,
                                      text: "Lost the connection to the Mac. The answer will show here when it's back."))
            }
            startRetrying()
        } catch {
            items.append(ChatItem(role: .error, text: error.localizedDescription))
        }
    }

    /// Applies one run event. Returns true for a terminal event.
    private func handle(_ event: JSONValue, runID: String, assistant: inout Int?) -> Bool {
        switch event["event"]?.string ?? "" {
        case "message.delta":
            if let delta = event["delta"]?.string { appendAssistant(delta, at: &assistant) }
        case "message.interim":
            if event["already_streamed"]?.bool != true, let text = event["text"]?.string {
                appendAssistant(text + "\n\n", at: &assistant)
            }
        case "tool.started":
            items.append(ChatItem(role: .tool, text: event["tool"]?.string ?? "tool",
                                  detail: event["preview"]?.displayText, toolState: .running))
            assistant = nil // later text goes in a new bubble below the tool
        case "tool.completed", "tool.failed":
            let name = event["tool"]?.string
            if let i = items.lastIndex(where: { $0.role == .tool && $0.toolState == .running && (name == nil || $0.text == name) }) {
                let failed = event["event"]?.string == "tool.failed" || event["error"]?.bool == true
                items[i].toolState = failed ? .failed : .ok
                items[i].duration = event["duration"]?.double
                items[i].result = event["preview"]?.displayText
            }
        case "approval.request":
            let request = ApprovalRequest(runID: runID, event: event)
            if !answeredPrompts.contains(request.key) { pendingApproval = request }
        case "approval.responded":
            pendingApproval = nil  // the notice was added when the answer went out
        case "approval.settled":
            // Answered somewhere else (a notification, another device) or timed out.
            if let id = event["prompt_id"]?.string, pendingApproval?.requestID == id { pendingApproval = nil }
        case "clarify.request":
            if let question = QuestionRequest(runID: runID, event: event), !answeredPrompts.contains(question.key) {
                pendingQuestion = question
            }
        case "clarify.settled":
            if let id = event["prompt_id"]?.string, pendingQuestion?.promptID == id { pendingQuestion = nil }
        case "run.completed":
            // The final answer is authoritative; deltas were only a preview.
            if let output = event["output"]?.string, !output.isEmpty { setAssistant(output, at: &assistant) }
            return true
        case "run.failed":
            items.append(ChatItem(role: .error, text: event["error"]?.displayText ?? "Run failed."))
            return true
        case "run.cancelled":
            items.append(ChatItem(role: .notice, text: "Stopped."))
            return true
        case "run.interrupted":
            items.append(ChatItem(role: .notice, text: event["error"]?.string ?? "Run interrupted."))
            return true
        default:
            break
        }
        return false
    }

    private func appendAssistant(_ text: String, at index: inout Int?) {
        if let i = index, items.indices.contains(i) {
            items[i].text += text
        } else {
            items.append(ChatItem(role: .assistant, text: text))
            index = items.count - 1
        }
    }

    private func setAssistant(_ text: String, at index: inout Int?) {
        if let i = index, items.indices.contains(i) {
            items[i].text = text
        } else if let last = items.last, last.role == .assistant, last.text == text {
            // already showing it
        } else {
            items.append(ChatItem(role: .assistant, text: text))
            index = items.count - 1
        }
    }
}
