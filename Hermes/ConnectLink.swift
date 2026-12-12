import Foundation

/// A setup link from a QR code made on the Mac by tools/connect_qr.swift:
///
///     hermesios://connect?url=<server URL, percent-encoded>&key=<API key>
///                         [&relay=<push relay URL>&relaykey=<this profile's relay key>]
///
/// The app never acts on one silently: it shows the server and asks first, because a
/// link from anywhere else could point the app at someone else's server.
struct ConnectLink: Identifiable, Equatable {
    static let scheme = "hermesios"

    let id = UUID()
    let serverURL: String
    let apiKey: String
    /// The push relay, when the Mac's profile has one (push_relay.json).
    let relayURL: String?
    let relayKey: String?

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == "connect",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let server = items.first(where: { $0.name == "url" })?.value?.trimmingCharacters(in: .whitespaces),
              let key = items.first(where: { $0.name == "key" })?.value?.trimmingCharacters(in: .whitespaces),
              !key.isEmpty,
              let parsed = URL(string: server), parsed.scheme == "https" || parsed.scheme == "http",
              parsed.host != nil
        else { return nil }
        serverURL = server
        apiKey = key
        let relay = items.first(where: { $0.name == "relay" })?.value?.trimmingCharacters(in: .whitespaces)
        let relayKey = items.first(where: { $0.name == "relaykey" })?.value?.trimmingCharacters(in: .whitespaces)
        if let relay, let parsedRelay = URL(string: relay), parsedRelay.scheme == "https",
           parsedRelay.host != nil, let relayKey, !relayKey.isEmpty {
            relayURL = relay
            self.relayKey = relayKey
        } else {
            relayURL = nil
            self.relayKey = nil
        }
    }

    /// What the confirmation shows: host, port and path, never the key.
    var displayServer: String {
        guard let parts = URLComponents(string: serverURL), let host = parts.host else { return serverURL }
        let port = parts.port.map { ":\($0)" } ?? ""
        return host + port + parts.path
    }
}
