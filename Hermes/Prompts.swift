import Foundation

/// A tool call waiting for the person's OK (`approval.request`, or a run's pending controls).
struct ApprovalRequest: Identifiable {
    let id = UUID()
    let runID: String
    let description: String
    let command: String?
    let choices: [String]
    let requestID: String?
    let generation: Int?

    init(runID: String, event: JSONValue) {
        self.runID = runID
        description = event["description"]?.string ?? "Hermes wants to run a tool that needs your OK."
        command = event["command"]?.string
        choices = event["choices"]?.array?.compactMap(\.string) ?? ["once", "deny"]
        requestID = event["request_id"]?.string ?? event["prompt_id"]?.string
        generation = event["execution_generation"]?.int
    }

    var key: String { "\(runID)|\(requestID ?? "")|\(generation.map(String.init) ?? "")" }
}

/// A question Hermes asked with its clarify tool (`clarify.request`): open-ended, one choice
/// from a list, or several (multiSelect). Answered at POST /v1/runs/{id}/clarify.
struct QuestionRequest: Identifiable {
    let id = UUID()
    let runID: String
    let promptID: String
    let generation: Int?
    let question: String
    let choices: [String]
    let multiSelect: Bool

    init?(runID: String, event: JSONValue) {
        guard let promptID = event["prompt_id"]?.string ?? event["request_id"]?.string else { return nil }
        self.runID = runID
        self.promptID = promptID
        generation = event["execution_generation"]?.int
        question = event["question"]?.string ?? "Hermes has a question."
        choices = event["choices"]?.array?.compactMap(\.string) ?? []
        multiSelect = !choices.isEmpty && event["multi_select"]?.bool == true
    }

    var key: String { "\(runID)|\(promptID)" }

    /// Several picks go as a JSON array of the choices' own labels, the form Hermes decodes for
    /// a multi-select question.
    static func multiAnswer(_ picks: [String]) -> String {
        let data = (try? JSONEncoder().encode(picks)) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// A typed answer (from a notification) mapped onto the choices where it names one: "2" or
    /// a label, any case; "1, 3" for a multi-select. Anything else goes as typed.
    func answer(fromTyped typed: String) -> String {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !choices.isEmpty, !text.isEmpty else { return text }
        func pick(_ token: String) -> String? {
            let token = token.trimmingCharacters(in: .whitespaces)
            if let number = Int(token), choices.indices.contains(number - 1) { return choices[number - 1] }
            return choices.first { $0.caseInsensitiveCompare(token) == .orderedSame }
        }
        if multiSelect {
            let tokens = text.split(whereSeparator: { $0 == "," || $0 == ";" }).map(String.init)
            let picks = tokens.compactMap(pick)
            if !picks.isEmpty && picks.count == tokens.count { return Self.multiAnswer(picks) }
            return text
        }
        return pick(text) ?? text
    }
}

/// The requests a run is waiting on, from GET /v1/runs/{id}: `pending_controls` (each with
/// its kind), or the older `approval` field.
enum PendingPrompts {
    static func approval(in status: JSONValue, runID: String) -> ApprovalRequest? {
        if let prompt = status["pending_controls"]?.array?.first(where: { $0["kind"]?.string == "approval" }) {
            return ApprovalRequest(runID: runID, event: prompt)
        }
        if status["status"]?.string == "waiting_for_approval", let event = status["approval"] {
            return ApprovalRequest(runID: runID, event: event)
        }
        return nil
    }

    static func question(in status: JSONValue, runID: String) -> QuestionRequest? {
        status["pending_controls"]?.array?
            .first(where: { $0["kind"]?.string == "clarify" })
            .flatMap { QuestionRequest(runID: runID, event: $0) }
    }
}
