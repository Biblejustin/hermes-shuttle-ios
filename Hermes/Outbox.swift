import BackgroundTasks
import Foundation
import UserNotifications

@MainActor
final class Outbox {
    static let shared = Outbox()
    nonisolated static let refreshTaskID = "com.biblejustin.hermes.outbox"

    private(set) var pending: [PendingMessage] = []
    private(set) var awaiting: [AwaitingRun] = []
    /// Every run this phone started in the last 12 hours, newest last: where a notification's
    /// Allow, Deny or Answer looks for the request waiting in its chat.
    private(set) var recent: [AwaitingRun] = []

    private struct Saved: Codable {
        var pending: [PendingMessage]
        var awaiting: [AwaitingRun]
        var recent: [AwaitingRun]?  // absent in files written before it existed
    }

    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "outbox.json")
    }()

    private init() {
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            pending = saved.pending
            awaiting = saved.awaiting
            recent = saved.recent ?? []
        }
        absorbShareInbox()
    }

    /// Takes what the share extension left: its unsent messages join the queue, and the runs it
    /// started are watched like any other run nobody is streaming.
    func absorbShareInbox() {
        let inbox = ShareInbox.take()
        guard !inbox.pending.isEmpty || !inbox.runs.isEmpty else { return }
        for message in inbox.pending where !pending.contains(where: { $0.id == message.id }) {
            pending.append(message)
        }
        for run in inbox.runs {
            if !awaiting.contains(where: { $0.runID == run.runID }) { awaiting.append(run) }
            if !recent.contains(where: { $0.runID == run.runID }) { recent.append(run) }
        }
        save()
    }

    func noteRun(_ run: AwaitingRun) {
        recent.removeAll { $0.runID == run.runID || $0.started < Date(timeIntervalSinceNow: -12 * 3600) }
        recent.append(run)
        save()
    }

    /// Runs this phone started in that chat, newest first.
    func runIDs(for session: String) -> [String] {
        var ids: [String] = []
        for run in (recent + awaiting).sorted(by: { $0.started > $1.started })
        where run.sessionID == session && !ids.contains(run.runID) {
            ids.append(run.runID)
        }
        return ids
    }

    func add(_ message: PendingMessage) {
        guard !pending.contains(where: { $0.id == message.id }) else { return }
        pending.append(message)
        save()
    }

    func remove(_ id: UUID) {
        pending.removeAll { $0.id == id }
        save()
    }

    func addAwaiting(_ run: AwaitingRun) {
        guard !awaiting.contains(where: { $0.runID == run.runID }) else { return }
        awaiting.append(run)
        save()
    }

    func removeAwaiting(_ runID: String) {
        awaiting.removeAll { $0.runID == runID }
        save()
    }

    func clearAwaiting() {
        awaiting = []
        save()
    }

    private func save() {
        // Readable after the first unlock, like the API key, so the background check works
        // with the phone locked.
        guard let data = try? JSONEncoder().encode(Saved(pending: pending, awaiting: awaiting, recent: recent))
        else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// What iOS runs now and then while the app is in the background. iOS decides when (often
/// not for a while, and never after the app is swiped away), so opening the app is the
/// sure way to send what is waiting.
enum BackgroundOutbox {
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: Outbox.refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    @MainActor
    static func run() async {
        let outbox = Outbox.shared
        outbox.absorbShareInbox()
        guard let client = try? (AppDelegate.chat?.settings ?? SettingsStore()).client() else { return }
        defer { if !outbox.pending.isEmpty || !outbox.awaiting.isEmpty { schedule() } }

        if !outbox.pending.isEmpty, (try? await client.capabilities(timeout: 8)) != nil {
            // One message per chat per pass: a second one would start while the first runs.
            var started: Set<String> = []
            for message in outbox.pending where !started.contains(message.sessionID) {
                guard let runID = try? await client.startRun(input: message.input, sessionID: message.sessionID,
                                                             idempotencyKey: message.idempotencyKey)
                else { break }
                started.insert(message.sessionID)
                outbox.remove(message.id)
                let run = AwaitingRun(runID: runID, sessionID: message.sessionID, started: .now)
                outbox.addAwaiting(run)
                outbox.noteRun(run)
            }
        }

        // iOS gives a refresh task about 30 seconds; use most of it waiting for answers.
        let deadline = Date(timeIntervalSinceNow: 22)
        while !outbox.awaiting.isEmpty && Date() < deadline {
            for run in outbox.awaiting {
                do {
                    let status = try await client.runStatus(run.runID)
                    let state = status["status"]?.string ?? ""
                    if ["completed", "failed", "cancelled", "interrupted"].contains(state) {
                        outbox.removeAwaiting(run.runID)
                        Notifier.answered(state == "completed" ? status["output"]?.string : nil, state: state)
                    }
                } catch let error where HermesClient.isUnreachable(error) {
                    return  // the Mac went away again; try next time
                } catch {
                    outbox.removeAwaiting(run.runID)  // Hermes no longer knows this run
                }
                if run.started < Date(timeIntervalSinceNow: -6 * 3600) { outbox.removeAwaiting(run.runID) }
            }
            if outbox.awaiting.isEmpty { break }
            try? await Task.sleep(for: .seconds(4))
        }
    }
}

enum Notifier {
    @MainActor
    static func requestPermission() {
        Push.requestPermissionAndRegister()
    }

    /// A local notification from the background check. Skipped once the push relay has this
    /// phone: the relay already sends one for the same answer.
    @MainActor
    static func answered(_ output: String?, state: String) {
        guard !Push.registered else { return }
        let content = UNMutableNotificationContent()
        content.title = "Hermes"
        if let output, !output.isEmpty {
            content.body = String(output.prefix(180))
        } else {
            content.body = state == "completed" ? "Hermes answered." : "Hermes couldn't finish (\(state))."
        }
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString,
                                                                    content: content, trigger: nil))
    }
}
