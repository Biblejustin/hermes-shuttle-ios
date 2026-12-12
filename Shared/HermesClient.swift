import Foundation

enum HermesError: LocalizedError {
    case badURL(String)
    case noKey
    case http(Int, String)
    case missingField(String)
    case notMirrored

    /// Hermes's 409s on the approval and clarify endpoints (approval_not_pending,
    /// stale_generation, not_found): the request is no longer waiting.
    var isNoLongerWaiting: Bool {
        if case .http(409, _) = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .badURL(let s): return "Not a usable server URL: \(s)"
        case .noKey: return "No API key yet. Add it in Settings."
        case .http(401, _): return "Hermes refused the key (401). Check it in Settings."
        case .http(let code, let body):
            let detail = body.isEmpty ? "" : ": \(body.prefix(200))"
            return "Hermes answered HTTP \(code)\(detail)"
        case .missingField(let f): return "Hermes's reply had no \(f)."
        case .notMirrored: return "Open the Hermes app once, so sharing gets its server and key."
        }
    }
}

/// Thin client for the Hermes Agent API server (gateway api_server).
/// Docs: ~/.hermes/hermes-agent/website/docs/user-guide/features/api-server.md
struct HermesClient: Sendable {
    let baseURL: URL
    let apiKey: String

    init(baseURL: String, apiKey: String) throws {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https", url.host != nil else {
            throw HermesError.badURL(trimmed)
        }
        guard !apiKey.isEmpty else { throw HermesError.noKey }
        self.baseURL = url
        self.apiKey = apiKey
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        // Hermes sends a ": keepalive" line every 10 s on open streams, so 60 s of
        // silence means the connection is gone, not that a tool is slow.
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 60 * 60 * 6
        return URLSession(configuration: cfg)
    }()

    private func request(_ path: String, method: String = "GET", body: [String: JSONValue]? = nil,
                         query: [URLQueryItem] = []) throws -> URLRequest {
        var url = baseURL.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        return req
    }

    private func send(_ req: URLRequest) async throws -> JSONValue {
        let (data, resp) = try await Self.session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw HermesError.http(code, String(decoding: data, as: UTF8.self))
        }
        if data.isEmpty { return .null }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// GET /v1/capabilities: proves the URL and the key in one call. A short timeout makes
    /// it a quick "is the Mac there?" probe.
    func capabilities(timeout: TimeInterval = 60) async throws -> JSONValue {
        var req = try request("v1/capabilities")
        req.timeoutInterval = timeout
        return try await send(req)
    }

    /// POST /v1/runs. The session id keeps the conversation on the server. Reusing an
    /// idempotency key makes Hermes replay the run it already admitted instead of a second one.
    func startRun(input: JSONValue, sessionID: String, idempotencyKey: String = UUID().uuidString) async throws -> String {
        var req = try request("v1/runs", method: "POST", body: [
            "input": input,
            "session_id": .string(sessionID),
        ])
        req.timeoutInterval = 20  // Hermes answers 202 at once; longer means the Mac is not there
        req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        let reply = try await send(req)
        guard let runID = reply["run_id"]?.string else { throw HermesError.missingField("run_id") }
        return runID
    }

    /// GET /v1/runs/{id}: current status, used when a stream drops before the end.
    func runStatus(_ runID: String) async throws -> JSONValue {
        try await send(request("v1/runs/\(runID)"))
    }

    func stop(_ runID: String) async throws {
        _ = try await send(request("v1/runs/\(runID)/stop", method: "POST", body: [:]))
    }

    /// POST /v1/runs/{id}/approval with the exact prompt identity when Hermes gave one.
    /// False when Hermes says the request was already settled (answered elsewhere, timed out).
    @discardableResult
    func respondToApproval(_ runID: String, choice: String, requestID: String?, generation: Int?) async throws -> Bool {
        var body: [String: JSONValue] = ["choice": .string(choice)]
        if let requestID { body["request_id"] = .string(requestID) }
        if let generation { body["execution_generation"] = .number(Double(generation)) }
        let reply = try await send(request("v1/runs/\(runID)/approval", method: "POST", body: body))
        return reply["status"]?.string != "already_resolved"
    }

    /// POST /v1/runs/{id}/clarify: the answer to a question Hermes asked (the clarify tool).
    /// Hermes takes exactly these three fields; an empty answer skips the question.
    /// False when Hermes says the question was already settled (answered elsewhere, timed out).
    @discardableResult
    func answerQuestion(_ runID: String, promptID: String, generation: Int?, answer: String) async throws -> Bool {
        var body: [String: JSONValue] = ["request_id": .string(promptID), "answer": .string(answer)]
        if let generation { body["execution_generation"] = .number(Double(generation)) }
        let reply = try await send(request("v1/runs/\(runID)/clarify", method: "POST", body: body))
        return reply["status"]?.string != "already_resolved"
    }

    // MARK: Sessions (history lives on the server)

    /// GET /api/sessions, most recently active first. Hidden sessions are never listed.
    func sessions(source: String? = nil, limit: Int = 100) async throws -> [SessionSummary] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let source { query.append(URLQueryItem(name: "source", value: source)) }
        let reply = try await send(request("api/sessions", query: query))
        return reply["data"]?.array?.compactMap(SessionSummary.init) ?? []
    }

    /// GET /api/sessions/{id}/messages: the latest 500 messages, oldest first.
    func messages(of sessionID: String) async throws -> [JSONValue] {
        try await send(request("api/sessions/\(sessionID)/messages"))["data"]?.array ?? []
    }

    /// DELETE /api/sessions/{id}: permanent on the server.
    func deleteSession(_ sessionID: String) async throws {
        _ = try await send(request("api/sessions/\(sessionID)", method: "DELETE"))
    }

    /// The Mac could not be reached (asleep, off the tailnet, Hermes not running behind
    /// tailscale serve), as opposed to Hermes answering with an error.
    static func isUnreachable(_ error: Error) -> Bool {
        if let error = error as? URLError {
            return [.timedOut, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost,
                    .notConnectedToInternet, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff]
                .contains(error.code)
        }
        if case HermesError.http(let code, _) = error { return [502, 503, 504].contains(code) }
        return false
    }

    /// Hermes no longer knows the run. It keeps a finished run's status for an hour
    /// (`_RUN_STATUS_TTL` in api_server.py), then answers 404 run_not_found; the run's
    /// answer is in the session by then.
    static func isGone(_ error: Error) -> Bool {
        if case HermesError.http(404, _) = error { return true }
        return false
    }

    static let terminalEvents: Set<String> = ["run.completed", "run.failed", "run.cancelled", "run.interrupted"]

    /// GET /v1/runs/{id}/events as a stream of decoded events. Each SSE frame is
    /// `id:` + `data: <json>`; the event name is the JSON's "event" field.
    func events(_ runID: String) -> AsyncThrowingStream<JSONValue, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var req = try request("v1/runs/\(runID)/events")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, resp) = try await Self.session.bytes(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200..<300).contains(code) else { throw HermesError.http(code, "") }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue } // id:, event:, ": keepalive"
                        let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard let event = try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)) else { continue }
                        continuation.yield(event)
                        if let name = event["event"]?.string, Self.terminalEvents.contains(name) { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
