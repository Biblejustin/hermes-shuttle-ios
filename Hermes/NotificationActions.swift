import Foundation
import UserNotifications

/// Buttons on Hermes's notifications. The relay puts each push in a category by its kind:
///
///     approval   Allow once / Deny          -> POST /v1/runs/{id}/approval
///     question   Answer (text)              -> POST /v1/runs/{id}/clarify
///     answer     Reply (text)               -> a new message in that chat (outbox if the Mac is away)
///
/// The push names only the chat, so the waiting request is found from the runs this phone
/// started there (Outbox.runIDs) and each run's pending controls. Allow, Answer and Reply ask
/// for the phone to be unlocked first; Deny does not.
@MainActor
enum NotificationActions {
    static let approvalCategory = "HERMES_APPROVAL"
    static let questionCategory = "HERMES_QUESTION"
    static let answerCategory = "HERMES_ANSWER"

    static let allowOnce = "allow-once"
    static let deny = "deny"
    static let answer = "answer"
    static let reply = "reply"

    static func register() {
        let allow = UNNotificationAction(identifier: allowOnce, title: "Allow once",
                                         options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: deny, title: "Deny", options: [.destructive])
        let answer = UNTextInputNotificationAction(identifier: answer, title: "Answer",
                                                   options: [.authenticationRequired],
                                                   textInputButtonTitle: "Send", textInputPlaceholder: "Your answer")
        let reply = UNTextInputNotificationAction(identifier: reply, title: "Reply",
                                                  options: [.authenticationRequired],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message Hermes")
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: approvalCategory, actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: questionCategory, actions: [answer], intentIdentifiers: []),
            UNNotificationCategory(identifier: answerCategory, actions: [reply], intentIdentifiers: []),
        ])
    }

    /// True when the response was one of these buttons (handled here), false for a plain tap.
    static func handle(_ response: UNNotificationResponse) async -> Bool {
        let info = response.notification.request.content.userInfo
        guard let session = info["session_id"] as? String, !session.isEmpty else { return false }
        let typed = (response as? UNTextInputNotificationResponse)?.userText
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch response.actionIdentifier {
        case allowOnce: await approve(session: session, choice: "once")
        case deny: await approve(session: session, choice: "deny")
        case answer: await answerQuestion(session: session, typed: typed)
        case reply: await send(typed, to: session)
        default: return false
        }
        return true
    }

    private static let settled = "That was already settled: answered somewhere else, or it timed out. Open the chat to see where it stands."

    private static var client: HermesClient? {
        try? (AppDelegate.chat?.settings ?? SettingsStore()).client()
    }

    // MARK: Approval and question

    private static func approve(session: String, choice: String) async {
        guard let client else { return failed("Couldn't answer: no server or key in Settings.", session) }
        do {
            guard let request = try await waiting(in: session, client: client, find: PendingPrompts.approval) else {
                return failed("That request is no longer waiting. Open the chat to see where it stands.", session)
            }
            let resolved = try await client.respondToApproval(request.runID, choice: choice,
                                                              requestID: request.requestID,
                                                              generation: request.generation)
            AppDelegate.chat?.answeredElsewhere(request.key)
            if !resolved { failed(settled, session) }
        } catch let error as HermesError where error.isNoLongerWaiting {
            failed(settled, session)
        } catch {
            failed("Couldn't send your answer: \(error.localizedDescription) Open the chat to try again.", session)
        }
    }

    private static func answerQuestion(session: String, typed: String) async {
        guard !typed.isEmpty else { return }
        guard let client else { return failed("Couldn't answer: no server or key in Settings.", session) }
        do {
            guard let question = try await waiting(in: session, client: client, find: PendingPrompts.question) else {
                return failed("That question is no longer waiting. Open the chat to see where it stands.", session)
            }
            let resolved = try await client.answerQuestion(question.runID, promptID: question.promptID,
                                                           generation: question.generation,
                                                           answer: question.answer(fromTyped: typed))
            AppDelegate.chat?.answeredElsewhere(question.key)
            if !resolved { failed(settled, session) }
        } catch let error as HermesError where error.isNoLongerWaiting {
            failed(settled, session)
        } catch {
            failed("Couldn't send your answer: \(error.localizedDescription) Open the chat to try again.", session)
        }
    }

    /// The newest run this phone started in the chat that is waiting on such a request.
    private static func waiting<Prompt>(in session: String, client: HermesClient,
                                        find: (JSONValue, String) -> Prompt?) async throws -> Prompt? {
        Outbox.shared.absorbShareInbox()
        for runID in Outbox.shared.runIDs(for: session) {
            let status: JSONValue
            do { status = try await client.runStatus(runID) } catch where !HermesClient.isUnreachable(error) {
                continue  // Hermes no longer knows this run
            }
            if let prompt = find(status, runID) { return prompt }
        }
        return nil
    }

    // MARK: Reply

    /// A reply from the lock screen: sent now if the Mac answers, else queued like any message
    /// that waits for the Mac. Its answer comes back as a notification.
    private static func send(_ text: String, to session: String) async {
        guard !text.isEmpty else { return }
        let message = PendingMessage(id: UUID(), sessionID: session, text: text, previews: [],
                                     input: .string(text), idempotencyKey: UUID().uuidString, created: .now)
        guard let client else { return failed("Couldn't send: no server or key in Settings.", session) }
        do {
            let runID = try await client.startRun(input: message.input, sessionID: session,
                                                  idempotencyKey: message.idempotencyKey)
            let run = AwaitingRun(runID: runID, sessionID: session, started: .now)
            Outbox.shared.noteRun(run)
            Outbox.shared.addAwaiting(run)
            BackgroundOutbox.schedule()
        } catch where HermesClient.isUnreachable(error) {
            Outbox.shared.add(message)
            BackgroundOutbox.schedule()
            failed("The Mac isn't answering. Your reply waits in the app and goes when it's back.", session,
                   title: "Reply saved")
        } catch {
            failed("Couldn't send your reply: \(error.localizedDescription)", session)
        }
    }

    /// Says what went wrong in a notification of its own; tapping it opens the chat.
    private static func failed(_ text: String, _ session: String, title: String = "Hermes") {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        content.threadIdentifier = session
        content.userInfo = ["session_id": session, "kind": "notice"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString,
                                                                    content: content, trigger: nil))
    }
}
