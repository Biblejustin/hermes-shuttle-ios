import Foundation

/// Why the Mac isn't answering, as the push relay sees it (relay GET /health).
/// The relay checks Hermes every 30 s and stays on while the laptop sleeps, so it can tell
/// what the phone alone can't: whether the Mac is asleep, or awake with Hermes down, or fine
/// and only this phone is cut off.
enum MacStatus: Equatable {
    /// No answer at all: asleep (lid closed), off, or off the tailnet.
    case asleep(since: Date?)
    /// tailscale serve answered for the Mac, but Hermes behind it did not.
    case hermesDown(since: Date?)
    /// The relay reaches Hermes; this phone doesn't.
    case up
    /// The relay doesn't answer either, which points at this phone's own connection.
    case relayUnreachable
    /// No relay set up, a refused key, or a reply the app doesn't understand.
    case unknown

    /// Asks the relay. Quick: a few seconds at most.
    @MainActor
    static func check() async -> MacStatus {
        guard Push.configured, var req = try? Push.request("health", body: nil) else { return .unknown }
        req.timeoutInterval = 6
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            return .relayUnreachable
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let reply = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .unknown }
        let since = reply["mac_away_since"]?.double.map { Date(timeIntervalSince1970: $0) }
        switch reply["mac"]?.string {
        case "up": return .up
        case "down": return reply["mac_reason"]?.string == "hermes" ? .hermesDown(since: since) : .asleep(since: since)
        default: return .unknown
        }
    }

    /// The relay saw the Mac or Hermes go away, as opposed to a slow answer.
    var macIsDown: Bool {
        switch self {
        case .asleep, .hermesDown: return true
        default: return false
        }
    }

    /// One line for the screen, or nil when the relay knows nothing useful.
    var message: String? {
        switch self {
        case .asleep(let since):
            guard let since else { return "The Mac is asleep or offline." }
            return "The Mac has been asleep or offline since \(Self.when(since))."
        case .hermesDown(let since):
            guard let since else { return "The Mac is on, but Hermes isn't answering." }
            return "The Mac is on, but Hermes hasn't answered since \(Self.when(since))."
        case .up:
            return "The Mac is up, but this phone can't reach it. Is Tailscale connected on the phone?"
        case .relayUnreachable:
            return "Can't reach the Mac or the relay. Is Tailscale connected on the phone?"
        case .unknown:
            return nil
        }
    }

    /// Text for an error from a Hermes request: when the Mac couldn't be reached, why (if the
    /// relay knows); otherwise the error's own description.
    @MainActor
    static func explain(_ error: Error) async -> String {
        guard HermesClient.isUnreachable(error), let line = await check().message else {
            return error.localizedDescription
        }
        return line
    }

    /// "9:38 PM", "9:38 PM yesterday", or "Dec 4, 9:38 PM".
    static func when(_ date: Date, now: Date = .now) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "\(time) yesterday"
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}
